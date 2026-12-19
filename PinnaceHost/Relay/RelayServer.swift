import AppKit
import Dispatch
import Foundation
import os
import PinnaceCore
import PinnaceHostKit
import PinnaceProtocol
import Synchronization

private nonisolated let log = Logger.host("RelayServer")

/// Listens on UDP and TCP 5988 through the Rust core, behind TLS with this Mac's key and the phone's, advertised over
/// Bonjour, and runs one session per connected phone: control messages both ways, and the session display's video and
/// the Mac's sound out. A phone `trust` doesn't know has to pair first: see `Pairing` and `DeviceTrust`.
final class RelayServer {
  struct SessionStart: Sendable {
    var displayID: CGDirectDisplayID
    var menuBarHeight: Int
    var display: DisplaySize
    var desktopMode: DesktopMode = .singleApp
    /// The display shows HDR, which a phone that shows HDR is then sent.
    var highDynamicRange: Bool
    var controller: Controller
    var showsWindow: Bool
  }

  private let trust: DeviceTrust
  /// What the host tells the client with `key`.
  private let capabilities: @MainActor @Sendable (String) async -> HostInfo
  /// Extended features announced only via `"veil-ext/1"` bottle probe or `fetchHostFeatures`/`hostFeatures`.
  private let extendedFeatures: [HostFeature]
  /// Begins a session with a role, for the client with the key given.
  private let onBeginSession: @MainActor (UUID, SessionOptions, SessionRole, String) async throws -> SessionStart
  /// Resizes the display; `displayResized(to:)` tells every session.
  private let onResize: @MainActor (UUID, DisplaySize) async -> Void
  private let onEndSession: @MainActor (UUID, MutedAudioHandoff?) async -> Void
  private let onInput: @MainActor (UUID, RelayInput) async -> Void
  private let onControl: @MainActor (UUID, ControlRequest, Reply) async -> Void
  private let onTransferControl: @Sendable (UUID, ControlRequest) -> Void
  private let onBlob: @Sendable (UUID, Blob) -> Void
  private let onStateChange: (UInt16?, String?) -> Void
  private var listener: Listener?
  private var tailnet: Tailnet?
  /// Takes connections in until the listener is closed.
  private var serving: Task<Void, Never>?
  private var service: NetService?
  private var sessions: [UUID: RelaySession] = [:]
  private nonisolated let sessionRegistry = Mutex<[UUID: RelaySession]>([:])
  /// The connections not let in yet, oldest first, and where each came from: see `accept(_:)`.
  private var unadmitted: [(id: UUID, source: String)] = []

  init(
    trust: DeviceTrust,
    capabilities: @escaping @MainActor @Sendable (String) async -> HostInfo,
    extendedFeatures: [HostFeature],
    onBeginSession: @escaping @MainActor (UUID, SessionOptions, SessionRole, String) async throws -> SessionStart,
    onResize: @escaping @MainActor (UUID, DisplaySize) async -> Void,
    onEndSession: @escaping @MainActor (UUID, MutedAudioHandoff?) async -> Void,
    onInput: @escaping @MainActor (UUID, RelayInput) async -> Void,
    onControl: @escaping @MainActor (UUID, ControlRequest, Reply) async -> Void,
    onTransferControl: @escaping @Sendable (UUID, ControlRequest) -> Void,
    onBlob: @escaping @Sendable (UUID, Blob) -> Void,
    onStateChange: @escaping (UInt16?, String?) -> Void
  ) {
    self.trust = trust
    self.capabilities = capabilities
    self.extendedFeatures = extendedFeatures
    self.onBeginSession = onBeginSession
    self.onResize = onResize
    self.onEndSession = onEndSession
    self.onInput = onInput
    self.onControl = onControl
    self.onTransferControl = onTransferControl
    self.onBlob = onBlob
    self.onStateChange = onStateChange
  }

  func start() {
    trust.onPairingWindowChanged = { [weak self] isOpen in
      self?.advertise(pairing: isOpen)
      if !isOpen { self?.sessions.values.forEach { $0.pairingWindowClosed() } }
    }
    serving = Task { await listen() }
  }

  func stop() {
    trust.onPairingWindowChanged = nil
    serving?.cancel()
    serving = nil
    listener?.close()
    listener = nil
    advertise(pairing: false)
    sessions.values.forEach { $0.cancel() }
    sessions.removeAll()
    sessionRegistry.withLock { $0.removeAll() }
  }

  /// Attaches or detaches the embedded Tailscale node so overlay connections on UDP 5988 enter `accept()`.
  func setTailnet(_ tailnet: Tailnet?) {
    self.tailnet = tailnet
    if let tailnet, let listener {
      try? tailnet.attachListener(listener: listener)
    }
  }

  /// Binds the port and takes connections in until the listener closes. Bonjour is advertised only once it is bound,
  /// so a phone never finds a Mac that isn't listening.
  private func listen() async {
    guard let der = trust.identity.transportDER else {
      return onStateChange(nil, "This Mac's device key can't be read from the Keychain.")
    }
    do {
      let identity = try Identity.fromDer(certificate: der.certificate, privateKey: der.privateKey)
      let bound = try await Listener.bind(identity: identity, port: Relay.defaultPort)
      listener = bound
      if let tailnet {
        try? tailnet.attachListener(listener: bound)
      }
      log.info("Relay listener ready on port \(bound.port(), privacy: .public)")
      advertise(pairing: trust.isPairingOpen)
      onStateChange(bound.port(), nil)
      // `accept` fails only once the listener is closed, which ends the loop.
      while let connection = try? await bound.accept() {
        accept(connection)
      }
      onStateChange(nil, nil)
    } catch {
      log.error("Relay listener: \(error.localizedDescription, privacy: .public)")
      onStateChange(nil, error.localizedDescription)
    }
  }

  /// Answers a phone's ICE attempt on the listener, which then accepts the phone like any other client. Nil, and
  /// nothing answered, while the listener isn't up. The outcome says how the attempt ended.
  func answer(_ agent: IceAgent, remoteUfrag: String, remotePwd: String) async throws -> AnswerOutcome? {
    guard let listener else { return nil }
    return try await listener.answer(agent: agent, remoteUfrag: remoteUfrag, remotePwd: remotePwd)
  }

  /// Advertises this Mac over Bonjour while its pairing window is open, and stops when it closes: phones that saved it
  /// connect by address, so only a phone about to pair lists it. The key tells Macs apart in a phone's list, though a
  /// phone trusts it only once it paired; the name is what it saves as the address.
  private func advertise(pairing: Bool) {
    service?.stop()
    service = nil
    guard pairing else { return }
    let service = NetService(domain: "local.", type: "\(Relay.bonjourType).", name: "", port: Int32(Relay.defaultPort))
    let txt: [String: Data?] = [
      Relay.txtKey: Data(trust.identity.key.utf8),
      Relay.txtHost: LocalMac.localName.map { Data($0.utf8) },
    ]
    service.setTXTRecord(NetService.data(fromTXTRecord: txt.compactMapValues { $0 }))
    service.publish()
    self.service = service
  }

  /// Sends a control message to every client whose session is ready.
  func broadcast(_ response: ControlResponse) {
    sessions.values.forEach { $0.send(response) }
  }

  /// Sends a picture to every client whose session is ready.
  func broadcast(_ blob: Blob) {
    sessions.values.forEach { $0.send(blob) }
  }

  /// Sends a control message to session `id`'s client, if it is still connected.
  nonisolated func send(_ response: ControlResponse, to id: UUID) {
    let session = sessionRegistry.withLock { $0[id] }
    session?.send(response)
  }

  /// Sends a blob to session `id`'s client, if it is still connected.
  nonisolated func send(_ blob: Blob, to id: UUID) {
    let session = sessionRegistry.withLock { $0[id] }
    session?.send(blob)
  }

  /// Tells every stream that the display's points changed, so it crops the display anew.
  func displayChanged() {
    sessions.values.forEach { $0.displayChanged() }
  }

  /// Tells every stream, and every client, the display's new size.
  func displayResized(to geometry: DisplaySize) {
    sessions.values.forEach { $0.displayResized(to: geometry) }
  }

  /// Switches every active session's capture stream to a new target (display, mode, menuBarHeight, geometry).
  func setCaptureTarget(_ target: ScreenStreamer.CaptureTarget) {
    sessions.values.forEach { $0.setCaptureTarget(target) }
  }

  /// Announces an updated desktop mode and effective display geometry to sessions that understand extensions.
  func broadcastDesktopMode(_ mode: DesktopMode, display: DisplaySize) {
    sessions.values.forEach { $0.sendDesktopMode(mode, display: display) }
  }

  private func accept(_ incoming: Connection) {
    let id = UUID()
    // The address without the port, which changes with every connection, so refusals from one machine add up.
    let source = incoming.peerIp()
    log.info("Accepted relay connection \(id.uuidString, privacy: .public) from \(source, privacy: .public)")
    // Anyone who reaches the port can open connections, so those not let in are few, and the oldest makes room for a
    // new one: a phone this Mac knows is let in at once and is never the one closed (`Host/Protocol/v1.md`, section 6).
    let fromSource = unadmitted.filter { $0.source == source }
    let crowded = fromSource.count >= Relay.maxUnadmittedPerSource ? fromSource.first
      : unadmitted.count >= Relay.maxUnadmitted ? unadmitted.first : nil
    if let crowded {
      log.notice("Closing unadmitted connection \(crowded.id.uuidString, privacy: .public) to make room")
      sessions[crowded.id]?.cancel()
      unadmitted.removeAll { $0.id == crowded.id }
    }
    unadmitted.append((id, source))
    let session = RelaySession(
      id: id,
      connection: incoming,
      source: source,
      trust: trust,
      capabilities: capabilities,
      extendedFeatures: extendedFeatures,
      onBeginSession: { [weak self] options, role, key in
        guard let self else { throw CancellationError() }
        return try await self.onBeginSession(id, options, role, key)
      },
      onResize: { [weak self] geometry in await self?.onResize(id, geometry) },
      onInput: { [weak self] input in await self?.onInput(id, input) },
      onControl: { [weak self] request, reply in await self?.onControl(id, request, reply) },
      onTransferControl: { [onTransferControl] request in onTransferControl(id, request) },
      onBlob: { [onBlob] blob in onBlob(id, blob) },
      onAdmitted: { [weak self] in
        Task { @MainActor [weak self] in self?.unadmitted.removeAll { $0.id == id } }
      },
      onFinished: { [weak self] started, audioHandoff in
        Task { @MainActor [weak self] in
          guard let self else {
            audioHandoff?.stop()
            return
          }
          self.unadmitted.removeAll { $0.id == id }
          self.sessions.removeValue(forKey: id)
          _ = self.sessionRegistry.withLock { $0.removeValue(forKey: id) }
          if started {
            await self.onEndSession(id, audioHandoff)
          } else {
            audioHandoff?.stop()
          }
        }
      }
    )
    sessions[id] = session
    sessionRegistry.withLock { $0[id] = session }
    session.start()
  }
}
