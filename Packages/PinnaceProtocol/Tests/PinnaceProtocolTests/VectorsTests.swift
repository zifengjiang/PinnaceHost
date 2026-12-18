import CryptoKit
import Foundation
@testable import PinnaceProtocol
import Testing

/// The shared vectors, `Host/Protocol/vectors/v1.json`: one encoded example of each wire form in `v1.md`, which the Rust
/// core checks too. Regenerate after a deliberate protocol change with `PINNACE_WRITE_VECTORS=1 swift test`.
private let vectorsFile = URL(filePath: #filePath)
  .deletingLastPathComponent()
  .appending(path: "../../../../Protocol/vectors/v1.json")
  .standardizedFileURL

@Test func vectorsFileIsWhatTheSwiftEncodersWrite() throws {
  let expected = try Vectors.make()
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  if ProcessInfo.processInfo.environment["PINNACE_WRITE_VECTORS"] != nil {
    try encoder.encode(expected).write(to: vectorsFile)
  }
  #expect(try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsFile)) == expected)
}

@Test func vectorsDecodeAndEncodeAgainInSwift() throws {
  let stored = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsFile))
  #expect(stored.version == 1)
  #expect(hex(Relay.preamble) == stored.preamble)

  for frame in stored.frames {
    let raw = try bytes(frame.frame)
    var parser = RelayFrameParser(from: ["input", "report"].contains(frame.channel) ? .client : .host)
    parser.append(Relay.preamble + raw)
    let decoded = try #require(try parser.next())
    #expect(String(describing: decoded.channel) == frame.channel)
    #expect(RelayFrame(channel: decoded.channel, payload: decoded.payload).encode() == raw)
  }

  for message in stored.messages {
    let cbor = try bytes(message.cbor)
    switch message.direction {
    case "request":
      #expect(try CBOREncoder().encode(ControlRequest.decode(cbor)) == cbor)
    case "response":
      #expect(try CBOREncoder().encode(ControlResponse.decode(cbor)) == cbor)
    default:
      Issue.record("unknown direction \(message.direction)")
    }
  }

  // Deflate output differs between implementations, so a deflated frame is checked by what it inflates to.
  for deflated in stored.deflated {
    let raw = try bytes(deflated.frame)
    let payload = try bytes(deflated.payload)
    #expect(raw[0] == RelayChannel.control.rawValue | Relay.deflateFlag)
    var parser = RelayFrameParser(from: .host)
    parser.append(Relay.preamble + raw)
    #expect(try parser.next() == RelayFrame(channel: .control, payload: payload))
    _ = try ControlResponse.decode(payload)
  }

  for input in stored.inputs {
    let payload = try bytes(input.payload)
    #expect(try InputEvent(payload).encode() == payload)
  }
  for blob in stored.blobs {
    let payload = try bytes(blob.payload)
    #expect(try Blob(payload).encode() == payload)
  }
  for packet in stored.videoPackets {
    let payload = try bytes(packet.payload)
    #expect(try VideoPacket(payload).encode() == payload)
  }

  for identity in stored.identities {
    let point = try bytes(identity.point)
    #expect(hex(Data(SHA256.hash(data: point))) == identity.key)
  }

  let secret = try bytes(stored.pairing.secret)
  for code in stored.pairing.codes {
    #expect(Pairing.code(secret: secret, index: code.index) == code.code)
  }
  for commitment in stored.pairing.commitments {
    let role = try #require(Passkey.Role(rawValue: commitment.role))
    let nonce = try bytes(commitment.nonce)
    let computed = Passkey.commitment(
      role: role, ownKey: commitment.ownKey, peerKey: commitment.peerKey, round: commitment.round,
      nonce: nonce, bit: commitment.bit
    )
    #expect(hex(computed) == commitment.commitment)
  }
}

private struct Vectors: Codable, Equatable {
  struct Frame: Codable, Equatable {
    var channel: String
    var frame: String
  }

  struct Message: Codable, Equatable {
    var direction: String
    var cbor: String
  }

  struct Deflated: Codable, Equatable {
    var frame: String
    var payload: String
  }

  struct Payload: Codable, Equatable {
    var payload: String
  }

  struct Identity: Codable, Equatable {
    var point: String
    var key: String
  }

  struct Code: Codable, Equatable {
    var index: UInt64
    var code: String
  }

  struct PairingCommitment: Codable, Equatable {
    var role: UInt8
    var ownKey: String
    var peerKey: String
    var round: Int
    var bit: UInt8
    var nonce: String
    var commitment: String
  }

  struct PairingVectors: Codable, Equatable {
    var secret: String
    var codes: [Code]
    var commitments: [PairingCommitment]
  }

  var version: Int
  var preamble: String
  var frames: [Frame]
  var messages: [Message]
  var deflated: [Deflated]
  var inputs: [Payload]
  var blobs: [Payload]
  var videoPackets: [Payload]
  var identities: [Identity]
  var pairing: PairingVectors

  static func make() throws -> Vectors {
    let secret = Data((0..<32).map { UInt8($0) })
    let nonce = Data(repeating: 0x11, count: 16)
    let phoneKey = String(repeating: "cd", count: 32)
    let hostKey = String(repeating: "ab", count: 32)
    let code = "042917"
    // A real P-256 public key, as the 65-byte uncompressed point the Keychain gives: 04, X, Y.
    let point = try P256.Signing.PrivateKey(rawRepresentation: Data((1...32).map { UInt8($0) }))
      .publicKey.x963Representation
    let keyframe = VideoPacket(
      keyframe: true, sequence: 0x0A0B_0C0D, sentAt: 0x0102_0304_0506_0708,
      nalUnits: nalUnit(Data([0x40, 0x01, 0x0C])) + nalUnit(Data([0x26, 0x01, 0xAF, 0x09]))
    )
    let delta = VideoPacket(keyframe: false, sequence: 0x0A0B_0C0E, sentAt: 42, nalUnits: nalUnit(Data([0x02, 0x01, 0xD0])))

    let frames: [RelayFrame] = [
      RelayFrame(channel: .control, payload: try CBOREncoder().encode(ControlResponse.hello(host: HostInfo(
        computerName: "Studio", platform: .macos, features: [.launcher, .menuBar], controller: nil,
        locked: MacUser(name: "Ann", picture: nil, computerName: "Studio")
      )))),
      RelayFrame(channel: .video, payload: keyframe.encode()),
      RelayFrame(channel: .audio, payload: Data(repeating: 0x7A, count: 12)),
      RelayFrame(channel: .input, payload: InputEvent.key(keysym: Keysym.commandLeft, down: true).encode()),
      RelayFrame(channel: .blob, payload: Blob.preview(jpeg: Data([0xFF, 0xD8, 0xFF])).encode()),
      RelayFrame(channel: .ping, payload: Data([0, 0, 0, 0, 0, 0, 0, 1])),
      RelayFrame(channel: .pong, payload: Data([0, 0, 0, 0, 0, 0, 0, 1])),
      RelayFrame(channel: .report, payload: ReceiverReport(
        bytes: 120_000, milliseconds: 250, queueDelay: 4, capacity: 180_000_000
      ).encode()),
      RelayFrame(channel: .videoPart, payload: Data(repeating: 0x5A, count: 6)),
      RelayFrame(channel: .bottle, payload: Data(Relay.bottleText.utf8)),
    ]

    let requests: [ControlRequest] = [
      .takeControl,
      .requestCode(client: ClientInfo(name: "iPhone")),
      .requestCode(client: ClientInfo(name: "iPad", kind: .ipad)),
      .requestCode(client: ClientInfo(name: "Duo", kind: .duo)),
      .requestCode(client: ClientInfo(name: "Pixel", kind: .android)),
      .requestCode(client: ClientInfo(name: "Mate", kind: .harmony)),
      .requestCode(client: ClientInfo(name: "Mac", kind: .mac)),
      .requestCode(client: ClientInfo(name: "PC", kind: .pc)),
      .authenticate(password: "pw", client: ClientInfo(name: "iPad", kind: .ipad)),
      .beginSession(options: SessionOptions(
        display: DisplaySize(width: 1180, height: 2556), maxBitrate: 20_000_000,
        fullChroma: true, hdr: false, maxFPS: nil, fitsContent: true,
        videoCodecs: [.hevc, .h264], audioCodecs: [.aacELD, .opus], audio: true
      ), role: .control),
      .resizeDisplay(DisplaySize(width: 1180, height: 2556)),
      .passkeyCommit(round: 0, commitment: Data(repeating: 0xAB, count: 32)),
      .unlock(password: "pw"),
      .setAudio(on: false),
      .captureFailed(reason: .background),
      .captureFailed(reason: .off),
      .fetchDockMenu(path: "/Applications/Safari.app"),
      .pressDockMenuItem(path: "/Applications/Safari.app", item: [0, 1]),
      .setTouchBarValue(pid: 501, path: [0, 2], value: 0.5),
      .subscribeWindowSettled,
      .subscribeClipboard,
      .fetchClipboard,
      .setClipboard(text: "hello"),
      .setMaxFPS(fps: 2),
      .setScale(scale: 0.75),
      .subscribeClipboardImage,
      .fetchClipboardImage,
      .setClipboardImage(image: ClipboardImageInfo(id: "img_1", mime: "image/png", size: 128, width: 64, height: 64)),
      .fileTransferStart(file: FileTransferInfo(
        id: "xfer_1", name: "photo.jpg", size: 1024, mime: "image/jpeg", sha256: nil, chunkSize: 262_144
      )),
      .fileTransferFinish(id: "xfer_1", sha256: String(repeating: "ab", count: 32)),
      .fileTransferCancel(id: "xfer_1"),
      .fetchHostFiles,
      .requestHostFile(id: "host_1"),
      .subscribeHostFiles,
      .fetchHostFeatures,
      .subscribeAuthPrompts,
      .authPromptRespond(id: "auth_1", approved: true, password: "secret"),
      .authPromptRespond(id: "auth_1", approved: false, password: nil),
      .restartManagedService(service: .orca),
      .restartManagedService(service: .pinnaceHostSelf),
      .subscribeCursorShape,
      .setDesktopMode(mode: .fullDesktop, display: nil),
      .setDesktopMode(mode: .fullDesktop, display: DisplaySize(width: 2560, height: 1440)),
      .setDesktopMode(mode: .singleApp, display: nil),
      .setAudioConfig(profile: .auto, bitrate: nil),
      .setAudioConfig(profile: .opusHigh, bitrate: 192_000),
      .setAudioConfig(profile: .auto, bitrate: nil, deliveryMode: .qualityPriority, muteHostAudio: false),
      .setAudioConfig(profile: .pcmLossless, bitrate: nil, deliveryMode: .lowLatency, muteHostAudio: true),
    ]
    let responses: [ControlResponse] = [
      .sessionReady(display: DisplaySize(width: 1180, height: 2556), videoCodec: .hevc, audioCodec: .aacELD),
      .textInputFocus(state: nil),
      .controller(.other(name: "iPad"), showsWindow: false),
      .screenLocked(user: MacUser(name: "Ann", picture: nil, computerName: "Studio")),
      .unlockFailed(reason: .wrongPassword),
      .unlockFailed(reason: .tooManyAttempts),
      .captureWanted(camera: CameraWant(size: DisplaySize(width: 1280, height: 720), fps: 30, codecs: [.hevc, .h264])),
      .captureWanted(camera: nil),
      .requestCameraKeyframe,
      .dockMenu(path: "/Applications/Safari.app", items: [
        MenuItem(title: "Options", submenu: [MenuItem(title: "Open at Login", mark: "✓")]),
        MenuItem(title: "", isEnabled: false),
        MenuItem(title: "Quit"),
      ]),
      .touchBar(pid: 501, items: [
        .buttons([TouchBarButton(path: [0, 0], symbol: "paintpalette", color: 0xFF2600, isSelected: true)]),
        .slider(TouchBarSlider(path: [0, 1], title: "R", value: 0.5, color: 0xFF383C)),
      ]),
      .windowSettled(id: 4242, width: 1180, height: 2556),
      .clipboard(text: "hello"),
      .clipboard(text: nil),
      .clipboardImage(image: ClipboardImageInfo(id: "img_1", mime: "image/png", size: 128, width: 64, height: 64)),
      .clipboardImage(image: nil),
      .fileTransferAck(id: "xfer_1", accepted: true, reason: nil),
      .fileTransferAck(id: "xfer_1", accepted: false, reason: "too large"),
      .fileTransferProgress(id: "xfer_1", bytesTransferred: 512),
      .fileTransferCompleted(id: "xfer_1", savedPath: "/Users/ada/Downloads/Veil/photo.jpg", sha256: String(repeating: "ab", count: 32)),
      .fileTransferFailed(id: "xfer_1", reason: "cancelled"),
      .hostFiles(files: [FileTransferInfo(
        id: "host_1", name: "notes.txt", size: 42, mime: nil, sha256: nil, chunkSize: 262_144
      )]),
      .fileTransferStart(file: FileTransferInfo(
        id: "host_1", name: "notes.txt", size: 42, mime: nil, sha256: nil, chunkSize: 262_144
      )),
      .hostFeatures(features: [.launcher, .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard]),
      .hostFeatures(features: [
        .launcher, .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard,
        .stylusPressure, .authApproval, .processRecovery, .cursorShape,
      ]),
      .hostFeatures(features: [
        .launcher, .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard,
        .stylusPressure, .authApproval, .processRecovery, .cursorShape, .fullDesktop,
      ]),
      .authPromptDetected(prompt: AuthPromptInfo(
        id: "auth_1", kind: .touchID, appName: "SecurityAgent",
        bundleID: "com.apple.SecurityAgent", reason: "Install helper"
      )),
      .authPromptDismissed(id: "auth_1"),
      .authPromptResult(id: "auth_1", ok: true, reason: nil),
      .authPromptResult(id: "auth_1", ok: false, reason: "wrong password"),
      .managedServiceRestarted(service: .orca, ok: true, message: "restarted"),
      .managedServiceRestarted(service: .pinnaceHostSelf, ok: false, message: nil),
      .cursorShape(shape: .iBeam),
      .desktopMode(mode: .fullDesktop, display: DisplaySize(width: 2560, height: 1440)),
      .desktopMode(mode: .singleApp, display: DisplaySize(width: 1180, height: 2556)),
      .audioConfigApplied(config: AudioStreamConfig(
        profile: .pcmLossless,
        codec: .pcmInt16LE,
        sampleRate: 48_000,
        channels: 2,
        frameDurationMs: 5,
        bitrate: 1_536_000,
        primingFrames: 0,
        generation: 1
      )),
      .audioConfigApplied(config: AudioStreamConfig(
        profile: .opusHigh,
        codec: .opus,
        sampleRate: 48_000,
        channels: 2,
        frameDurationMs: 10,
        bitrate: 192_000,
        primingFrames: 312,
        generation: 2
      )),
      .audioConfigApplied(config: AudioStreamConfig(
        profile: .pcmLossless,
        codec: .pcmInt16LE,
        sampleRate: 48_000,
        channels: 2,
        frameDurationMs: 20,
        bitrate: 1_536_000,
        primingFrames: 0,
        generation: 3,
        deliveryMode: .qualityPriority,
        muteHostAudio: false,
        captureSourceRate: 48_000,
        capturePath: "tap-only-48k-reliable"
      )),
      .hostFeatures(features: [.highFidelityAudio]),
    ]
    let messages = try requests.map { Message(direction: "request", cbor: hex(try CBOREncoder().encode($0))) }
      + responses.map { Message(direction: "response", cbor: hex(try CBOREncoder().encode($0))) }
    let launcher = try CBOREncoder().encode(ControlResponse.launcher(contents: LauncherContents(
      windows: [],
      dock: [],
      apps: ["Calendar", "Mail", "Maps", "Music", "Notes", "Photos", "Reminders", "Safari"].map {
        LauncherApp(path: "/System/Applications/\($0).app", name: $0, fileName: $0)
      }
    )))

    let inputs: [InputEvent] = [
      .pointer(x: 0.25, y: 1, buttons: PointerButtons.left.rawValue),
      .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.125, phase: .changed),
      .scroll(x: 0.5, y: 0.5, dx: 0, dy: 0.5, phase: .momentumBegan),
      .magnify(x: 0.5, y: 0.5, amount: -0.5, phase: .ended),
      .key(keysym: Keysym.returnKey, down: false),
      .stylus(x: 0.5, y: 0.25, pressure: 0.75, tiltX: -0.25, tiltY: 0.5, buttons: PointerButtons.left.rawValue, phase: .move),
      .stylus(x: 0.5, y: 0.25, pressure: 0, tiltX: 0, tiltY: 0, buttons: 0, phase: .hover),
    ]
    let blobs: [Blob] = [
      .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50, 0x4E, 0x47])),
      .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8])),
      .preview(jpeg: Data()),
      .touchBarPreview(title: "新标签页", jpeg: Data([0xFF])),
      .clipboardImage(id: "img_01", data: Data([0x89, 0x50, 0x4E, 0x47])),
      .fileChunk(transferID: "xfer-1", chunkIndex: 0, data: Data([0x01, 0x02, 0x03])),
    ]

    let codes = [0, 1, 1_000_000].map { UInt64($0) }
    let commitments = try [0, 19].map { round in
      let bit = try #require(Passkey.bit(round, of: code))
      return PairingCommitment(
        role: Passkey.Role.phone.rawValue, ownKey: phoneKey, peerKey: hostKey, round: round, bit: bit,
        nonce: hex(nonce), commitment: hex(Passkey.commitment(
          role: .phone, ownKey: phoneKey, peerKey: hostKey, round: round, nonce: nonce, bit: bit
        ))
      )
    }

    return Vectors(
      version: 1,
      preamble: hex(Relay.preamble),
      frames: frames.map { Frame(channel: String(describing: $0.channel), frame: hex($0.encode())) },
      messages: messages,
      deflated: [Deflated(frame: hex(RelayFrame(channel: .control, payload: launcher).encode()), payload: hex(launcher))],
      inputs: inputs.map { Payload(payload: hex($0.encode())) },
      blobs: blobs.map { Payload(payload: hex($0.encode())) },
      videoPackets: [keyframe, delta].map { Payload(payload: hex($0.encode())) },
      identities: [Identity(point: hex(point), key: hex(Data(SHA256.hash(data: point))))],
      pairing: PairingVectors(
        secret: hex(secret),
        codes: codes.map { Code(index: $0, code: Pairing.code(secret: secret, index: $0)) },
        commitments: commitments
      )
    )
  }
}

private func nalUnit(_ unit: Data) -> Data {
  var data = Data()
  withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
  data.append(unit)
  return data
}

private func hex(_ data: Data) -> String {
  data.map { String(format: "%02x", $0) }.joined()
}

private func bytes(_ hex: String) throws -> Data {
  let values = try stride(from: 0, to: hex.count, by: 2).map { offset in
    let start = hex.index(hex.startIndex, offsetBy: offset)
    return try #require(UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16))
  }
  return Data(values)
}
