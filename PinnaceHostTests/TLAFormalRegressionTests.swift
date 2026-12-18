import AVFoundation
import CoreGraphics
import Dispatch
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import ScreenCaptureKit
import Synchronization
import Testing

@Suite("TLAFormalRegression", .serialized)
nonisolated struct TLAFormalRegressionTests {
  // MARK: - Shared Helpers

  private static func resumeContinuation(_ box: borrowing Mutex<CheckedContinuation<Void, Never>?>) {
    box.withLock {
      let c = $0
      $0 = nil
      return c
    }?.resume()
  }

  @MainActor
  private final class DesktopModeTestHarness {
    let virtualID: CGDirectDisplayID = 9001
    let mainID: CGDirectDisplayID = 1
    let allowHardwareMirroring: Bool
    var stage: DesktopModeController.VirtualStageSnapshot?
    var fallbackMain: (id: CGDirectDisplayID, size: DisplaySize)? = (1, DisplaySize(width: 3024, height: 1964))
    var mirrorOutcome: DisplayMirrorController.MirrorOutcome = .mirrored(physicalCount: 1)
    var isMirrored = false

    var events: [String] = []
    var captureTargets: [ScreenStreamer.CaptureTarget] = []
    var resizedGeometries: [DisplaySize] = []
    var broadcasts: [(mode: DesktopMode, display: DisplaySize)] = []
    var privacyPolicies: [(kept: Set<CGDirectDisplayID>, passThrough: Set<CGDirectDisplayID>, holdDock: Bool)] = []

    var restoreWindowsSuspension: CheckedContinuation<Void, Never>?
    var restoreWindowsResumeContinuation: CheckedContinuation<Void, Never>?
    var configureSuspension: CheckedContinuation<Void, Never>?
    var configureResumeContinuation: CheckedContinuation<Void, Never>?
    var mirrorSuspension: CheckedContinuation<Void, Never>?
    var mirrorResumeContinuation: CheckedContinuation<Void, Never>?

    lazy var controller: DesktopModeController = {
      DesktopModeController(hooks: makeHooks(), allowHardwareMirroring: allowHardwareMirroring)
    }()

    init(
      initialSize: DisplaySize = DisplaySize(width: 1180, height: 2556),
      allowHardwareMirroring: Bool = DesktopModeController.defaultAllowHardwareMirroring
    ) {
      self.allowHardwareMirroring = allowHardwareMirroring
      self.stage = DesktopModeController.VirtualStageSnapshot(
        id: virtualID,
        geometry: initialSize,
        menuBarHeight: 24,
        area: CGRect(x: 1512, y: 24, width: 590, height: 1222),
        fullBounds: CGRect(x: 1512, y: 0, width: 590, height: 1278)
      )
    }

    private func makeHooks() -> DesktopModeController.Hooks {
      DesktopModeController.Hooks(
        currentVirtualStage: { self.stage },
        configureVirtualDisplay: { mode, geometry in
          guard var current = self.stage else { return nil }
          let requested = geometry ?? current.geometry
          self.events.append("configureVirtualDisplay:\(mode):\(requested.width)x\(requested.height)")
          if let started = self.configureSuspension {
            self.configureSuspension = nil
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
              self.configureResumeContinuation = next
              started.resume()
            }
          }
          guard self.stage != nil else { return nil }
          if mode == .fullDesktop {
            let spec = VirtualDisplay.fullDesktopModeSpec(for: requested, supportsHiDPI: true)
            current.geometry = spec.pixelSize
            current.menuBarHeight = 0
            current.area = CGRect(x: 0, y: 0, width: spec.pointWidth, height: spec.pointHeight)
            current.fullBounds = current.area
          } else {
            current.geometry = requested
            current.menuBarHeight = 24
            let ptW = Double(requested.width) / 2
            let ptH = Double(requested.height) / 2
            current.area = CGRect(x: 1512, y: 24, width: ptW, height: ptH)
            current.fullBounds = CGRect(x: 1512, y: 0, width: ptW, height: ptH + 56)
          }
          self.stage = current
          return current
        },
        mirrorPhysicalDisplays: { onto in
          self.events.append("mirror:\(onto)")
          if let started = self.mirrorSuspension {
            self.mirrorSuspension = nil
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
              self.mirrorResumeContinuation = next
              started.resume()
            }
          }
          if case .mirrored = self.mirrorOutcome {
            self.isMirrored = true
          }
          return self.mirrorOutcome
        },
        restoreMirror: { virtualID in
          self.events.append("restoreMirror:\(virtualID.map(String.init) ?? "nil")")
          let was = self.isMirrored
          self.isMirrored = false
          return was
        },
        fallbackMainDisplay: { self.fallbackMain },
        restoreSingleAppWindows: { rect in
          self.events.append("restoreWindows:\(Int(rect.minX))x\(Int(rect.width))")
          if let started = self.restoreWindowsSuspension {
            self.restoreWindowsSuspension = nil
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
              self.restoreWindowsResumeContinuation = next
              started.resume()
            }
          }
        },
        setStageWindowsFullDesktop: { enabled in
          self.events.append("stageFullDesktop:\(enabled)")
        },
        onStageWillResize: {
          self.events.append("stageWillResize")
        },
        onStageResized: {
          self.events.append("stageResized")
        },
        currentStageWindowID: { 42 },
        updateWindowSettler: { id, menuBar, _ in
          self.events.append("settler:\(id):\(menuBar)")
        },
        cancelWindowSettlerTarget: {
          self.events.append("cancelSettler")
        },
        applyPrivacyAndDockPolicy: {
          let policy = self.controller.privacyScreenPolicy(virtualDisplayID: self.stage?.id, spareDisplayID: nil)
          self.privacyPolicies.append(policy)
          self.events.append("privacy:kept=\(policy.kept.sorted()):pt=\(policy.passThrough.sorted()):dock=\(policy.holdDock)")
        },
        setCaptureTarget: { target in
          self.captureTargets.append(target)
          self.events.append("setCaptureTarget:\(target.displayID):\(target.desktopMode):\(target.geometry.width)x\(target.geometry.height)")
        },
        resizeStreamers: { size in
          self.resizedGeometries.append(size)
          self.events.append("resizeStreamers:\(size.width)x\(size.height)")
        },
        broadcastDesktopMode: { mode, size in
          self.broadcasts.append((mode, size))
          self.events.append("broadcastDesktopMode:\(mode):\(size.width)x\(size.height)")
        },
        broadcastControllerShowsWindow: { _ in },
        releasePointerButtons: {
          self.events.append("releaseButtons")
        },
        followFocus: {
          self.events.append("followFocus")
        }
      )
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
    private let startError: (any Error)?

    init(
      muteHostAudio: Bool,
      deliveryMode: AudioDeliveryMode,
      onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void,
      startError: (any Error)? = nil
    ) {
      self.state = Mutex(State(muteHostAudio: muteHostAudio, deliveryMode: deliveryMode))
      self.onBuffer = onBuffer
      self.startError = startError
    }

    func start() throws {
      if let startError {
        state.withLock { $0.startCalls += 1 }
        throw startError
      }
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
    struct State: Sendable {
      var startCalls = 0
      var stopCalls = 0
      var updateCalls = 0
      var isCapturing = false
    }

    let state = Mutex(State())
    var scStream: SCStream? { nil }
    private let onStartCapture: (@Sendable () async throws -> Void)?

    init(onStartCapture: (@Sendable () async throws -> Void)? = nil) {
      self.onStartCapture = onStartCapture
    }

    func startCapture() async throws {
      state.withLock { $0.startCalls += 1 }
      if let onStartCapture {
        try await onStartCapture()
      }
      state.withLock { $0.isCapturing = true }
    }

    func stopCapture(_ completionHandler: (@Sendable ((any Error)?) -> Void)?) {
      state.withLock {
        $0.stopCalls += 1
        $0.isCapturing = false
      }
      completionHandler?(nil)
    }

    func updateConfiguration(_ config: SCStreamConfiguration) async throws {
      state.withLock { $0.updateCalls += 1 }
    }
  }

  private nonisolated static func makePCMBuffer(
    frames: Int = 480,
    amplitude: Float
  ) -> AVAudioPCMBuffer {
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
      let s = amplitude == 0 ? 0 : amplitude * Float(sin(2.0 * .pi * 440.0 * Double(frame) / 48_000.0))
      ptr[frame * 2] = s
      ptr[frame * 2 + 1] = s
    }
    return buffer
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

  // MARK: - SM1 Bug A3: RelaySession Ordered Control Dispatch

  @Test("SM1 Bug A3: OrderedControlDispatcher serializes rapid setDesktopMode(.fullDesktop -> .singleApp) in strict FIFO order")
  @MainActor
  func relaySessionSerializesSetDesktopModeAndResizeTasksInFIFOOrder() async {
    let harness = DesktopModeTestHarness()
    let controller = harness.controller

    let dispatcher = OrderedControlDispatcher<ControlRequest>(
      handle: { request in
        if case .setDesktopMode(let mode, let display) = request {
          await controller.setMode(mode, display: display)
        }
      }
    )

    let relayQueue = DispatchQueue(label: "test.tla.bugA3.relay")
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      harness.restoreWindowsSuspension = started
      relayQueue.async {
        dispatcher.enqueue(.setDesktopMode(mode: .fullDesktop, display: DisplaySize(width: 2560, height: 1440)))
        dispatcher.enqueue(.setDesktopMode(mode: .singleApp, display: nil))
      }
    }

    // While the first `.setDesktopMode(.fullDesktop)` is suspended mid-transition, the second `.singleApp` must still be queued.
    #expect(harness.broadcasts.isEmpty)
    #expect(harness.captureTargets.isEmpty)

    harness.restoreWindowsResumeContinuation?.resume()
    harness.restoreWindowsResumeContinuation = nil
    await dispatcher.waitUntilIdle()

    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)
    #expect(harness.captureTargets.map(\.desktopMode) == [.fullDesktop, .singleApp])
    #expect(harness.broadcasts.map(\.mode) == [.fullDesktop, .singleApp])
    #expect(harness.privacyPolicies.last?.kept == [harness.virtualID])
    #expect(harness.privacyPolicies.last?.passThrough == [])
  }

  @Test("SM1 Bug A3: OrderedControlDispatcher coalesces consecutive trailing resizes without reordering mode switches")
  @MainActor
  func orderedControlDispatcherCoalescesTrailingResizesWithoutReorderingModeSwitches() async {
    enum Action: Sendable {
      case mode(DesktopMode)
      case resize(DisplaySize)
    }

    let executed = Mutex<[String]>([])
    let firstEntered = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let firstResume = Mutex<CheckedContinuation<Void, Never>?>(nil)

    let dispatcher = OrderedControlDispatcher<Action>(
      coalesceTrailing: { last, incoming in
        if case .resize = last, case .resize = incoming {
          last = incoming
          return true
        }
        return false
      },
      handle: { action in
        switch action {
        case .mode(let mode):
          executed.withLock { $0.append("mode:\(mode)") }
          if mode == .fullDesktop {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
              firstResume.withLock { $0 = cont }
              Self.resumeContinuation(firstEntered)
            }
          }
        case .resize(let size):
          executed.withLock { $0.append("resize:\(size.width)x\(size.height)") }
        }
      }
    )

    let bgQueue = DispatchQueue(label: "test.tla.bugA3.coalesce")
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      firstEntered.withLock { $0 = started }
      bgQueue.async {
        dispatcher.enqueue(.mode(.fullDesktop))
        dispatcher.enqueue(.resize(DisplaySize(width: 1920, height: 1080)))
        dispatcher.enqueue(.resize(DisplaySize(width: 2560, height: 1440)))
        dispatcher.enqueue(.mode(.singleApp))
        dispatcher.enqueue(.resize(DisplaySize(width: 1180, height: 2556)))
      }
    }

    Self.resumeContinuation(firstResume)
    await dispatcher.waitUntilIdle()

    #expect(executed.withLock { $0 } == [
      "mode:fullDesktop",
      "resize:2560x1440",
      "mode:singleApp",
      "resize:1180x2556",
    ])
  }

  @Test("SM1 Bug A3: OrderedControlDispatcher.stop discards pending queued actions")
  @MainActor
  func orderedControlDispatcherStopDiscardsPendingActions() async {
    let executed = Mutex<[Int]>([])
    let firstEntered = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let firstResume = Mutex<CheckedContinuation<Void, Never>?>(nil)

    let dispatcher = OrderedControlDispatcher<Int>(handle: { value in
      executed.withLock { $0.append(value) }
      if value == 1 {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          firstResume.withLock { $0 = cont }
          Self.resumeContinuation(firstEntered)
        }
      }
    })

    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      firstEntered.withLock { $0 = started }
      dispatcher.enqueue(1)
      dispatcher.enqueue(2)
      dispatcher.enqueue(3)
    }

    dispatcher.stop()
    dispatcher.enqueue(4)

    Self.resumeContinuation(firstResume)
    await dispatcher.waitUntilIdle()

    #expect(executed.withLock { $0 } == [1])
  }

  // MARK: - SM1 Bug A4: HostModel Stage Lifecycle & DesktopModeController Teardown

  @Test("SM1 Bug A4: beginSession awaits in-flight last-session teardown without split-brain state or leaked PrivacyScreen")
  @MainActor
  func beginSessionAwaitsInFlightLastSessionTeardownWithoutSplitBrain() async throws {
    struct FakeStage {
      var id: CGDirectDisplayID
      var geometry: DisplaySize
      var menuBarHeight: Int
      var desktopMode: DesktopMode = .singleApp
    }

    let lifecycle = HostStageLifecycle<FakeStage>()
    var streamerMode: DesktopMode?
    var uncoveredCount = 0
    var activePrivacy: (kept: Set<CGDirectDisplayID>, passThrough: Set<CGDirectDisplayID>, holdDock: Bool)?
    var nextStageID: CGDirectDisplayID = 9001

    let harness = DesktopModeTestHarness()
    let desktopMode = DesktopModeController(hooks: DesktopModeController.Hooks(
      currentVirtualStage: {
        lifecycle.stage.map {
          DesktopModeController.VirtualStageSnapshot(
            id: $0.id,
            geometry: $0.geometry,
            menuBarHeight: $0.menuBarHeight,
            area: CGRect(x: 1512, y: 24, width: 590, height: 1222),
            fullBounds: CGRect(x: 1512, y: 0, width: 590, height: 1278)
          )
        }
      },
      configureVirtualDisplay: { mode, geometry in
        guard let stage = lifecycle.stage else { return nil }
        return DesktopModeController.VirtualStageSnapshot(
          id: stage.id,
          geometry: geometry ?? stage.geometry,
          menuBarHeight: mode == .fullDesktop ? 0 : stage.menuBarHeight,
          area: CGRect(x: 1512, y: 24, width: 590, height: 1222),
          fullBounds: CGRect(x: 1512, y: 0, width: 590, height: 1278)
        )
      },
      mirrorPhysicalDisplays: { _ in .failed("disabled") },
      restoreMirror: { _ in false },
      fallbackMainDisplay: { harness.fallbackMain },
      restoreSingleAppWindows: { rect in
        harness.events.append("restoreWindows:\(Int(rect.minX))x\(Int(rect.width))")
        if let started = harness.restoreWindowsSuspension {
          harness.restoreWindowsSuspension = nil
          await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
            harness.restoreWindowsResumeContinuation = next
            started.resume()
          }
        }
      },
      setStageWindowsFullDesktop: { enabled in harness.events.append("stageFullDesktop:\(enabled)") },
      onStageWillResize: {},
      onStageResized: {},
      currentStageWindowID: { 42 },
      updateWindowSettler: { _, _, _ in },
      cancelWindowSettlerTarget: {},
      applyPrivacyAndDockPolicy: {
        guard !lifecycle.viewers.isEmpty else {
          activePrivacy = nil
          uncoveredCount += 1
          return
        }
        let policy = harness.controller.privacyScreenPolicy(virtualDisplayID: lifecycle.stage?.id, spareDisplayID: nil)
        activePrivacy = policy
        harness.privacyPolicies.append(policy)
      },
      setCaptureTarget: { target in
        streamerMode = target.desktopMode
        harness.captureTargets.append(target)
      },
      resizeStreamers: { _ in },
      broadcastDesktopMode: { mode, size in
        harness.broadcasts.append((mode, size))
      },
      broadcastControllerShowsWindow: { _ in },
      releasePointerButtons: {},
      followFocus: {}
    ), allowHardwareMirroring: false)
    harness.controller = desktopMode

    func applyPrivacy() {
      if lifecycle.viewers.isEmpty {
        activePrivacy = nil
        uncoveredCount += 1
      } else {
        let policy = desktopMode.privacyScreenPolicy(virtualDisplayID: lifecycle.stage?.id, spareDisplayID: nil)
        activePrivacy = policy
        harness.privacyPolicies.append(policy)
      }
    }

    func begin(_ id: UUID) async throws -> FakeStage {
      try await lifecycle.beginSession(
        id: id,
        key: "key-\(id)",
        name: "Phone",
        onBeforeAcquireStage: {},
        makeStage: {
          defer { nextStageID += 1 }
          return FakeStage(id: nextStageID, geometry: DisplaySize(width: 1180, height: 2556), menuBarHeight: 24)
        },
        onCancelledOrphanStage: { _ in
          applyPrivacy()
        },
        onFirstViewer: {},
        onViewerJoined: { joined in
          lifecycle.setController(id)
          streamerMode = desktopMode.mode
          applyPrivacy()
          _ = joined
        }
      )
    }

    func end(_ id: UUID) async {
      await lifecycle.endSession(
        id: id,
        onViewerRemoved: { _ in },
        teardownLastSession: { _ in
          _ = await desktopMode.teardownOnLastSessionEnd()
          lifecycle.clearStage()
          streamerMode = nil
          applyPrivacy()
        }
      )
    }

    // 1. Session 1 connects and launches fullDesktop, suspending inside `restoreSingleAppWindows`.
    let session1 = UUID()
    let stage1 = try await begin(session1)
    #expect(stage1.id == 9001)
    #expect(streamerMode == .singleApp)

    var setFullTask: Task<Void, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      harness.restoreWindowsSuspension = started
      setFullTask = Task { @MainActor in
        await desktopMode.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
      }
    }

    // 2. Session 1 drops; `endSession(session1)` enters `teardownOnLastSessionEnd()` and awaits `enterFullDesktop`.
    let end1Task = Task { @MainActor in
      await end(session1)
    }
    let teardownActive = await Self.waitUntilAsync { lifecycle.isTearingDown }
    #expect(teardownActive)

    // 3. Session 2 reconnects concurrently while `teardownOnLastSessionEnd()` is suspended!
    let session2 = UUID()
    let begin2Task = Task { @MainActor in
      try await begin(session2)
    }
    await Task.yield()
    await Task.yield()
    #expect(lifecycle.viewers.isEmpty)
    #expect(lifecycle.startingSessions.contains(session2))

    // 4. Resume `restoreSingleAppWindows`; aborted `enterFullDesktop` must never corrupt PrivacyScreen or ScreenStreamer,
    //    `end(session1)` must uncover the Mac cleanly, and only then `begin(session2)` acquires a clean `.singleApp` stage.
    harness.restoreWindowsResumeContinuation?.resume()
    harness.restoreWindowsResumeContinuation = nil

    await setFullTask?.value
    await end1Task.value
    let stage2 = try await begin2Task.value

    #expect(stage2.id == 9002)
    #expect(uncoveredCount == 1)
    #expect(harness.captureTargets.isEmpty)
    #expect(harness.broadcasts.isEmpty)
    #expect(desktopMode.mode == .singleApp)
    #expect(desktopMode.backend == .singleApp)
    #expect(streamerMode == .singleApp)
    #expect(lifecycle.viewers.count == 1)
    #expect(activePrivacy?.kept == [stage2.id])
    #expect(activePrivacy?.passThrough == [])
    #expect(activePrivacy?.holdDock == true)

    // 5. Disconnecting session 2 restores uncovered state cleanly.
    await end(session2)
    #expect(lifecycle.stage == nil)
    #expect(lifecycle.viewers.isEmpty)
    #expect(uncoveredCount == 2)
    #expect(activePrivacy == nil)
    #expect(desktopMode.mode == .singleApp)
  }

  @Test("SM1 Bug A4: beginSession cancelled while awaiting in-flight teardown throws CancellationError and leaves Mac uncovered")
  @MainActor
  func beginSessionCancelledDuringInFlightTeardownLeavesMacUncovered() async throws {
    let lifecycle = HostStageLifecycle<CGDirectDisplayID>()
    let harness = DesktopModeTestHarness()
    var uncoveredCount = 0

    let session1 = UUID()
    _ = try await lifecycle.beginSession(
      id: session1,
      key: "k1",
      name: "P1",
      onBeforeAcquireStage: {},
      makeStage: { 9001 },
      onCancelledOrphanStage: { _ in uncoveredCount += 1 },
      onFirstViewer: {},
      onViewerJoined: { _ in }
    )

    var setFullTask: Task<Void, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      harness.restoreWindowsSuspension = started
      setFullTask = Task { @MainActor in
        await harness.controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
      }
    }

    let end1Task = Task { @MainActor in
      await lifecycle.endSession(
        id: session1,
        onViewerRemoved: { _ in },
        teardownLastSession: { _ in
          _ = await harness.controller.teardownOnLastSessionEnd()
          lifecycle.clearStage()
          uncoveredCount += 1
        }
      )
    }
    let tearingDown = await Self.waitUntilAsync { lifecycle.isTearingDown }
    #expect(tearingDown)

    let session2 = UUID()
    let begin2Task = Task { @MainActor in
      try await lifecycle.beginSession(
        id: session2,
        key: "k2",
        name: "P2",
        onBeforeAcquireStage: {},
        makeStage: { 9002 },
        onCancelledOrphanStage: { _ in uncoveredCount += 1 },
        onFirstViewer: {},
        onViewerJoined: { _ in }
      )
    }
    await Task.yield()
    await Task.yield()

    // Session 2 cancels while still waiting for session 1's teardown to finish.
    await lifecycle.endSession(id: session2, onViewerRemoved: { _ in }, teardownLastSession: { _ in })

    harness.restoreWindowsResumeContinuation?.resume()
    harness.restoreWindowsResumeContinuation = nil

    await setFullTask?.value
    await end1Task.value

    var threwCancellation = false
    do {
      _ = try await begin2Task.value
    } catch is CancellationError {
      threwCancellation = true
    }

    #expect(threwCancellation)
    #expect(lifecycle.stage == nil)
    #expect(lifecycle.viewers.isEmpty)
    #expect(lifecycle.startingSessions.isEmpty)
    #expect(harness.controller.mode == .singleApp)
    #expect(uncoveredCount == 1)
  }

  @Test("SM1 Bug A4: exitFullDesktop and performResize aborted by teardownOnLastSessionEnd never mutate post-teardown state")
  @MainActor
  func exitFullDesktopAndResizeAbortedDuringTeardownNeverMutatePostTeardownState() async {
    // 1. exitFullDesktop suspended inside `configureVirtualDisplay(.singleApp, ...)` (headless virtual display path).
    let exitHarness = DesktopModeTestHarness()
    exitHarness.fallbackMain = nil
    let exitController = exitHarness.controller

    await exitController.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(exitController.backend == .fullDesktopVirtualHeadless(displayID: exitHarness.virtualID))
    exitHarness.captureTargets.removeAll()
    exitHarness.broadcasts.removeAll()
    exitHarness.privacyPolicies.removeAll()

    var exitTask: Task<Void, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      exitHarness.configureSuspension = started
      exitTask = Task { @MainActor in
        await exitController.setMode(.singleApp, display: nil)
      }
    }

    let teardown1 = Task { @MainActor in
      await exitController.teardownOnLastSessionEnd()
    }
    await Task.yield()

    exitHarness.configureResumeContinuation?.resume()
    exitHarness.configureResumeContinuation = nil
    await exitTask?.value
    let wasFull = await teardown1.value

    #expect(wasFull == true)
    #expect(exitController.mode == .singleApp)
    #expect(exitController.backend == .singleApp)
    #expect(exitHarness.captureTargets.isEmpty)
    #expect(exitHarness.broadcasts.isEmpty)
    #expect(exitHarness.privacyPolicies.isEmpty)

    // 2. performResize suspended inside `configureVirtualDisplay(.singleApp, ...)` aborts cleanly on teardown.
    let resizeHarness = DesktopModeTestHarness()
    let resizeController = resizeHarness.controller
    var resizeTask: Task<Void, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      resizeHarness.configureSuspension = started
      resizeTask = Task { @MainActor in
        await resizeController.resize(to: DisplaySize(width: 1200, height: 2400))
      }
    }

    let teardown2 = Task { @MainActor in
      await resizeController.teardownOnLastSessionEnd()
    }
    await Task.yield()

    resizeHarness.configureResumeContinuation?.resume()
    resizeHarness.configureResumeContinuation = nil
    await resizeTask?.value
    _ = await teardown2.value

    #expect(resizeHarness.resizedGeometries.isEmpty)
    #expect(!resizeHarness.events.contains("stageResized"))
  }

  // MARK: - SM2 Bug 7: ScreenStreamer Startup Stop Race

  @Test("SM2 Bug 7: stop() while shareableDisplay is suspended prevents SystemAudioTap from ever starting")
  func screenStreamerStopDuringShareableDisplayNeverStartsSystemAudioTap() async throws {
    let queue = DispatchQueue(label: "test.tla.bug7.displaySuspend")
    let tapFactoryCalls = Mutex(0)
    let streamFactoryCalls = Mutex(0)
    let prepareEntered = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let prepareResume = Mutex<CheckedContinuation<Void, Never>?>(nil)

    let hooks = ScreenStreamer.StartupHooks(
      prepareDisplay: { _, _ in
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          prepareResume.withLock { $0 = cont }
          Self.resumeContinuation(prepareEntered)
        }
      },
      makeAudioTap: { _, mute, mode, onBuffer in
        tapFactoryCalls.withLock { $0 += 1 }
        return SpyAudioTap(muteHostAudio: mute, deliveryMode: mode, onBuffer: onBuffer)
      },
      makeStream: {
        streamFactoryCalls.withLock { $0 += 1 }
        return SpyCaptureStream()
      }
    )

    let streamer = ScreenStreamer(
      displayID: 1,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      startupHooks: hooks
    )

    var startTask: Task<Void, any Error>?
    await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
      prepareEntered.withLock { $0 = entered }
      startTask = Task {
        try await streamer.start()
      }
    }

    // Exact SM2 Bug 7 TLC interleaving: session stops while `shareableDisplay` is suspended.
    streamer.stop()

    Self.resumeContinuation(prepareResume)

    try await startTask?.value
    queue.sync {}

    #expect(tapFactoryCalls.withLock { $0 } == 0)
    #expect(streamFactoryCalls.withLock { $0 } == 0)
  }

  @Test("SM2 Bug 7: stop() during stream.startCapture() immediately stops registered tap and cleans up stream on resume")
  func screenStreamerStopDuringStartCaptureImmediatelyStopsRegisteredTapAndStream() async throws {
    let queue = DispatchQueue(label: "test.tla.bug7.captureSuspend")
    let createdTap = Mutex<SpyAudioTap?>(nil)
    let createdStream = Mutex<SpyCaptureStream?>(nil)
    let captureEntered = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let captureResume = Mutex<CheckedContinuation<Void, Never>?>(nil)

    let hooks = ScreenStreamer.StartupHooks(
      prepareDisplay: { _, _ in },
      makeAudioTap: { _, mute, mode, onBuffer in
        let tap = SpyAudioTap(muteHostAudio: mute, deliveryMode: mode, onBuffer: onBuffer)
        createdTap.withLock { $0 = tap }
        return tap
      },
      makeStream: {
        let stream = SpyCaptureStream(onStartCapture: {
          await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            captureResume.withLock { $0 = cont }
            Self.resumeContinuation(captureEntered)
          }
        })
        createdStream.withLock { $0 = stream }
        return stream
      }
    )

    let streamer = ScreenStreamer(
      displayID: 1,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      startupHooks: hooks
    )

    var startTask: Task<Void, any Error>?
    await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
      captureEntered.withLock { $0 = entered }
      startTask = Task {
        try await streamer.start()
      }
    }

    let tap = try #require(createdTap.withLock { $0 })
    let stream = try #require(createdStream.withLock { $0 })
    #expect(tap.state.withLock { ($0.startCalls, $0.isActive) } == (1, true))

    // Stopping while `startCapture()` is suspended must stop the registered tap immediately!
    streamer.stop()
    #expect(tap.state.withLock { ($0.stopCalls, $0.isActive) } == (1, false))

    Self.resumeContinuation(captureResume)

    try await startTask?.value
    queue.sync {}

    #expect(stream.state.withLock { ($0.startCalls, $0.stopCalls, $0.isCapturing) } == (1, 1, false))
    #expect(tap.state.withLock { ($0.startCalls, $0.stopCalls, $0.isActive) } == (1, 1, false))
  }

  @Test("SM2 Bug 7: startCapture() failure immediately stops and releases SystemAudioTap")
  func screenStreamerStartCaptureFailureStopsAndReleasesAudioTap() async throws {
    let queue = DispatchQueue(label: "test.tla.bug7.captureFail")
    let createdTap = Mutex<SpyAudioTap?>(nil)

    let hooks = ScreenStreamer.StartupHooks(
      prepareDisplay: { _, _ in },
      makeAudioTap: { _, mute, mode, onBuffer in
        let tap = SpyAudioTap(muteHostAudio: mute, deliveryMode: mode, onBuffer: onBuffer)
        createdTap.withLock { $0 = tap }
        return tap
      },
      makeStream: {
        SpyCaptureStream(onStartCapture: {
          throw StreamerError.displayNotShareable
        })
      }
    )

    let streamer = ScreenStreamer(
      displayID: 1,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      startupHooks: hooks
    )

    var threw = false
    do {
      try await streamer.start()
    } catch StreamerError.displayNotShareable {
      threw = true
    }

    let tap = try #require(createdTap.withLock { $0 })
    #expect(threw)
    #expect(tap.state.withLock { ($0.startCalls, $0.stopCalls, $0.isActive) } == (1, 1, false))
  }

  // MARK: - SM2 Bug 5 & Audio Config Wire Order

  @Test("SM2 Bug 5: non-legacy AudioPipeline never emits unframed empty Data() silence markers")
  func nonLegacyAudioPipelineNeverEmitsUnframedEmptySilencePacket() throws {
    let cases: [(AudioProfile, AudioDeliveryMode, AudioPathHint)] = [
      (.pcmLossless, .lowLatency, .lanDirect),
      (.pcmLossless, .qualityPriority, .lanDirect),
      (.opusHigh, .lowLatency, .wanOrRelayed),
      (.opusHigh, .qualityPriority, .wanOrRelayed),
      (.opusStandard, .lowLatency, .wanOrRelayed),
    ]

    let activeBuf = Self.makePCMBuffer(frames: 480, amplitude: 0.25)
    let silentBuf = Self.makePCMBuffer(frames: 480, amplitude: 0.0)

    for (profile, mode, hint) in cases {
      let datagrams = Mutex<[Data]>([])
      let reliables = Mutex<[Data]>([])
      let pipeline = AudioPipeline(
        enabled: true,
        initialProfile: .legacyAACELD,
        send: { data in datagrams.withLock { $0.append(data) } },
        sendReliable: { data in reliables.withLock { $0.append(data) } }
      )
      defer { pipeline.stop() }

      let cfg = pipeline.configure(profile: profile, bitrate: nil, pathHint: hint, deliveryMode: mode)
      #expect(cfg.generation == 1)

      for _ in 0..<4 { pipeline.ingest(activeBuf) }
      for _ in 0..<15 { pipeline.ingest(silentBuf) }
      pipeline.flushQueueForTesting()

      let deadline = ContinuousClock.now + .milliseconds(1_500)
      while ContinuousClock.now < deadline {
        let all = datagrams.withLock { $0 } + reliables.withLock { $0 }
        let hasSilence = all.contains { (try? AudioPacket($0))?.flags.contains(.silence) == true }
        if hasSilence { break }
        Thread.sleep(forTimeInterval: 0.01)
      }
      pipeline.stop()

      let dList = datagrams.withLock { $0 }
      let rList = reliables.withLock { $0 }
      #expect(!dList.contains { $0.isEmpty })
      #expect(!rList.contains { $0.isEmpty })

      let targetLane = mode == .qualityPriority ? rList : dList
      let otherLane = mode == .qualityPriority ? dList : rList
      #expect(otherLane.isEmpty)

      let silencePackets = targetLane.compactMap { try? AudioPacket($0) }.filter { $0.flags.contains(.silence) }
      #expect(silencePackets.count == 1)
      #expect(silencePackets.first?.generation == cfg.generation)
    }

    // Also verify hot-switching from legacy while silentFrames is mid-accumulation never emits unframed Data().
    let datagrams = Mutex<[Data]>([])
    let pipeline = AudioPipeline(
      enabled: true,
      initialProfile: .legacyAACELD,
      send: { data in datagrams.withLock { $0.append(data) } }
    )
    defer { pipeline.stop() }

    for _ in 0..<4 { pipeline.ingest(activeBuf) }
    for _ in 0..<5 { pipeline.ingest(silentBuf) } // 2,400 silent frames (< 4,800 threshold)
    pipeline.flushQueueForTesting()

    let snapBeforeSwitch = datagrams.withLock { $0.count }
    let cfg = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect, deliveryMode: .lowLatency)
    for _ in 0..<12 { pipeline.ingest(silentBuf) } // crosses 4,800 after switch
    pipeline.flushQueueForTesting()
    Thread.sleep(forTimeInterval: 0.05)

    let postSwitch = datagrams.withLock { Array($0.dropFirst(snapBeforeSwitch)) }
    #expect(!postSwitch.contains { $0.isEmpty })
    let framedSilence = postSwitch.compactMap { try? AudioPacket($0) }.filter {
      $0.generation == cfg.generation && $0.flags.contains(.silence)
    }
    #expect(framedSilence.count == 1)
  }

  @Test("SM2 Bug 3 / Switching Order: ScreenStreamer.setAudioConfig emits onApplied before new-generation audio packets")
  func setAudioConfigInvokesOnAppliedBeforeNewGenerationAudioPacketEmits() async throws {
    let queue = DispatchQueue(label: "test.tla.audioOrder")
    let createdTap = Mutex<SpyAudioTap?>(nil)
    let timeline = Mutex<[String]>([])
    let legacyCount = Mutex(0)

    let recordPacket: @Sendable (Data) -> Void = { raw in
      if let pkt = try? AudioPacket(raw) {
        timeline.withLock {
          $0.append("audioPacket:gen=\(pkt.generation):seq=\(pkt.sequence):discont=\(pkt.flags.contains(.discontinuity))")
        }
      } else if !raw.isEmpty {
        legacyCount.withLock { $0 += 1 }
      }
    }

    let hooks = ScreenStreamer.StartupHooks(
      prepareDisplay: { _, _ in },
      makeAudioTap: { _, mute, mode, onBuffer in
        let tap = SpyAudioTap(muteHostAudio: mute, deliveryMode: mode, onBuffer: onBuffer)
        createdTap.withLock { $0 = tap }
        return tap
      },
      makeStream: { SpyCaptureStream() }
    )

    let streamer = ScreenStreamer(
      displayID: 1,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { channel, data in
        if channel == .audio { recordPacket(data) }
      },
      sendReliableAudio: { data in
        recordPacket(data)
      },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      audioPathHint: { .lanDirect },
      startupHooks: hooks
    )
    defer { streamer.stop() }

    try await streamer.start()
    let tap = try #require(createdTap.withLock { $0 })

    let activeBuf = Self.makePCMBuffer(frames: 960, amplitude: 0.25)
    for _ in 0..<4 { tap.emit(activeBuf) }

    let legacyReady = await Self.waitUntilAsync { legacyCount.withLock { $0 >= 1 } }
    #expect(legacyReady)

    // Pre-buffer extra 48 kHz frames so `audioPipeline` has bufferedFrames >= 960 ready to fire immediately.
    for _ in 0..<4 { tap.emit(activeBuf) }

    // 1. Hot-switch from legacyAACELD -> pcmLossless / qualityPriority (gen = 1).
    let cfg1 = queue.sync {
      streamer.setAudioConfig(
        profile: .pcmLossless,
        bitrate: nil,
        deliveryMode: .qualityPriority,
        muteHostAudio: true,
        includeExtendedDiagnostics: true,
        onApplied: { cfg in
          timeline.withLock { $0.append("controlApplied:gen=\(cfg.generation)") }
        }
      )
    }
    #expect(cfg1.generation == 1)
    for _ in 0..<3 { tap.emit(activeBuf) }

    let gen1Ready = await Self.waitUntilAsync {
      timeline.withLock { events in
        events.filter { $0.hasPrefix("audioPacket:gen=1:") }.count >= 2
      }
    }
    #expect(gen1Ready)

    // 2. Hot-switch from qualityPriority -> lowLatency (gen = 2).
    let cfg2 = queue.sync {
      streamer.setAudioConfig(
        profile: .pcmLossless,
        bitrate: nil,
        deliveryMode: .lowLatency,
        muteHostAudio: true,
        includeExtendedDiagnostics: true,
        onApplied: { cfg in
          timeline.withLock { $0.append("controlApplied:gen=\(cfg.generation)") }
        }
      )
    }
    #expect(cfg2.generation == 2)
    for _ in 0..<3 { tap.emit(activeBuf) }

    let gen2Ready = await Self.waitUntilAsync {
      timeline.withLock { events in
        events.filter { $0.hasPrefix("audioPacket:gen=2:") }.count >= 2
      }
    }
    #expect(gen2Ready)
    streamer.stop()

    let events = timeline.withLock { $0 }
    let ctrl1Idx = try #require(events.firstIndex(of: "controlApplied:gen=1"))
    let firstGen1PktIdx = try #require(events.firstIndex { $0.hasPrefix("audioPacket:gen=1:") })
    #expect(ctrl1Idx < firstGen1PktIdx)
    #expect(events[firstGen1PktIdx] == "audioPacket:gen=1:seq=0:discont=true")

    let ctrl2Idx = try #require(events.firstIndex(of: "controlApplied:gen=2"))
    let firstGen2PktIdx = try #require(events.firstIndex { $0.hasPrefix("audioPacket:gen=2:") })
    #expect(ctrl2Idx < firstGen2PktIdx)
    #expect(events[firstGen2PktIdx] == "audioPacket:gen=2:seq=0:discont=true")
  }
}
