import AVFoundation
import CoreGraphics
import Dispatch
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import ScreenCaptureKit
import Synchronization
import Testing

@Suite("DisconnectMediaPause", .serialized)
nonisolated struct DisconnectMediaPauseTests {
  // MARK: - Spies & Helpers

  private nonisolated final class SpyMediaPauser: MediaPlaybackPausing, @unchecked Sendable {
    private let onPause: (@Sendable () -> Void)?
    private let callCountBox = Mutex(0)

    var pauseCallCount: Int { callCountBox.withLock { $0 } }

    init(onPause: (@Sendable () -> Void)? = nil) {
      self.onPause = onPause
    }

    @discardableResult
    func pauseOnly() -> Bool {
      callCountBox.withLock { $0 += 1 }
      onPause?()
      return true
    }
  }

  private nonisolated final class SpyAudioTap: SystemAudioTapping, @unchecked Sendable {
    struct State: Sendable {
      var startCalls = 0
      var stopCalls = 0
      var isActive = false
      var muteHostAudio: Bool
      var deliveryMode: AudioDeliveryMode
    }

    let state: Mutex<State>
    private let onBuffer: @Sendable (AVAudioPCMBuffer, UInt64) -> Void

    var isActive: Bool { state.withLock { $0.isActive } }
    var stopCalls: Int { state.withLock { $0.stopCalls } }

    init(
      muteHostAudio: Bool,
      deliveryMode: AudioDeliveryMode,
      onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void
    ) {
      self.state = Mutex(State(muteHostAudio: muteHostAudio, deliveryMode: deliveryMode))
      self.onBuffer = onBuffer
    }

    func start() throws {
      state.withLock {
        $0.startCalls += 1
        $0.isActive = true
      }
    }

    func stop() {
      state.withLock {
        $0.stopCalls += 1
        $0.isActive = false
      }
    }

    func setMuteHostAudio(_ mute: Bool) {
      state.withLock { $0.muteHostAudio = mute }
    }

    func setDeliveryMode(_ mode: AudioDeliveryMode) {
      state.withLock { $0.deliveryMode = mode }
    }

    func currentDiagnostics(deliveryMode overrideMode: AudioDeliveryMode?) -> AudioCaptureDiagnostics {
      state.withLock { s in
        let mode = overrideMode ?? s.deliveryMode
        return AudioCaptureDiagnostics(
          sourceSampleRate: 48_000,
          capturePath: SystemAudioTapTopology.capturePathLabel(
            isTapOnly: true,
            sourceSampleRate: 48_000,
            deliveryMode: mode
          ),
          bufferFrames: Int(SystemAudioTapTopology.targetBufferFrames(for: mode)),
          muteHostAudio: s.muteHostAudio
        )
      }
    }

    func emit(_ buffer: AVAudioPCMBuffer, capturedAtUs: UInt64 = AudioPipeline.uptimeMicros()) {
      onBuffer(buffer, capturedAtUs)
    }
  }

  private nonisolated final class SpyCaptureStream: CaptureStreamSession, @unchecked Sendable {
    var scStream: SCStream? { nil }
    private let stopCallsBox = Mutex(0)
    var stopCalls: Int { stopCallsBox.withLock { $0 } }

    func startCapture() async throws {}
    func stopCapture(_ completionHandler: (@Sendable ((any Error)?) -> Void)?) {
      stopCallsBox.withLock { $0 += 1 }
      completionHandler?(nil)
    }
    func updateConfiguration(_ config: SCStreamConfiguration) async throws {}
  }

  private nonisolated final class FakeClock: Sendable {
    private let nowBox: Mutex<UInt64>

    init(_ initialNs: UInt64 = 10_000_000_000) {
      self.nowBox = Mutex(initialNs)
    }

    func now() -> UInt64 { nowBox.withLock { $0 } }
    func advance(byNs delta: UInt64) { nowBox.withLock { $0 &+= delta } }
  }

  private nonisolated static func makePCMBuffer(frames: Int = 960, amplitude: Float) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: 48_000,
      channels: 2,
      interleaved: true
    )!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    let ptr = buffer.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
    for frame in 0..<frames {
      let sample = amplitude == 0 ? 0 : amplitude * Float(sin(2.0 * .pi * 440.0 * Double(frame) / 48_000.0))
      ptr[frame * 2] = sample
      ptr[frame * 2 + 1] = sample
    }
    return buffer
  }

  private nonisolated static func makeStreamer(
    queue: DispatchQueue,
    audio: Bool = true,
    muteHostAudio: Bool = true,
    clock: FakeClock? = nil,
    onTapCreated: @escaping @Sendable (SpyAudioTap) -> Void,
    onAudioPacket: @escaping @Sendable (Data) -> Void = { _ in }
  ) -> ScreenStreamer {
    let hooks = ScreenStreamer.StartupHooks(
      prepareDisplay: { _, _ in },
      makeAudioTap: { _, mute, mode, onBuffer in
        let tap = SpyAudioTap(muteHostAudio: mute, deliveryMode: mode, onBuffer: onBuffer)
        onTapCreated(tap)
        return tap
      },
      makeStream: { SpyCaptureStream() }
    )
    let clockClosure: (@Sendable () -> UInt64)? = clock.map { c in
      { @Sendable in c.now() }
    }
    return ScreenStreamer(
      displayID: 1,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: audio,
      queue: queue,
      send: { channel, data in
        if channel == .audio {
          onAudioPacket(data)
        }
      },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      muteHostAudio: muteHostAudio,
      audioActivityClockNs: clockClosure,
      startupHooks: hooks
    )
  }

  @MainActor
  private static func waitUntilAsync(timeoutMs: Int = 1_500, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
  }

  // MARK: - 1. Active Muted Disconnect -> Pause-Only -> Early Release on Silence

  @Test("Active muted disconnect pauses while tap stays muted, stops network audio, and releases early on 100ms silence")
  @MainActor
  func activeMutedDisconnectPausesUnderMuteAndReleasesOnSilence() async throws {
    let queue = DispatchQueue(label: "test.disconnectPause.active")
    let createdTap = Mutex<SpyAudioTap?>(nil)
    let sentAudio = Mutex<[Data]>([])
    let clock = FakeClock()

    let streamer = Self.makeStreamer(
      queue: queue,
      clock: clock,
      onTapCreated: { tap in createdTap.withLock { $0 = tap } },
      onAudioPacket: { data in sentAudio.withLock { $0.append(data) } }
    )
    try await streamer.start()
    let tap = try #require(createdTap.withLock { $0 })

    // Emit active audio (20 ms chunk).
    tap.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.25))
    #expect(tap.isActive)

    let handoff = try #require(streamer.stopDetachingMutedAudioIfRecentlyActive())
    #expect(tap.isActive)
    #expect(tap.stopCalls == 0)
    #expect(handoff.isActive)

    let packetCountAfterStop = sentAudio.withLock { $0.count }
    // Verify pauseOnly is invoked while tap is STILL active (muted).
    let tapWasActiveDuringPause = Mutex(false)
    let pauser = SpyMediaPauser(onPause: {
      tapWasActiveDuringPause.withLock { $0 = tap.isActive }
    })
    var endedMetrics: [DisconnectMediaPauseController.HoldMetrics] = []
    let controller = DisconnectMediaPauseController(
      pauser: pauser,
      silenceConfirmDurationNs: 100_000_000,
      maxHoldDuration: .milliseconds(550),
      onHoldEnded: { endedMetrics.append($0) }
    )

    let startedAt = ContinuousClock.now
    controller.beginPauseAndMuteHold(handoff: handoff)
    #expect(pauser.pauseCallCount == 1)
    #expect(tapWasActiveDuringPause.withLock { $0 })
    #expect(tap.isActive)
    #expect(controller.isHolding)

    // Feed 5 x 20 ms silent buffers (100 ms total) — must confirm silence early well before 550 ms timeout.
    let silent20ms = Self.makePCMBuffer(frames: 960, amplitude: 0.0)
    for _ in 0..<5 {
      tap.emit(silent20ms)
    }

    let finished = await Self.waitUntilAsync(timeoutMs: 400) { !controller.isHolding }
    let elapsed = ContinuousClock.now - startedAt
    #expect(finished)
    #expect(elapsed < .milliseconds(450))
    #expect(tap.stopCalls == 1)
    #expect(!tap.isActive)
    #expect(!handoff.isActive)
    #expect(endedMetrics == [DisconnectMediaPauseController.HoldMetrics(pauseDispatched: true, endReason: .silenceConfirmed)])
    // No network audio packets emitted after stopDetachingMutedAudioIfRecentlyActive().
    #expect(sentAudio.withLock { $0.count } == packetCountAfterStop)
  }

  // MARK: - 2. Hard Timeout When Media Never Silences

  @Test("Active muted disconnect releases tap on hard timeout when media never becomes silent")
  @MainActor
  func activeMutedDisconnectReleasesOnHardTimeout() async throws {
    let queue = DispatchQueue(label: "test.disconnectPause.timeout")
    let createdTap = Mutex<SpyAudioTap?>(nil)
    let streamer = Self.makeStreamer(
      queue: queue,
      onTapCreated: { tap in createdTap.withLock { $0 = tap } }
    )
    try await streamer.start()
    let tap = try #require(createdTap.withLock { $0 })

    tap.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.2))
    let handoff = try #require(streamer.stopDetachingMutedAudioIfRecentlyActive())

    let pauser = SpyMediaPauser()
    var endedMetrics: [DisconnectMediaPauseController.HoldMetrics] = []
    let controller = DisconnectMediaPauseController(
      pauser: pauser,
      silenceConfirmDurationNs: 100_000_000,
      maxHoldDuration: .milliseconds(120),
      onHoldEnded: { endedMetrics.append($0) }
    )

    controller.beginPauseAndMuteHold(handoff: handoff)
    // Keep emitting non-silent audio so silence is never reached.
    tap.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.15))

    let finished = await Self.waitUntilAsync(timeoutMs: 600) { !controller.isHolding }
    #expect(finished)
    #expect(pauser.pauseCallCount == 1)
    #expect(tap.stopCalls == 1)
    #expect(!tap.isActive)
    #expect(endedMetrics == [DisconnectMediaPauseController.HoldMetrics(pauseDispatched: true, endReason: .timedOut)])
  }

  // MARK: - 3. Idle / Silent Disconnect Never Pauses

  @Test("Idle or stale-audio disconnect never detaches tap or dispatches pause")
  func idleOrStaleAudioDisconnectStopsImmediatelyWithoutPause() async throws {
    // Case A: pure silence / never played.
    let q1 = DispatchQueue(label: "test.disconnectPause.silent")
    let tap1Box = Mutex<SpyAudioTap?>(nil)
    let s1 = Self.makeStreamer(
      queue: q1,
      onTapCreated: { tap in tap1Box.withLock { $0 = tap } }
    )
    try await s1.start()
    let tap1 = try #require(tap1Box.withLock { $0 })
    tap1.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.0))

    #expect(s1.stopDetachingMutedAudioIfRecentlyActive() == nil)
    #expect(tap1.stopCalls == 1)
    #expect(!tap1.isActive)

    // Case B: active audio older than 1.5s recent window.
    let clock = FakeClock()
    let q2 = DispatchQueue(label: "test.disconnectPause.stale")
    let tap2Box = Mutex<SpyAudioTap?>(nil)
    let s2 = Self.makeStreamer(
      queue: q2,
      clock: clock,
      onTapCreated: { tap in tap2Box.withLock { $0 = tap } }
    )
    try await s2.start()
    let tap2 = try #require(tap2Box.withLock { $0 })
    tap2.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.25))
    clock.advance(byNs: 1_600_000_000)

    #expect(s2.stopDetachingMutedAudioIfRecentlyActive() == nil)
    #expect(tap2.stopCalls == 1)
    #expect(!tap2.isActive)
  }

  // MARK: - 4. Unmuted Mac Audio Disconnect Never Pauses

  @Test("Unmuted host audio session stops tap immediately without pausing")
  func unmutedHostAudioDisconnectStopsImmediatelyWithoutPause() async throws {
    let queue = DispatchQueue(label: "test.disconnectPause.unmuted")
    let createdTap = Mutex<SpyAudioTap?>(nil)
    let streamer = Self.makeStreamer(
      queue: queue,
      muteHostAudio: true,
      onTapCreated: { tap in createdTap.withLock { $0 = tap } }
    )
    try await streamer.start()
    let tap = try #require(createdTap.withLock { $0 })

    queue.sync {
      _ = streamer.setAudioConfig(profile: .legacyAACELD, bitrate: nil, muteHostAudio: false)
    }
    tap.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.3))

    #expect(streamer.stopDetachingMutedAudioIfRecentlyActive() == nil)
    #expect(tap.stopCalls == 1)
    #expect(!tap.isActive)
  }

  // MARK: - 5. SendsAudio == false Still Detects & Pauses

  @Test("Session with sendsAudio=false still observes active tap PCM and detaches for pause")
  func sendsAudioDisabledStillDetectsActivePlayback() async throws {
    let queue = DispatchQueue(label: "test.disconnectPause.audioOff")
    let createdTap = Mutex<SpyAudioTap?>(nil)
    let streamer = Self.makeStreamer(
      queue: queue,
      audio: false,
      muteHostAudio: true,
      onTapCreated: { tap in createdTap.withLock { $0 = tap } }
    )
    try await streamer.start()
    let tap = try #require(createdTap.withLock { $0 })

    tap.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.2))
    let handoff = streamer.stopDetachingMutedAudioIfRecentlyActive()
    #expect(handoff != nil)
    #expect(tap.isActive)
    handoff?.stop()
    #expect(tap.stopCalls == 1)
    #expect(!tap.isActive)
  }

  // MARK: - 6. Multi-Session Disconnect Only Pauses Last Session

  @Test("Multi-session disconnect stops leaving handoff immediately and only pauses when last viewer with no starter leaves")
  @MainActor
  func multiSessionDisconnectOnlyPausesLastSession() async throws {
    let lifecycle = HostStageLifecycle<CGDirectDisplayID>()
    let pauser = SpyMediaPauser()
    let pauseController = DisconnectMediaPauseController(pauser: pauser, maxHoldDuration: .milliseconds(500))

    let s1 = UUID()
    let s2 = UUID()
    _ = try await lifecycle.beginSession(
      id: s1, key: "k1", name: "P1", onBeforeAcquireStage: {}, makeStage: { 101 },
      onCancelledOrphanStage: { _ in }, onFirstViewer: {}, onViewerJoined: { _ in }
    )
    _ = try await lifecycle.beginSession(
      id: s2, key: "k2", name: "P2", onBeforeAcquireStage: {}, makeStage: { 101 },
      onCancelledOrphanStage: { _ in }, onFirstViewer: {}, onViewerJoined: { _ in }
    )

    let tap1 = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { _, _ in })
    try tap1.start()
    let handoff1 = MutedAudioHandoff(tap: tap1, activity: AudioActivityTracker())

    let tap2 = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { _, _ in })
    try tap2.start()
    let handoff2 = MutedAudioHandoff(tap: tap2, activity: AudioActivityTracker())

    // Ending s1 while s2 is still viewing must NOT pause; handoff1 stops immediately.
    await lifecycle.endSession(
      id: s1,
      onViewerRemoved: { _ in
        if lifecycle.viewers.isEmpty && lifecycle.startingSessions.isEmpty {
          pauseController.beginPauseAndMuteHold(handoff: handoff1)
        } else {
          handoff1.stop()
        }
      },
      teardownLastSession: { _ in lifecycle.clearStage() }
    )
    #expect(pauser.pauseCallCount == 0)
    #expect(!handoff1.isActive)
    #expect(tap1.stopCalls == 1)

    // Ending s2 as last session triggers pause-only and keeps tap2 muted until cancelled or silenced.
    await lifecycle.endSession(
      id: s2,
      onViewerRemoved: { _ in
        if lifecycle.viewers.isEmpty && lifecycle.startingSessions.isEmpty {
          pauseController.beginPauseAndMuteHold(handoff: handoff2)
        } else {
          handoff2.stop()
        }
      },
      teardownLastSession: { _ in lifecycle.clearStage() }
    )
    #expect(pauser.pauseCallCount == 1)
    #expect(handoff2.isActive)
    #expect(tap2.isActive)

    pauseController.cancelForNewSession()
    #expect(!handoff2.isActive)
    #expect(tap2.stopCalls == 1)
  }

  // MARK: - 7. Concurrent Reconnect During Mute-Hold & Teardown

  @Test("Concurrent reconnect during teardown and mute-hold cancels old tap cleanly with zero zombie tap or stale interference")
  @MainActor
  func concurrentReconnectDuringMuteHoldCancelsOldTapSafely() async throws {
    let lifecycle = HostStageLifecycle<CGDirectDisplayID>()
    let pauser = SpyMediaPauser()
    var holdEvents: [DisconnectMediaPauseController.HoldMetrics] = []
    let pauseController = DisconnectMediaPauseController(
      pauser: pauser,
      silenceConfirmDurationNs: 100_000_000,
      maxHoldDuration: .milliseconds(500),
      onHoldEnded: { holdEvents.append($0) }
    )
    var privacyCovered = false
    var nextStageID: CGDirectDisplayID = 500
    var teardownEntered: CheckedContinuation<Void, Never>?
    var teardownResume: CheckedContinuation<Void, Never>?

    let s1 = UUID()
    _ = try await lifecycle.beginSession(
      id: s1, key: "k1", name: "P1",
      onBeforeAcquireStage: { pauseController.cancelForNewSession() },
      makeStage: { defer { nextStageID += 1 }; return nextStageID },
      onCancelledOrphanStage: { _ in privacyCovered = false },
      onFirstViewer: {},
      onViewerJoined: { _ in privacyCovered = true }
    )
    #expect(privacyCovered)

    let activity1 = AudioActivityTracker()
    let tap1 = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { buf, _ in activity1.observe(buf) })
    try tap1.start()
    let handoff1 = MutedAudioHandoff(tap: tap1, activity: activity1)

    // Session 1 disconnects and suspends mid-teardown while hold #1 is active.
    var end1Task: Task<Void, Never>?
    await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
      teardownEntered = entered
      end1Task = Task { @MainActor in
        await lifecycle.endSession(
          id: s1,
          onViewerRemoved: { _ in
            if lifecycle.viewers.isEmpty && lifecycle.startingSessions.isEmpty {
              pauseController.beginPauseAndMuteHold(handoff: handoff1)
            } else {
              handoff1.stop()
            }
          },
          teardownLastSession: { _ in
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
              teardownResume = resume
              teardownEntered?.resume()
              teardownEntered = nil
            }
            lifecycle.clearStage()
            privacyCovered = false
          }
        )
      }
    }

    #expect(lifecycle.isTearingDown)
    #expect(pauser.pauseCallCount == 1)
    #expect(pauseController.isHolding)
    #expect(tap1.isActive)

    // Session 2 reconnects concurrently while teardown and mute-hold #1 are active.
    let s2 = UUID()
    let begin2Task = Task { @MainActor in
      try await lifecycle.beginSession(
        id: s2, key: "k2", name: "P2",
        onBeforeAcquireStage: { pauseController.cancelForNewSession() },
        makeStage: { defer { nextStageID += 1 }; return nextStageID },
        onCancelledOrphanStage: { _ in privacyCovered = false },
        onFirstViewer: {},
        onViewerJoined: { _ in privacyCovered = true }
      )
    }
    await Task.yield()
    await Task.yield()
    #expect(lifecycle.startingSessions.contains(s2))

    // Resume teardown -> Session 2 runs onBeforeAcquireStage -> hold #1 cancelled synchronously, tap1 stopped, no resume.
    teardownResume?.resume()
    teardownResume = nil
    await end1Task?.value
    let stage2 = try await begin2Task.value

    #expect(stage2 == 501)
    #expect(privacyCovered)
    #expect(!tap1.isActive)
    #expect(tap1.stopCalls == 1)
    #expect(!pauseController.isHolding)
    #expect(pauser.pauseCallCount == 1)
    #expect(holdEvents == [DisconnectMediaPauseController.HoldMetrics(pauseDispatched: false, endReason: .cancelledForNewSession)])

    // Session 2 starts its own tap2 and later disconnects -> creates hold #2; stale task #1 must not touch tap2 or hold #2.
    let activity2 = AudioActivityTracker()
    let tap2 = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { buf, _ in activity2.observe(buf) })
    try tap2.start()
    let handoff2 = MutedAudioHandoff(tap: tap2, activity: activity2)

    await lifecycle.endSession(
      id: s2,
      onViewerRemoved: { _ in
        if lifecycle.viewers.isEmpty && lifecycle.startingSessions.isEmpty {
          pauseController.beginPauseAndMuteHold(handoff: handoff2)
        } else {
          handoff2.stop()
        }
      },
      teardownLastSession: { _ in
        lifecycle.clearStage()
        privacyCovered = false
      }
    )

    #expect(pauser.pauseCallCount == 2)
    #expect(pauseController.isHolding)
    #expect(tap2.isActive)
    #expect(!privacyCovered)

    for _ in 0..<5 { tap2.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.0)) }
    let hold2Done = await Self.waitUntilAsync { !pauseController.isHolding }
    #expect(hold2Done)
    #expect(tap2.stopCalls == 1)
    #expect(!tap2.isActive)
    #expect(tap1.stopCalls == 1)
    #expect(lifecycle.stage == nil)
    #expect(lifecycle.viewers.isEmpty)
  }

  // MARK: - 8. Cancelled Reconnect While Waiting for Teardown

  @Test("Reconnect cancelled while awaiting teardown throws CancellationError and lets original hold complete cleanly")
  @MainActor
  func reconnectCancelledDuringTeardownLeavesOriginalHoldIntact() async throws {
    let lifecycle = HostStageLifecycle<CGDirectDisplayID>()
    let pauser = SpyMediaPauser()
    let pauseController = DisconnectMediaPauseController(
      pauser: pauser,
      silenceConfirmDurationNs: 100_000_000,
      maxHoldDuration: .milliseconds(550)
    )
    var beforeAcquireCalls = 0
    var privacyCovered = false
    var teardownEntered: CheckedContinuation<Void, Never>?
    var teardownResume: CheckedContinuation<Void, Never>?

    let s1 = UUID()
    _ = try await lifecycle.beginSession(
      id: s1, key: "k1", name: "P1",
      onBeforeAcquireStage: {}, makeStage: { 700 },
      onCancelledOrphanStage: { _ in privacyCovered = false },
      onFirstViewer: {}, onViewerJoined: { _ in privacyCovered = true }
    )

    let activity1 = AudioActivityTracker()
    let tap1 = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { buf, _ in activity1.observe(buf) })
    try tap1.start()
    let handoff1 = MutedAudioHandoff(tap: tap1, activity: activity1)

    var end1Task: Task<Void, Never>?
    await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
      teardownEntered = entered
      end1Task = Task { @MainActor in
        await lifecycle.endSession(
          id: s1,
          onViewerRemoved: { _ in pauseController.beginPauseAndMuteHold(handoff: handoff1) },
          teardownLastSession: { _ in
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
              teardownResume = resume
              teardownEntered?.resume()
              teardownEntered = nil
            }
            lifecycle.clearStage()
            privacyCovered = false
          }
        )
      }
    }

    let s2 = UUID()
    let begin2Task = Task { @MainActor in
      try await lifecycle.beginSession(
        id: s2, key: "k2", name: "P2",
        onBeforeAcquireStage: { beforeAcquireCalls += 1; pauseController.cancelForNewSession() },
        makeStage: { 701 },
        onCancelledOrphanStage: { _ in privacyCovered = false },
        onFirstViewer: {}, onViewerJoined: { _ in privacyCovered = true }
      )
    }
    await Task.yield()
    await Task.yield()

    // Cancel s2 while still waiting on s1 teardown.
    await lifecycle.endSession(id: s2, onViewerRemoved: { _ in }, teardownLastSession: { _ in })

    teardownResume?.resume()
    teardownResume = nil
    await end1Task?.value

    var threwCancellation = false
    do {
      _ = try await begin2Task.value
    } catch is CancellationError {
      threwCancellation = true
    }

    #expect(threwCancellation)
    #expect(beforeAcquireCalls == 0)
    #expect(pauseController.isHolding)
    #expect(tap1.isActive)
    #expect(!privacyCovered)

    for _ in 0..<5 { tap1.emit(Self.makePCMBuffer(frames: 960, amplitude: 0.0)) }
    let done = await Self.waitUntilAsync { !pauseController.isHolding }
    #expect(done)
    #expect(tap1.stopCalls == 1)
    #expect(!tap1.isActive)
  }

  // MARK: - 9. Post-Pause Silence Counter Resets After pauseOnly()

  @Test("Pre-pause silence does not satisfy post-pause silence threshold")
  @MainActor
  func prePauseSilenceResetsWhenMonitoringBegins() async throws {
    let activity = AudioActivityTracker()
    let tap = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { buf, _ in activity.observe(buf) })
    try tap.start()

    // 80 ms of silence BEFORE beginPauseAndMuteHold.
    let silent20ms = Self.makePCMBuffer(frames: 960, amplitude: 0.0)
    for _ in 0..<4 { tap.emit(silent20ms) }

    var metrics: [DisconnectMediaPauseController.HoldMetrics] = []
    let controller = DisconnectMediaPauseController(
      pauser: SpyMediaPauser(),
      silenceConfirmDurationNs: 100_000_000,
      maxHoldDuration: .milliseconds(550),
      onHoldEnded: { metrics.append($0) }
    )
    controller.beginPauseAndMuteHold(handoff: MutedAudioHandoff(tap: tap, activity: activity))

    // Only 40 ms of post-pause silence — must NOT release yet!
    for _ in 0..<2 { tap.emit(silent20ms) }
    try await Task.sleep(for: .milliseconds(30))
    #expect(controller.isHolding)
    #expect(tap.isActive)

    // Remaining 60 ms -> reaches 100 ms total post-pause silence -> releases!
    for _ in 0..<3 { tap.emit(silent20ms) }
    let done = await Self.waitUntilAsync(timeoutMs: 300) { !controller.isHolding }
    #expect(done)
    #expect(tap.stopCalls == 1)
    #expect(metrics == [DisconnectMediaPauseController.HoldMetrics(pauseDispatched: true, endReason: .silenceConfirmed)])
  }

  // MARK: - 10. MutedAudioHandoff RAII & Idempotency

  @Test("MutedAudioHandoff stops tap once on repeated stop() and on deinit")
  func mutedAudioHandoffIsIdempotentAndRAIISafe() throws {
    let tapA = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { _, _ in })
    try tapA.start()
    let handoffA = MutedAudioHandoff(tap: tapA, activity: AudioActivityTracker())
    handoffA.stop()
    handoffA.stop()
    #expect(tapA.stopCalls == 1)
    #expect(!tapA.isActive)

    let tapB = SpyAudioTap(muteHostAudio: true, deliveryMode: .lowLatency, onBuffer: { _, _ in })
    try tapB.start()
    do {
      let _ = MutedAudioHandoff(tap: tapB, activity: AudioActivityTracker())
    }
    #expect(tapB.stopCalls == 1)
    #expect(!tapB.isActive)
  }
}
