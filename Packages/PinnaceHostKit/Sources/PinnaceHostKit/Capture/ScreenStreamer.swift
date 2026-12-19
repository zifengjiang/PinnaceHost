import AVFoundation
import CoreMedia
import Foundation
import os
import PinnaceProtocol
@preconcurrency import ScreenCaptureKit
import Synchronization
import VideoToolbox

private let log = Logger.host("ScreenStreamer")

/// Abstract capture-stream session allowing deterministic startup/stop race tests without a live `SCStream`.
public protocol CaptureStreamSession: AnyObject, Sendable {
  var scStream: SCStream? { get }
  func startCapture() async throws
  func stopCapture(_ completionHandler: (@Sendable ((any Error)?) -> Void)?)
  func updateConfiguration(_ config: SCStreamConfiguration) async throws
}

private final class LiveSCStreamSession: CaptureStreamSession, @unchecked Sendable {
  let rawStream: SCStream

  var scStream: SCStream? { rawStream }

  init(_ stream: SCStream) {
    self.rawStream = stream
  }

  func startCapture() async throws {
    try await rawStream.startCapture()
  }

  func stopCapture(_ completionHandler: (@Sendable ((any Error)?) -> Void)?) {
    if let completionHandler {
      rawStream.stopCapture(completionHandler: completionHandler)
    } else {
      rawStream.stopCapture { _ in }
    }
  }

  func updateConfiguration(_ config: SCStreamConfiguration) async throws {
    try await rawStream.updateConfiguration(config)
  }
}

/// Streams one display to a phone: captures it with ScreenCaptureKit, without the pointer, encodes it as low-latency
/// HEVC, and follows the network with the bitrate.
///
/// The bitrate is what the link is believed to carry, not what the picture needs now, so a sudden scroll is sent as
/// sharp as the link allows. The phone's most is the target: the phone sets it to its level's ceiling on a network
/// whose data costs nothing, and to its floor on a metered one. The bitrate starts at `initialBitrate` and climbs
/// rapidly until a queue or slow frame shows the link's ceiling, so a LAN reaches the ceiling within half a second
/// without swamping a slower link. It holds while the screen is still, drops in one step to the link's measured speed
/// once frames queue, and climbs back whenever a large frame or steady motion shows room. The frame rate follows the
/// bitrate; the video's size and chroma only step down once it has stayed low. For a phone with an HDR screen the video
/// is 10-bit Display P3 with HLG throughout, from ScreenCaptureKit's canonical HDR capture. Everything runs on `queue`,
/// the session's own, which callers must be on too.
public final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  public struct CaptureTarget: Equatable, Sendable {
    public var displayID: CGDirectDisplayID
    public var menuBarHeight: Int
    public var geometry: DisplaySize
    public var desktopMode: DesktopMode

    public init(
      displayID: CGDirectDisplayID,
      menuBarHeight: Int,
      geometry: DisplaySize,
      desktopMode: DesktopMode
    ) {
      self.displayID = displayID
      self.menuBarHeight = menuBarHeight
      self.geometry = geometry
      self.desktopMode = desktopMode
    }
  }

  /// Optional testability seams for injecting controlled display-discovery, audio-tap, and capture-stream lifecycles.
  public struct StartupHooks: Sendable {
    public var prepareDisplay: @Sendable (_ displayID: CGDirectDisplayID, _ desktopMode: DesktopMode) async throws -> Void
    public var makeAudioTap: @Sendable (
      _ queue: DispatchQueue,
      _ muteHostAudio: Bool,
      _ deliveryMode: AudioDeliveryMode,
      _ onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void
    ) -> any SystemAudioTapping
    public var makeStream: @Sendable () throws -> any CaptureStreamSession

    public init(
      prepareDisplay: @escaping @Sendable (_ displayID: CGDirectDisplayID, _ desktopMode: DesktopMode) async throws -> Void,
      makeAudioTap: @escaping @Sendable (
        _ queue: DispatchQueue,
        _ muteHostAudio: Bool,
        _ deliveryMode: AudioDeliveryMode,
        _ onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void
      ) -> any SystemAudioTapping,
      makeStream: @escaping @Sendable () throws -> any CaptureStreamSession
    ) {
      self.prepareDisplay = prepareDisplay
      self.makeAudioTap = makeAudioTap
      self.makeStream = makeStream
    }
  }

  private static let minimumBitrate = 400_000
  private static let startBitrate = 20_000_000
  private static let fastStartBitrate = 40_000_000

  private static func initialBitrate(for maxBitrate: Int) -> Int {
    min(maxBitrate, maxBitrate >= 60_000_000 ? fastStartBitrate : startBitrate)
  }

  private var displayID: CGDirectDisplayID
  /// The menu bar at the display's top, which `.singleApp` leaves out; see `VirtualDisplay.menuBarHeight`. The strip
  /// at the bottom is left out too in `.singleApp`, see `VirtualDisplay.dockStrip`. Ignored in `.fullDesktop`.
  private var menuBarHeight: Int
  private var desktopMode: DesktopMode
  private let queue: DispatchQueue
  private let queueKey = DispatchSpecificKey<UInt8>()
  private let send: @Sendable (RelayChannel, Data) -> Void
  private let onQuality: (StreamQuality) -> Void
  /// Video bytes the session has yet to hand to the network.
  private let backlog: () -> Int
  private let startupHooks: StartupHooks?
  private var stream: (any CaptureStreamSession)?
  /// Whether `start()` succeeded in starting audio & capture loop.
  private var hasStarted = false
  /// Monotonic capture target generation to discard stale async capture restarts.
  private var captureGeneration: UInt64 = 0
  private var recoveryAttempts = 0
  /// `stop()` was called, maybe before the capture had started.
  private var isStopped = false
  private var geometry: DisplaySize
  private var maxBitrate: Int
  /// The most frames a second the phone wants, at most the capture's 60 (updated dynamically via `setMaxFrameRate`).
  private var maxFrameRate: Int
  /// Optional client-requested maximum encoding scale (`0.25...1.0`), capping capture/encoder size without resizing the virtual display.
  private var clientMaxScale = 1.0
  /// Optional base pixel size override used in unit tests without a live `CGDirectDisplayID`.
  private let baseSizeOverride: DisplaySize?
  /// Send only what the picture needs; see `SessionOptions.fitsContent`.
  private var fitsContent: Bool
  /// The video sent since `start`, for the log.
  private var sent = (start: ContinuousClock.now, bytes: 0)
  /// The phone decodes 4:4:4.
  private let fullChromaAllowed: Bool
  /// The phone's screen shows HDR.
  private let highDynamicRange: Bool
  /// Network resolution tier (`1.0`, `0.75`, `0.5`), kept separate from `quality.scale` because a 1x non-HiDPI display
  /// already encodes at its native pixel ratio (< 1.0) even at the top tier.
  private var ladderScale = 1.0
  private var quality: StreamQuality
  private var encoder: VTCompressionSession?
  private var encoderFormat: (width: Int, height: Int, pixelFormat: OSType)?
  private let audioPipeline: AudioPipeline
  private let audioActivity: AudioActivityTracker
  private let audioPathHint: @Sendable () -> AudioPathHint
  /// The Mac's sound, tapped for as long as the stream runs. Defaults to muted on the Mac (`muteHostAudio = true`,
  /// `CATapMutedWhenTapped`) so local speakers stay silent while the client plays audio, unless the client explicitly
  /// sets `muteHostAudio: false` to enable simultaneous Mac speaker playback.
  private var systemAudio: (any SystemAudioTapping)?
  private var muteHostAudio: Bool
  private var activeDeliveryMode: AudioDeliveryMode = .lowLatency
  private var audioExtendedDiagnosticsEnabled: Bool = false
  /// Whether the Mac's sound is encoded and sent; see `SessionOptions.audio`. Off, the sound is still tapped,
  /// but nothing is encoded.
  private var sendsAudio: Bool
  /// The newest captured frame not yet encoded, held back while the network catches up.
  private var pending: CVPixelBuffer?
  /// The last frame encoded, encoded again a few times once the screen stops changing, each pass sharper than the
  /// one before at the same bitrate.
  private var last: (frame: CVPixelBuffer, time: ContinuousClock.Instant, passes: Int)?
  private var encoding = 0
  /// The next video packet's `VideoPacket.sequence`.
  private var sequence: UInt32 = 0
  /// When the last frame went to the encoder. Capture always runs at 60 frames a second, and a lower rate is kept by
  /// skipping frames here: changing the capture's rate stalls its queue, which is the session's, for up to 100 ms.
  private var lastEncode = ContinuousClock.now - .seconds(1)
  private var needsKeyframe = true
  private var lastCut = ContinuousClock.now - .seconds(10)
  /// When the video's size or chroma last changed. Each change restarts the capture, which holds frames up for a moment.
  private var lastReshape = ContinuousClock.now
  /// When the bitrate last allowed the current size and chroma; they step down only once it hasn't for a while.
  private var shapeAllowed = ContinuousClock.now
  /// Whether the phone has reported how fast the link is. Until then the size and chroma follow the bitrate at once.
  private var measured = false
  /// The queue delays of the last two reports that carried video, newest last.
  private var delays = (0, 0)
  /// What the stream did since the log's last line, written there once a second while there is anything to say.
  private var second = Second()
  /// Why the frame in `pending` wasn't encoded when it last could have been. A newer frame replaces it, and the log
  /// counts it under this.
  private var held = Skip.pacing

  /// Why a captured frame never reached the phone.
  private enum Skip: String, CaseIterable {
    /// It wasn't due yet at the frame rate, the encoder was busy with two, the network was behind, or the encoder
    /// gave it up to keep to the bitrate.
    case pacing, encoder, backlog, dropped
  }

  private struct Second {
    var frames = 0
    var keyframes = 0
    var skipped: [Skip: Int] = [:]
    /// The most video bytes that waited for the network.
    var backlog = 0
    /// The phone's last report: its queue delay in milliseconds, and the link's speed if a frame showed it.
    var delay: Int?
    var link: Int?
  }
  /// Retries a held frame, encodes a still screen's sharper passes and writes the log, every 8 ms while any of them
  /// has work; suspended, `isTicking` false, while the screen stays still, and woken by the next frame.
  private var timer: DispatchSourceTimer?
  private var isTicking = false
  private var isReconfiguring = false
  private var needsReconfigure = false

  public init(
    displayID: CGDirectDisplayID,
    menuBarHeight: Int,
    geometry: DisplaySize,
    desktopMode: DesktopMode = .singleApp,
    maxBitrate: Int,
    maxFrameRate: Int,
    fitsContent: Bool,
    fullChromaAllowed: Bool,
    highDynamicRange: Bool,
    audio: Bool,
    queue: DispatchQueue,
    send: @escaping @Sendable (RelayChannel, Data) -> Void,
    sendReliableAudio: (@Sendable (Data) -> Void)? = nil,
    onQuality: @escaping (StreamQuality) -> Void,
    backlog: @escaping () -> Int,
    baseSizeOverride: DisplaySize? = nil,
    audioPathHint: @escaping @Sendable () -> AudioPathHint = { .lanDirect },
    muteHostAudio: Bool = SystemAudioTapTopology.defaultMuteHostAudio,
    audioActivityClockNs: (@Sendable () -> UInt64)? = nil,
    startupHooks: StartupHooks? = nil
  ) {
    self.displayID = displayID
    self.menuBarHeight = menuBarHeight
    self.desktopMode = desktopMode
    self.geometry = geometry
    self.maxBitrate = maxBitrate
    self.maxFrameRate = min(max(maxFrameRate, 1), 60)
    self.baseSizeOverride = baseSizeOverride
    self.audioPathHint = audioPathHint
    self.muteHostAudio = muteHostAudio
    self.startupHooks = startupHooks
    self.fitsContent = fitsContent
    self.fullChromaAllowed = fullChromaAllowed
    self.highDynamicRange = highDynamicRange
    self.sendsAudio = audio
    self.queue = queue
    self.send = send
    self.onQuality = onQuality
    self.backlog = backlog
    self.audioActivity = if let audioActivityClockNs {
      AudioActivityTracker(clockNs: audioActivityClockNs)
    } else {
      AudioActivityTracker()
    }
    self.audioPipeline = AudioPipeline(
      enabled: audio,
      send: { data in send(.audio, data) },
      sendReliable: sendReliableAudio
    )
    let start = Self.initialBitrate(for: maxBitrate)
    quality = StreamQuality(bitrate: start, fps: 30, fullChroma: false, scale: 1, hdr: highDynamicRange)
    super.init()
    queue.setSpecific(key: queueKey, value: 1)
    let initial = ladder(for: start)
    ladderScale = initial.tierScale
    quality = initial.quality
  }

  /// Starts capturing. A display just made takes a moment to be shareable, so this waits up to two seconds for it.
  public func start() async throws {
    let snapshot = await withCheckedContinuation { (continuation: CheckedContinuation<(
      gen: UInt64, displayID: CGDirectDisplayID, desktopMode: DesktopMode, config: SCStreamConfiguration, stopped: Bool,
      requestedSize: DisplaySize, baseSize: DisplaySize
    ), Never>) in
      queue.async { [self] in
        let base = captureBaseSize()
        continuation.resume(returning: (
          captureGeneration, displayID, desktopMode, configuration(), isStopped, geometry,
          DisplaySize(width: base.width, height: base.height)
        ))
      }
    }
    guard !snapshot.stopped else { return }

    let liveShared: (content: SCShareableContent, display: SCDisplay)?
    if let startupHooks {
      try await startupHooks.prepareDisplay(snapshot.displayID, snapshot.desktopMode)
      liveShared = nil
    } else {
      guard let shared = try await shareableDisplay(for: snapshot.displayID, desktopMode: snapshot.desktopMode) else {
        return
      }
      liveShared = shared
    }

    // Atomically check `!isStopped`, start `tap`, and register `self.systemAudio` on `queue` so a concurrent `stop()`
    // can never miss an in-flight `tap.start()` and leave the host Mac muted.
    let startedTap: (tap: any SystemAudioTapping, initialMute: Bool, initialMode: AudioDeliveryMode)? =
      try await withCheckedThrowingContinuation { continuation in
        queue.async { [self] in
          guard !isStopped else {
            continuation.resume(returning: nil)
            return
          }
          let pipeline = self.audioPipeline
          let activity = self.audioActivity
          let initialMute = self.muteHostAudio
          let initialMode = self.activeDeliveryMode
          let onBuffer: @Sendable (AVAudioPCMBuffer, UInt64) -> Void = { [weak pipeline] buffer, capturedAtUs in
            activity.observe(buffer)
            pipeline?.ingest(buffer, capturedAtUs: capturedAtUs)
          }
          let tap: any SystemAudioTapping = if let startupHooks {
            startupHooks.makeAudioTap(pipeline.queue, initialMute, initialMode, onBuffer)
          } else {
            SystemAudioTap(
              queue: pipeline.queue,
              muteHostAudio: initialMute,
              deliveryMode: initialMode,
              onBuffer: onBuffer
            )
          }
          do {
            try tap.start()
          } catch {
            tap.stop()
            continuation.resume(throwing: error)
            return
          }
          self.systemAudio = tap
          continuation.resume(returning: (tap, initialMute, initialMode))
        }
      }
    guard let startedTap else { return }

    let tap = startedTap.tap
    let initialMute = startedTap.initialMute
    let initialMode = startedTap.initialMode

    let stream: any CaptureStreamSession
    do {
      if let startupHooks {
        stream = try startupHooks.makeStream()
      } else {
        guard let shared = liveShared else { throw StreamerError.displayNotShareable }
        let filter = Self.makeContentFilter(display: shared.display, in: shared.content, desktopMode: snapshot.desktopMode)
        let scStream = SCStream(filter: filter, configuration: snapshot.config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        stream = LiveSCStreamSession(scStream)
      }
      try await stream.startCapture()
    } catch {
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        queue.async { [self] in
          if self.systemAudio === tap {
            self.systemAudio = nil
            tap.stop()
          }
          if isStopped {
            audioPipeline.stop()
          }
          done.resume()
        }
      }
      throw error
    }

    let didFinishStart = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
      queue.async { [self] in
        // The phone went while the capture started: nothing else would stop it, and the Mac would go on recording.
        guard !isStopped else {
          if self.systemAudio === tap {
            self.systemAudio = nil
            tap.stop()
          }
          audioPipeline.stop()
          stream.stopCapture { _ in }
          done.resume(returning: false)
          return
        }
        hasStarted = true
        if muteHostAudio != initialMute {
          tap.setMuteHostAudio(muteHostAudio)
        }
        if activeDeliveryMode != initialMode {
          tap.setDeliveryMode(activeDeliveryMode)
        }
        onQuality(quality)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        wake()
        if captureGeneration != snapshot.gen {
          stream.stopCapture { _ in }
          restartStream()
          done.resume(returning: true)
          return
        }
        self.stream = stream
        if needsReconfigure { reconfigure() }
        done.resume(returning: true)
      }
    }
    guard didFinishStart else { return }
    log.info("Capturing display \(snapshot.displayID) at \(snapshot.baseSize.width)x\(snapshot.baseSize.height) (requested \(snapshot.requestedSize.width)x\(snapshot.requestedSize.height), mode \(String(describing: snapshot.desktopMode)))")
  }

  public func stop() {
    let runStop = { [self] in
      _ = stopOnQueue(detachMutedAudioWindowNs: nil)
    }
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      runStop()
    } else {
      queue.sync(execute: runStop)
    }
  }

  /// Stops screen/video/network-audio streaming immediately; if the Mac speakers are currently muted and real audio
  /// activity was observed within `recentWindowNs`, detaches and returns the still-muted `SystemAudioTapping` handle
  /// so `HostModel` can pause active media before releasing local speakers. Otherwise stops the tap synchronously.
  public func stopDetachingMutedAudioIfRecentlyActive(
    recentWindowNs: UInt64 = AudioActivityTracker.defaultRecentActivityWindowNs
  ) -> MutedAudioHandoff? {
    let runStop = { [self] in
      stopOnQueue(detachMutedAudioWindowNs: recentWindowNs)
    }
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      return runStop()
    }
    return queue.sync(execute: runStop)
  }

  private func stopOnQueue(detachMutedAudioWindowNs: UInt64?) -> MutedAudioHandoff? {
    guard !isStopped else { return nil }
    isStopped = true
    captureGeneration &+= 1
    // A suspended source can't be let go of.
    wake()
    timer?.cancel()
    timer = nil
    stream?.stopCapture { _ in }
    stream = nil
    let handoff: MutedAudioHandoff?
    if let windowNs = detachMutedAudioWindowNs,
       let tap = systemAudio,
       muteHostAudio,
       audioActivity.wasRecentlyActive(within: windowNs) {
      systemAudio = nil
      handoff = MutedAudioHandoff(tap: tap, activity: audioActivity)
    } else {
      systemAudio?.stop()
      systemAudio = nil
      handoff = nil
    }
    audioPipeline.stop()
    encoder.map(VTCompressionSessionInvalidate)
    encoder = nil
    return handoff
  }

  /// Switches the capture target (display ID, desktop mode, menu bar crop, and/or geometry) mid-session without
  /// tearing down the session's audio tap or video packet sequence.
  public func setCaptureTarget(_ target: CaptureTarget) {
    guard !isStopped else { return }
    let sameFilterTarget = target.displayID == displayID
      && target.desktopMode == desktopMode
      && target.menuBarHeight == menuBarHeight
    if sameFilterTarget {
      if target.geometry != geometry {
        displayResized(to: target.geometry)
      } else {
        requestKeyframe()
      }
      return
    }
    displayID = target.displayID
    menuBarHeight = target.menuBarHeight
    geometry = target.geometry
    desktopMode = target.desktopMode
    pending = nil
    last = nil
    needsKeyframe = true
    let previous = quality
    let updated = ladder(for: quality.bitrate)
    ladderScale = updated.tierScale
    quality = updated.quality
    lastReshape = .now
    if quality != previous { onQuality(quality) }
    captureGeneration &+= 1
    recoveryAttempts = 0
    guard hasStarted else { return }
    restartStream()
  }

  /// Follows the display to its new size.
  public func displayResized(to geometry: DisplaySize) {
    self.geometry = geometry
    needsKeyframe = true
    reshapeDisplay()
  }

  /// Follows the display's points changing, which crops a different area of it.
  public func displayChanged() {
    reshapeDisplay()
  }

  private func reshapeDisplay() {
    let previous = quality
    let updated = ladder(for: quality.bitrate)
    ladderScale = updated.tierScale
    quality = updated.quality
    lastReshape = .now
    reconfigure()
    if quality != previous { onQuality(quality) }
  }

  /// On a still screen, which captures nothing new, the last frame goes again as the keyframe.
  public func requestKeyframe() {
    needsKeyframe = true
    pending = pending ?? last?.frame
    wake()
  }

  /// Follows `bitrate`, the new most the phone allows: down to it at once, or up from where the bitrate is, or
  /// `initialBitrate`, climbing as the link shows room, as a new session does.
  public func setMaxBitrate(_ bitrate: Int) {
    maxBitrate = bitrate
    change(
      bitrate: min(bitrate, max(quality.bitrate, Self.initialBitrate(for: bitrate))),
      because: "the phone allows \(bitrate / 1000) kbps"
    )
  }

  /// Changes `SessionOptions.fitsContent`. The encoder is made anew, starting from a keyframe, as its quality floor
  /// can't be lifted once set.
  public func setFitsContent(_ fits: Bool) {
    guard fits != fitsContent else { return }
    fitsContent = fits
    encoder.map(VTCompressionSessionInvalidate)
    encoder = nil
    change(bitrate: quality.bitrate, because: "fitting content turned \(fits ? "on" : "off")")
  }

  /// Dynamically caps the encoder/capture frame rate (`1...60` fps, e.g. 1–2 fps in PiP and 60 fps on resume).
  public func setMaxFrameRate(_ fps: Int) {
    let clamped = min(max(fps, 1), 60)
    guard clamped != maxFrameRate else { return }
    let oldFPS = quality.fps
    let oldCaptureFPS = captureFPS
    maxFrameRate = clamped
    if clamped > oldFPS {
      lastEncode = .now - .seconds(1)
    }
    change(
      bitrate: quality.bitrate,
      because: "the phone allows \(clamped) fps",
      bypassHold: false,
      forceReconfigure: captureFPS != oldCaptureFPS
    )
    if clamped > oldFPS || pending != nil {
      wake()
    }
  }

  /// Dynamically caps the encoding scale (`0.25...1.0`) without resizing the virtual display.
  public func setScale(_ scale: Double) {
    guard scale.isFinite else { return }
    let clamped = min(max(scale, 0.25), 1.0)
    guard abs(clamped - clientMaxScale) > 0.0001 else { return }
    clientMaxScale = clamped
    change(
      bitrate: quality.bitrate,
      because: String(format: "the phone requested scale ×%.2f", clamped),
      bypassHold: true
    )
  }

  /// Changes `SessionOptions.audio`: the sound is sent again from the next buffer on, or not at all.
  public func setAudio(_ on: Bool) {
    sendsAudio = on
    audioPipeline.setEnabled(on)
  }

  /// Switches the active high-fidelity audio profile / delivery mode / Mac mute policy mid-session and returns the
  /// concrete applied stream configuration.
  @discardableResult
  public func setAudioConfig(
    profile: AudioProfile,
    bitrate: Int?,
    deliveryMode: AudioDeliveryMode? = nil,
    muteHostAudio: Bool? = nil,
    includeExtendedDiagnostics: Bool = false,
    onApplied: (@Sendable (AudioStreamConfig) -> Void)? = nil
  ) -> AudioStreamConfig {
    let hint = audioPathHint()
    let currentBase = audioPipeline.currentConfig
    let currentMode = audioPipeline.currentDeliveryMode
    let targetMode: AudioDeliveryMode = profile == .legacyAACELD
      ? .lowLatency
      : (deliveryMode ?? activeDeliveryMode)
    let targetMute = muteHostAudio ?? self.muteHostAudio
    if includeExtendedDiagnostics {
      audioExtendedDiagnosticsEnabled = true
    }

    let resolvedProfile: AudioProfile = switch profile {
    case .auto:
      hint == .lanDirect ? .pcmLossless : .opusHigh
    default:
      profile
    }
    let expectedBitrate: Int = switch resolvedProfile {
    case .legacyAACELD:
      AudioCodecEngine.legacyAACELDBitrate
    case .pcmLossless, .auto:
      AudioCodecEngine.sampleRate * AudioCodecEngine.channels * 16
    case .opusHigh:
      min(AudioCodecEngine.maxOpusBitrate, max(AudioCodecEngine.minOpusBitrate, bitrate ?? AudioCodecEngine.defaultOpusHighBitrate))
    case .opusStandard:
      min(AudioCodecEngine.maxOpusBitrate, max(AudioCodecEngine.minOpusBitrate, bitrate ?? AudioCodecEngine.defaultOpusStandardBitrate))
    }

    let isMuteOnlySwitch = currentBase.profile == resolvedProfile
      && currentBase.bitrate == expectedBitrate
      && currentMode == targetMode
      && (currentBase.generation > 0 || resolvedProfile == .legacyAACELD)

    systemAudio?.setMuteHostAudio(targetMute)
    self.muteHostAudio = targetMute

    let notified = Mutex(false)
    let appliedBase: AudioStreamConfig
    if isMuteOnlySwitch {
      appliedBase = currentBase
    } else {
      systemAudio?.setDeliveryMode(targetMode)
      appliedBase = audioPipeline.configure(
        profile: profile,
        bitrate: bitrate,
        pathHint: hint,
        deliveryMode: targetMode,
        beforePacerResume: { [self] configured in
          self.activeDeliveryMode = configured.profile == .legacyAACELD ? .lowLatency : targetMode
          let enriched = self.enrichAudioConfig(configured)
          onApplied?(enriched)
          notified.withLock { $0 = true }
        }
      )
    }
    self.activeDeliveryMode = appliedBase.profile == .legacyAACELD ? .lowLatency : targetMode

    let enriched = enrichAudioConfig(appliedBase)
    if !notified.withLock({ $0 }) {
      onApplied?(enriched)
    }
    log.notice(
      "Audio config applied: profile=\(enriched.profile.rawValue) codec=\(enriched.codec.rawValue) mode=\(self.activeDeliveryMode.rawValue) muteMac=\(targetMute) frameMs=\(enriched.frameDurationMs) bitrate=\(enriched.bitrate) gen=\(enriched.generation) muteOnly=\(isMuteOnlySwitch) hint=\(String(describing: hint), privacy: .public)"
    )
    return enriched
  }

  public var currentAudioConfig: AudioStreamConfig {
    enrichAudioConfig(audioPipeline.currentConfig)
  }

  /// Whether local Mac speakers are currently muted while streaming audio (`true` by default).
  public var isHostAudioMuted: Bool { muteHostAudio }

  private func enrichAudioConfig(_ base: AudioStreamConfig) -> AudioStreamConfig {
    guard audioExtendedDiagnosticsEnabled else { return base }
    let effectiveMode: AudioDeliveryMode = base.profile == .legacyAACELD ? .lowLatency : activeDeliveryMode
    let diag = systemAudio?.currentDiagnostics(deliveryMode: effectiveMode) ?? AudioCaptureDiagnostics(
      sourceSampleRate: 48_000,
      capturePath: SystemAudioTapTopology.capturePathLabel(
        isTapOnly: true,
        sourceSampleRate: 48_000,
        deliveryMode: effectiveMode
      ),
      bufferFrames: Int(SystemAudioTapTopology.targetBufferFrames(for: effectiveMode)),
      muteHostAudio: muteHostAudio
    )
    var enriched = base
    enriched.deliveryMode = effectiveMode
    enriched.muteHostAudio = muteHostAudio
    enriched.captureSourceRate = diag.sourceSampleRate
    enriched.capturePath = diag.capturePath
    return enriched
  }

  /// Moves the bitrate with the phone's latest report, every quarter second.
  ///
  /// The network queues only when the video outruns it, and then each report finds frames later than the one before
  /// did; lowering the bitrate drains it again. A delay that stays put, such as Wi-Fi adds while it saves power between
  /// sparse frames, is no queue however long it is, and lowering the bitrate for it would never end.
  ///
  /// A large frame's speed across the link overstates what it carries steadily, as Wi-Fi sends in bursts, so the
  /// bitrate keeps to 70% of it.
  public func report(_ report: ReceiverReport) {
    let now = ContinuousClock.now
    let link = report.capacity.map { $0 * 7 / 10 }
    second.delay = report.queueDelay
    second.link = report.capacity ?? second.link
    // The frames the capture's restart held up arrive late without the network being at fault, and a few small frames
    // held up by a busy phone or Mac come late without any queue, which would hold more than they do.
    guard now - lastReshape > .seconds(1), report.bytes >= 16_000 else {
      return change(bitrate: quality.bitrate, because: "a report without enough video to judge by")
    }
    let delay = report.queueDelay
    let rise = delay - delays.1
    // A lone late frame is a Wi-Fi hiccup rather than a queue, so a long delay has to hold for two reports.
    let growing = delay >= 40 && rise >= 5 && delays.1 - delays.0 >= 5 || delay >= 200 && delays.1 >= 200 && rise >= 0
    delays = (delays.1, delay)
    if growing {
      lastCut = now
      // Frames queued behind one another arrive at the link's own speed, which the bitrate goes straight to. A large
      // frame after a pause can also be held back by TCP starting slowly again and seem slower than the link, so one
      // report never takes more than half. Without a frame large enough to tell, it steps down by a little.
      change(
        bitrate: min(max(link ?? quality.bitrate, quality.bitrate / 2), quality.bitrate * 85 / 100),
        because: "a queue: delay \(delays.0) then \(delays.1) ms, link \(link.map { "\($0 / 1000) kbps" } ?? "not shown")"
      )
      measured = true
      return
    }
    guard rise < 10, now - lastCut > .seconds(2) else {
      return change(bitrate: quality.bitrate, because: "holding after a cut or a rising delay")
    }
    // Motion that kept arriving without a queue building shows room too, though not how much: a link too fast for any
    // frame to take measurably long, as on a LAN (where frames finish in < 1.5 ms so `capacity` is nil), shows it only
    // this way. Before any queue or slow frame has been seen (`!measured`), double each 250 ms report so a fast scroll
    // reaches the ceiling within half a second; once a ceiling has been felt (`measured`), probe gently at +25%.
    let flowing = report.bytes * 8000 / max(report.milliseconds, 1) >= quality.bitrate / 10
    let blindClimb = measured ? quality.bitrate * 5 / 4 : quality.bitrate * 2
    let target = link ?? (flowing ? blindClimb : quality.bitrate)
    change(
      bitrate: measured ? max(target, quality.bitrate) : target,
      because: link.map { "the link showed \($0 / 1000) kbps" } ?? (flowing ? "video flowing without a queue" : "nothing to go by")
    )
    measured = measured || link != nil
  }

  // MARK: SCStreamOutput

  public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    guard !isStopped, stream === self.stream?.scStream else { return }
    switch type {
    case .screen:
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]]
      // Frames that only say nothing changed carry no picture.
      guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue, let frame = sample.imageBuffer
      else { return }
      recoveryAttempts = 0
      if pending != nil { second.skipped[held, default: 0] += 1 }
      pending = frame
      encodePending()
      wake()
    default:
      break
    }
  }

  public func stream(_ stream: SCStream, didStopWithError error: any Error) {
    log.error("Capture stopped: \(error.localizedDescription, privacy: .public)")
    guard !isStopped, stream === self.stream?.scStream, recoveryAttempts < 3 else { return }
    recoveryAttempts += 1
    let gen = captureGeneration
    queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
      guard let self, !self.isStopped, self.captureGeneration == gen else { return }
      self.restartStream()
    }
  }

  // MARK: Encoding

  private func tick() {
    let now = ContinuousClock.now
    let elapsed = (now - sent.start) / .seconds(1)
    if elapsed >= 1 {
      if second.frames > 0 || !second.skipped.isEmpty {
        let skipped = Skip.allCases.compactMap { reason in second.skipped[reason].map { "\($0) \(reason.rawValue)" } }
        let line = [
          "\(quality.summary) of \(maxBitrate / 1000) max\(fitsContent ? ", fitting content" : "")",
          "sent \(Int(Double(sent.bytes) * 8 / elapsed / 1000)) kbps in \(second.frames) frames, \(second.keyframes) key",
          "skipped \(skipped.isEmpty ? "none" : skipped.joined(separator: ", "))",
          "backlog up to \(second.backlog >> 10) KB",
          "delay \(second.delay.map { "\($0) ms" } ?? "not reported"), link \(second.link.map { "\($0 / 1000) kbps" } ?? "not shown")",
        ].joined(separator: "; ")
        log.notice("\(line, privacy: .public)")
      }
      second = Second()
      sent = (now, 0)
    }
    // A still screen gets sharper passes, one only when fitting content, and none while throttled in PiP (<= 5 fps).
    let passes = maxFrameRate <= 5 ? 0 : (fitsContent ? 1 : 3)
    if pending == nil, let last, last.passes < passes, now - last.time > .milliseconds(200) {
      self.last?.passes += 1
      self.last?.time = .now
      pending = last.frame
    }
    encodePending()
    guard pending == nil, (last?.passes ?? passes) >= passes, second.frames == 0, second.skipped.isEmpty else { return }
    isTicking = false
    timer?.suspend()
  }

  private func wake() {
    guard !isTicking, let timer else { return }
    isTicking = true
    // The second the log measures starts again; the time asleep sent nothing.
    sent = (.now, 0)
    timer.resume()
  }

  /// Encodes the newest frame unless the network is behind: then frames are skipped, never queued, so what the phone
  /// sees stays current.
  private func encodePending() {
    let now = ContinuousClock.now
    guard let frame = pending else { return }
    let waiting = backlog()
    second.backlog = max(second.backlog, waiting)
    // At the capture's full 60 fps `SCStream` already paces frames at 1/60 s, so gating again at 13.3 ms only turns
    // slight compositor jitter into beat-frequency holds. Also give `backlog` ~31 ms (~2 frames) of headroom so QUIC's
    // 10 ms delayed ACKs don't falsely skip scroll frames on an idle LAN.
    let pacingFactor = quality.fps <= 10 ? 0.95 : 0.8
    let hold: Skip? = if quality.fps < 60 && now - lastEncode < .seconds(pacingFactor / Double(quality.fps)) { .pacing }
      else if encoding >= 2 { .encoder }
      else if waiting >= max(256 << 10, quality.bitrate / 32) { .backlog }
      else { nil }
    if let hold {
      held = hold
      return
    }
    pending = nil
    lastEncode = now
    if last?.frame !== frame { last = (frame, .now, 0) }
    guard let encoder = encoder(for: frame) else { return }
    let keyframe = needsKeyframe
    needsKeyframe = false
    encoding += 1
    VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: frame, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      duration: .invalid, frameProperties: keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
      infoFlagsOut: nil
    ) { [weak self] status, _, sample in
      let packet = sample.flatMap(VideoPacket.init(encoded:))
      // The encoder drops a frame, without an error, when it can't fit the bitrate.
      let dropped = status == noErr && sample == nil
      self?.queue.async { [weak self] in
        guard let self else { return }
        encoding -= 1
        guard !dropped else {
          second.skipped[.dropped, default: 0] += 1
          needsKeyframe = needsKeyframe || keyframe
          return
        }
        guard status == noErr, var packet else {
          log.error("Encoding failed: \(status)")
          needsKeyframe = true
          return
        }
        // Numbered as it leaves, in the order it is sent: two pictures may be in the encoder at once.
        packet.sequence = sequence
        sequence &+= 1
        second.frames += 1
        if packet.keyframe { second.keyframes += 1 }
        let encoded = packet.encode()
        sent.bytes += encoded.count
        send(.video, encoded)
      }
    }
  }

  /// The encoder for frames like `frame`, made anew when their size or format changes; the new one starts with a
  /// keyframe that carries the new parameter sets.
  private func encoder(for frame: CVPixelBuffer) -> VTCompressionSession? {
    let format = (CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), CVPixelBufferGetPixelFormatType(frame))
    if let encoder, let encoderFormat, encoderFormat == format { return encoder }
    encoder.map(VTCompressionSessionInvalidate)
    encoder = nil
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: nil, width: Int32(format.0), height: Int32(format.1), codecType: kCMVideoCodecType_HEVC,
      encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
      compressionSessionOut: &session
    )
    guard status == noErr, let session else {
      log.error("VTCompressionSessionCreate failed: \(status)")
      return nil
    }
    let fullChroma = format.2 == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      // Main 4:4:4 10 has no constant; anything else encodes 4:4:4 frames as 4:2:0.
      kVTCompressionPropertyKey_ProfileLevel: fullChroma ? "HEVC_Main44410_AutoLevel" as CFString
        : highDynamicRange ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel,
      kVTCompressionPropertyKey_MaxKeyFrameInterval: 36_000,
      kVTCompressionPropertyKey_ExpectedFrameRate: quality.fps,
      kVTCompressionPropertyKey_AverageBitRate: quality.bitrate,
      kVTCompressionPropertyKey_DataRateLimits: Self.burstLimit(quality.bitrate),
      kVTCompressionPropertyKey_ColorPrimaries: highDynamicRange
        ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2,
      kVTCompressionPropertyKey_TransferFunction: highDynamicRange
        ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_ITU_R_709_2,
      kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ].forEach { VTSessionSetProperty(session, key: $0.key, value: $0.value as CFTypeRef) }
    // Text at QP 22 already looks right; below it the encoder only spends more. On a still screen and on scrolling text
    // this saved 12 to 17% of the bits, and nothing on a picture changing all over, which needs all it gets anyway.
    if fitsContent { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: 22 as CFNumber) }
    VTCompressionSessionPrepareToEncodeFrames(session)
    log.info(
      "Encoder \(format.0)x\(format.1) \(fullChroma ? "4:4:4" : "4:2:0") \(self.highDynamicRange ? "HDR" : "SDR") at \(self.quality.bitrate) bps\(self.fitsContent ? ", fitting content" : "")"
    )
    encoder = session
    encoderFormat = format
    needsKeyframe = true
    return session
  }

  // MARK: Quality

  private func change(
    bitrate: Int,
    because reason: String,
    bypassHold: Bool = false,
    forceReconfigure: Bool = false
  ) {
    let now = ContinuousClock.now
    let clamped = min(max(bitrate, Self.minimumBitrate), max(maxBitrate, Self.minimumBitrate))
    var candidate = ladder(for: clamped)
    // A smaller picture or 4:2:0 restarts the capture and looks worse for longer than a short dip in the network, so
    // they wait until the bitrate has stayed low for five seconds. Going back up is at once, and explicit `setScale`
    // bypasses the hold.
    if bypassHold || (candidate.tierScale >= ladderScale && (candidate.quality.fullChroma || !quality.fullChroma)) {
      shapeAllowed = now
    }
    if !bypassHold, measured && now - shapeAllowed < .seconds(5) {
      let heldTier = max(candidate.tierScale, ladderScale)
      let heldChroma = candidate.quality.fullChroma || quality.fullChroma
      if heldTier != candidate.tierScale || heldChroma != candidate.quality.fullChroma {
        candidate = ladder(for: clamped, forcingTierScale: heldTier, forcingFullChroma: heldChroma)
      }
    }
    let next = candidate.quality
    guard next != quality || candidate.tierScale != ladderScale || forceReconfigure else { return }
    let reshaped = forceReconfigure || (next.fullChroma, candidate.tierScale) != (quality.fullChroma, ladderScale)
    if reshaped { lastReshape = .now }
    log.notice("\(self.quality.summary, privacy: .public) → \(next.summary, privacy: .public)\(reshaped ? ", restarting the capture" : "", privacy: .public): \(reason, privacy: .public)")
    ladderScale = candidate.tierScale
    quality = next
    if let encoder {
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: next.bitrate as CFNumber)
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_DataRateLimits, value: Self.burstLimit(next.bitrate))
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: next.fps as CFNumber)
    }
    if reshaped { reconfigure() }
    onQuality(next)
  }

  /// Lets a fast scroll burst up to 2.5x `bitrate` over a 1 s window so `EnableLowLatencyRateControl` doesn't drop
  /// whole frames (`sample == nil`) on sudden full-screen motion; genuine link congestion is still caught by `backlog`.
  private static func burstLimit(_ bitrate: Int) -> CFArray {
    [NSNumber(value: bitrate * 5 / 2 / 8), NSNumber(value: 1.0)] as CFArray
  }

  public var currentTarget: CaptureTarget {
    CaptureTarget(displayID: displayID, menuBarHeight: menuBarHeight, geometry: geometry, desktopMode: desktopMode)
  }

  /// Computes `SCStreamConfiguration.sourceRect` in display points for the given mode.
  public static func sourceRect(for displaySize: CGSize, menuBarHeight: Int, desktopMode: DesktopMode) -> CGRect {
    switch desktopMode {
    case .fullDesktop:
      return CGRect(x: 0, y: 0, width: max(2, displaySize.width), height: max(2, displaySize.height))
    case .singleApp:
      let menuBar = CGFloat(menuBarHeight)
      return CGRect(
        x: 0,
        y: menuBar,
        width: max(2, displaySize.width),
        height: max(2, displaySize.height - menuBar - CGFloat(VirtualDisplay.dockStrip))
      )
    }
  }

  private func shareableDisplay(
    for targetDisplayID: CGDirectDisplayID,
    desktopMode: DesktopMode
  ) async throws -> (content: SCShareableContent, display: SCDisplay)? {
    var shared: (content: SCShareableContent, display: SCDisplay)?
    let onScreenOnly = desktopMode == .singleApp
    for _ in 0..<20 where shared == nil {
      let stopped = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        queue.async { [self] in continuation.resume(returning: isStopped) }
      }
      if stopped { return nil }
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: onScreenOnly)
      shared = content.displays.first { $0.displayID == targetDisplayID }.map { (content, $0) }
      if shared == nil { try await Task.sleep(for: .milliseconds(100)) }
    }
    guard let shared else { throw StreamerError.displayNotShareable }
    return shared
  }

  private static func makeContentFilter(
    display: SCDisplay,
    in content: SCShareableContent,
    desktopMode: DesktopMode
  ) -> SCContentFilter {
    switch desktopMode {
    case .singleApp:
      // The wallpaper's apps are left out, so windows sit on black, which the video carries for almost nothing. Leaving out apps rather
      // than windows covers the wallpaper windows a display change makes anew, and keeps the capture a full display's:
      // a capture of chosen windows would put a "being viewed" badge in place of every window's buttons.
      let wallpaper = content.applications.filter {
        ["com.apple.WindowManager", "com.apple.wallpaper.agent"].contains($0.bundleIdentifier)
      }
      return SCContentFilter(display: display, excludingApplications: wallpaper, exceptingWindows: [])
    case .fullDesktop:
      // Full Desktop mode preserves wallpaper, menu bar, Dock, and all windows while excluding PinnaceHost's own windows
      // (the pass-through PrivacyScreen cover) so physical screens stay dark without blacking out the captured stream.
      let selfPID = ProcessInfo.processInfo.processIdentifier
      let selfApps = content.applications.filter { $0.processID == selfPID }
      if !selfApps.isEmpty {
        return SCContentFilter(display: display, excludingApplications: selfApps, exceptingWindows: [])
      }
      let selfWindows = content.windows.filter { $0.owningApplication?.processID == selfPID }
      return SCContentFilter(display: display, excludingWindows: selfWindows)
    }
  }

  private func restartStream() {
    let oldStream = stream
    stream = nil
    oldStream?.stopCapture { _ in }
    needsReconfigure = false
    let targetDisplayID = displayID
    let targetMode = desktopMode
    let gen = captureGeneration
    let config = configuration()
    let requestedSize = geometry
    let base = captureBaseSize()

    Task { [weak self] in
      guard let self else { return }
      do {
        guard let shared = try await shareableDisplay(for: targetDisplayID, desktopMode: targetMode) else { return }
        let shouldContinue = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
          queue.async { [self] in
            continuation.resume(returning: !isStopped && captureGeneration == gen)
          }
        }
        guard shouldContinue else { return }
        let filter = Self.makeContentFilter(display: shared.display, in: shared.content, desktopMode: targetMode)
        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let wrapped = LiveSCStreamSession(newStream)
        try await wrapped.startCapture()
        queue.async { [self] in
          guard !isStopped, captureGeneration == gen else {
            wrapped.stopCapture { _ in }
            return
          }
          self.stream = wrapped
          needsKeyframe = true
          if needsReconfigure { reconfigure() }
          wake()
        }
        log.info("Switched capture to display \(targetDisplayID) at \(base.width)x\(base.height) (requested \(requestedSize.width)x\(requestedSize.height), mode \(String(describing: targetMode)))")
      } catch {
        log.error("Failed to switch capture target to display \(targetDisplayID): \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// Native usable pixel size of the capture display, capped at `geometry`: 1:1 with `geometry` on 2x HiDPI displays,
  /// and 1:1 with the display's native 1x pixels on non-HiDPI VMs so `ScreenCaptureKit` never blurs via 2x bilinear
  /// upscaling before encoding.
  private func captureBaseSize() -> (width: Int, height: Int, sourceRect: CGRect) {
    if let override = baseSizeOverride {
      let width = max(2, override.width)
      let height = max(2, override.height)
      return (width: width, height: height, sourceRect: CGRect(x: 0, y: 0, width: width, height: height))
    }
    let points = CGDisplayBounds(displayID).size
    let sourceRect = Self.sourceRect(for: points, menuBarHeight: menuBarHeight, desktopMode: desktopMode)
    let mode = CGDisplayCopyDisplayMode(displayID)
    let nativeWidth: Int
    let nativeHeight: Int
    if desktopMode == .fullDesktop, let mode, mode.pixelWidth > 0, mode.pixelHeight > 0 {
      nativeWidth = mode.pixelWidth
      nativeHeight = mode.pixelHeight
    } else {
      let ppp = mode.map { max(1, $0.pixelWidth / max($0.width, 1)) } ?? 2
      nativeWidth = Int(sourceRect.width.rounded()) * ppp
      nativeHeight = Int(sourceRect.height.rounded()) * ppp
    }
    return (
      width: max(2, min(geometry.width, nativeWidth)),
      height: max(2, min(geometry.height, nativeHeight)),
      sourceRect: sourceRect
    )
  }

  /// What to send at `bitrate`: below about 3 Mbps 30 frames a second, below 1.5 Mbps a smaller picture, and full
  /// chroma scaled by encoded pixel area (~16 Mbps on 2x HiDPI, ~4–6 Mbps on 1x displays so colored text stays sharp).
  private func ladder(
    for bitrate: Int,
    forcingTierScale: Double? = nil,
    forcingFullChroma: Bool? = nil
  ) -> (quality: StreamQuality, tierScale: Double) {
    let base = captureBaseSize()
    let areaRatio = min(
      1.0,
      Double(base.width * base.height) / Double(max(geometry.width * geometry.height, 1))
    )
    let fast = bitrate >= (quality.fps == 60 ? 2_500_000 : 3_000_000)
    let autoTierScale = forcingTierScale ?? {
      switch bitrate {
      case (ladderScale == 1 ? 1_500_000 : 2_000_000)...: 1.0
      case (ladderScale >= 0.75 ? 700_000 : 1_000_000)...: 0.75
      default: 0.5
      }
    }()
    let tierScale = min(autoTierScale, clientMaxScale)
    let chromaDown = max(2_500_000, Int((10_000_000 * areaRatio).rounded()))
    let chromaUp = max(4_000_000, Int((16_000_000 * areaRatio).rounded()))
    let fullChroma = fullChromaAllowed && (forcingFullChroma ?? (bitrate >= (quality.fullChroma ? chromaDown : chromaUp)))
    let encodedWidth = max(2, Int(Double(base.width) * tierScale) & ~1)
    let effectiveScale = Double(encodedWidth) / Double(max(geometry.width, 1))
    return (
      StreamQuality(
        bitrate: bitrate, fps: min(fast ? 60 : 30, maxFrameRate), fullChroma: fullChroma, scale: effectiveScale,
        hdr: highDynamicRange
      ),
      tierScale
    )
  }

  private func reconfigure() {
    needsReconfigure = true
    guard !isReconfiguring, let stream else { return }
    needsReconfigure = false
    isReconfiguring = true
    let next = configuration()
    Task { [weak self] in
      try? await stream.updateConfiguration(next)
      self?.queue.async { [weak self] in
        guard let self else { return }
        isReconfiguring = false
        needsKeyframe = true
        if needsReconfigure { reconfigure() }
      }
    }
  }

  /// Lowers `SCStream`'s capture rate directly when the client requests <= 10 fps (e.g. 1–2 fps in PiP) to save CPU/battery.
  private var captureFPS: Int { maxFrameRate <= 10 ? maxFrameRate : 60 }

  private func configuration() -> SCStreamConfiguration {
    let configuration = SCStreamConfiguration()
    let base = captureBaseSize()
    // Even sizes, which 4:2:0 needs.
    configuration.width = max(2, Int(Double(base.width) * ladderScale) & ~1)
    configuration.height = max(2, Int(Double(base.height) * ladderScale) & ~1)
    // Everything but the menu bar and the Dock strip, which the phone doesn't show, in the display's points.
    configuration.sourceRect = base.sourceRect
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, captureFPS)))
    configuration.pixelFormat = switch (quality.fullChroma, highDynamicRange) {
    case (true, _): kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    case (false, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    case (false, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    configuration.colorSpaceName = highDynamicRange ? CGColorSpace.displayP3_HLG : CGColorSpace.sRGB
    if highDynamicRange { configuration.captureDynamicRange = .hdrCanonicalDisplay }
    // ScreenCaptureKit draws the pointer by default; the video never has it, the phone drawing its own where needed.
    configuration.showsCursor = false
    configuration.queueDepth = 5
    return configuration
  }
}

private extension StreamQuality {
  /// As the log shows it: `30000 kbps 60 fps 4:4:4 ×1.00`.
  var summary: String {
    String(format: "%d kbps %d fps %@ ×%.2f", bitrate / 1000, fps, fullChroma ? "4:4:4" : "4:2:0", scale)
  }
}

public enum StreamerError: Error, CustomStringConvertible {
  case displayNotShareable
  case audioTapUnavailable

  public var description: String {
    switch self {
    case .displayNotShareable: "无法录制虚拟显示器，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host"
    case .audioTapUnavailable: "无法录制 Mac 的声音，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host"
    }
  }
}
