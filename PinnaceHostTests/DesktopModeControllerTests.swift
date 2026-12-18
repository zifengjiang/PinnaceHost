import CoreGraphics
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import Testing

@Suite("DesktopModeController")
@MainActor
struct DesktopModeControllerTests {
  // MARK: - VirtualDisplay & ScreenStreamer Pure Spec Tests

  @Test("fullDesktopModeSpec picks 1x for 1080p, 2x HiDPI for >= 2200x1400, clamps > 4096, and respects 1x VMs")
  func fullDesktopModeSpecSelection() {
    let fhd = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 1920, height: 1080), supportsHiDPI: true)
    #expect(fhd == VirtualDisplay.FullDesktopModeSpec(pointWidth: 1920, pointHeight: 1080, pixelsPerPoint: 1))
    #expect(fhd.pixelSize == DisplaySize(width: 1920, height: 1080))

    let qhd = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 2560, height: 1440), supportsHiDPI: true)
    #expect(qhd == VirtualDisplay.FullDesktopModeSpec(pointWidth: 1280, pointHeight: 720, pixelsPerPoint: 2))
    #expect(qhd.pixelSize == DisplaySize(width: 2560, height: 1440))

    let uhd = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 3840, height: 2160), supportsHiDPI: true)
    #expect(uhd == VirtualDisplay.FullDesktopModeSpec(pointWidth: 1920, pointHeight: 1080, pixelsPerPoint: 2))
    #expect(uhd.pixelSize == DisplaySize(width: 3840, height: 2160))

    let ultrawide = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 3440, height: 1440), supportsHiDPI: true)
    #expect(ultrawide == VirtualDisplay.FullDesktopModeSpec(pointWidth: 1720, pointHeight: 720, pixelsPerPoint: 2))

    let ipad = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 2388, height: 1668), supportsHiDPI: true)
    #expect(ipad == VirtualDisplay.FullDesktopModeSpec(pointWidth: 1194, pointHeight: 834, pixelsPerPoint: 2))

    let fiveK = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 5120, height: 2880), supportsHiDPI: true)
    #expect(fiveK == VirtualDisplay.FullDesktopModeSpec(pointWidth: 2048, pointHeight: 1152, pixelsPerPoint: 2))
    #expect(fiveK.pixelSize == DisplaySize(width: 4096, height: 2304))

    let odd = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 1921, height: 1081), supportsHiDPI: true)
    #expect(odd == VirtualDisplay.FullDesktopModeSpec(pointWidth: 1920, pointHeight: 1080, pixelsPerPoint: 1))

    let vmNoHiDPI = VirtualDisplay.fullDesktopModeSpec(for: DisplaySize(width: 2560, height: 1440), supportsHiDPI: false)
    #expect(vmNoHiDPI == VirtualDisplay.FullDesktopModeSpec(pointWidth: 2560, pointHeight: 1440, pixelsPerPoint: 1))
  }

  @Test("ScreenStreamer.sourceRect crops menuBar & dockStrip only in singleApp mode")
  func screenStreamerSourceRectByMode() {
    let single = ScreenStreamer.sourceRect(
      for: CGSize(width: 590, height: 1334),
      menuBarHeight: 24,
      desktopMode: .singleApp
    )
    #expect(single == CGRect(x: 0, y: 24, width: 590, height: 1334 - 24 - CGFloat(VirtualDisplay.dockStrip)))

    let full = ScreenStreamer.sourceRect(
      for: CGSize(width: 1280, height: 720),
      menuBarHeight: 24,
      desktopMode: .fullDesktop
    )
    #expect(full == CGRect(x: 0, y: 0, width: 1280, height: 720))
  }

  // MARK: - DisplayMirrorController Tests

  private final class FakeMirrorTopology {
    struct Display {
      var id: CGDirectDisplayID
      var bounds: CGRect
      var mirrorMaster: CGDirectDisplayID
      var online = true
    }

    var displays: [CGDirectDisplayID: Display]
    var mainID: CGDirectDisplayID
    var appKitScreens: Set<CGDirectDisplayID>
    var nextTransactionError: CGError?
    var freezeSettle = false
    var transactions: [(origins: [(CGDirectDisplayID, Int32, Int32)], mirrors: [(CGDirectDisplayID, CGDirectDisplayID)])] = []

    init(displays: [Display], mainID: CGDirectDisplayID) {
      self.displays = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
      self.mainID = mainID
      self.appKitScreens = Set(displays.filter(\.online).map(\.id))
    }

    func makeBackend() -> DisplayMirrorController.Backend {
      DisplayMirrorController.Backend(
        onlineDisplayIDs: {
          self.displays.values.filter(\.online).map(\.id).sorted()
        },
        displayBounds: { id in
          self.displays[id]?.bounds ?? .zero
        },
        mirrorsDisplay: { id in
          self.displays[id]?.mirrorMaster ?? kCGNullDirectDisplay
        },
        mainDisplayID: {
          self.mainID
        },
        hasAppKitScreen: { id in
          self.appKitScreens.contains(id)
        },
        applyTransaction: { origins, mirrors in
          self.transactions.append((origins, mirrors))
          if let err = self.nextTransactionError {
            self.nextTransactionError = nil
            return err
          }
          guard !self.freezeSettle else { return .success }
          for (id, master) in mirrors {
            if var d = self.displays[id] {
              d.mirrorMaster = master
              self.displays[id] = d
            }
          }
          for (id, x, y) in origins {
            if var d = self.displays[id] {
              d.bounds.origin = CGPoint(x: Int(x), y: Int(y))
              self.displays[id] = d
              if x == 0 && y == 0 && d.mirrorMaster == kCGNullDirectDisplay {
                self.mainID = id
              }
            }
          }
          if let newMain = self.displays.values.first(where: {
            $0.online && $0.mirrorMaster == kCGNullDirectDisplay && $0.bounds.origin == .zero
          })?.id {
            self.mainID = newMain
          }
          return .success
        },
        sleep: { _ in await Task.yield() }
      )
    }
  }

  @Test("DisplayMirrorController disables hardware mirroring by default and performs zero display transactions")
  func mirrorDisabledByDefaultPerformsNoTransactions() async {
    let physicalID: CGDirectDisplayID = 1
    let virtualID: CGDirectDisplayID = 9001
    let topo = FakeMirrorTopology(
      displays: [
        .init(id: physicalID, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), mirrorMaster: kCGNullDirectDisplay),
        .init(id: virtualID, bounds: CGRect(x: 1512, y: 0, width: 1280, height: 720), mirrorMaster: kCGNullDirectDisplay),
      ],
      mainID: physicalID
    )
    let controller = DisplayMirrorController(backend: topo.makeBackend())
    #expect(!controller.hardwareMirroringEnabled)

    let outcome = await controller.mirrorPhysicalDisplays(onto: virtualID)
    if case .failed = outcome {
      #expect(!controller.isMirroring)
      #expect(controller.mirroredMasterID == nil)
      #expect(topo.transactions.isEmpty)
      #expect(topo.displays[physicalID]?.mirrorMaster == kCGNullDirectDisplay)
      #expect(topo.mainID == physicalID)
    } else {
      Issue.record("Expected hardware mirroring to be disabled by default")
    }

    let restored = await controller.restore(relocatingVirtualDisplay: virtualID)
    #expect(!restored)
    #expect(topo.transactions.isEmpty)
  }

  @Test("DisplayMirrorController mirrors single physical display and atomically restores it when opted in")
  func mirrorSinglePhysicalDisplayAndRestore() async {
    let physicalID: CGDirectDisplayID = 1
    let virtualID: CGDirectDisplayID = 9001
    let topo = FakeMirrorTopology(
      displays: [
        .init(id: physicalID, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), mirrorMaster: kCGNullDirectDisplay),
        .init(id: virtualID, bounds: CGRect(x: 1512, y: 0, width: 1280, height: 720), mirrorMaster: kCGNullDirectDisplay),
      ],
      mainID: physicalID
    )
    let controller = DisplayMirrorController(backend: topo.makeBackend(), hardwareMirroringEnabled: true)

    let outcome = await controller.mirrorPhysicalDisplays(onto: virtualID)
    #expect(outcome == .mirrored(physicalCount: 1))
    #expect(controller.isMirroring)
    #expect(controller.mirroredMasterID == virtualID)
    #expect(topo.displays[physicalID]?.mirrorMaster == virtualID)
    #expect(topo.displays[virtualID]?.bounds.origin == .zero)
    #expect(topo.mainID == virtualID)

    // Idempotent second call performs no extra transaction.
    let txCountBefore = topo.transactions.count
    let second = await controller.mirrorPhysicalDisplays(onto: virtualID)
    #expect(second == .mirrored(physicalCount: 1))
    #expect(topo.transactions.count == txCountBefore)

    // Restore unmirrors physical display back to (0, 0) and moves virtual display off (0, 0).
    let restored = await controller.restore(relocatingVirtualDisplay: virtualID)
    #expect(restored)
    #expect(!controller.isMirroring)
    #expect(controller.mirroredMasterID == nil)
    #expect(topo.displays[physicalID]?.mirrorMaster == kCGNullDirectDisplay)
    #expect(topo.displays[physicalID]?.bounds.origin == .zero)
    #expect(topo.displays[virtualID]?.bounds.origin == CGPoint(x: 1512, y: 0))
    #expect(topo.mainID == physicalID)

    // Idempotent second restore is a no-op returning false.
    #expect(await controller.restore(relocatingVirtualDisplay: virtualID) == false)
  }

  @Test("DisplayMirrorController preserves multi-display topology and handles mid-session disconnect")
  func mirrorMultiDisplayWithPreExistingMirrorAndDisconnect() async {
    let mainID: CGDirectDisplayID = 1
    let secondID: CGDirectDisplayID = 2
    let alreadyMirroredID: CGDirectDisplayID = 3
    let virtualID: CGDirectDisplayID = 9001

    let topo = FakeMirrorTopology(
      displays: [
        .init(id: mainID, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), mirrorMaster: kCGNullDirectDisplay),
        .init(id: secondID, bounds: CGRect(x: -1920, y: 0, width: 1920, height: 1080), mirrorMaster: kCGNullDirectDisplay),
        .init(id: alreadyMirroredID, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), mirrorMaster: mainID),
        .init(id: virtualID, bounds: CGRect(x: 1512, y: 0, width: 1280, height: 720), mirrorMaster: kCGNullDirectDisplay),
      ],
      mainID: mainID
    )
    let controller = DisplayMirrorController(backend: topo.makeBackend(), hardwareMirroringEnabled: true)

    let outcome = await controller.mirrorPhysicalDisplays(onto: virtualID)
    #expect(outcome == .mirrored(physicalCount: 3))
    #expect(topo.displays[mainID]?.mirrorMaster == virtualID)
    #expect(topo.displays[secondID]?.mirrorMaster == virtualID)
    #expect(topo.displays[alreadyMirroredID]?.mirrorMaster == virtualID)

    // Simulate external secondID monitor unplugged before restore.
    topo.displays[secondID]?.online = false

    let restored = await controller.restore(relocatingVirtualDisplay: virtualID)
    #expect(restored)
    #expect(topo.displays[mainID]?.mirrorMaster == kCGNullDirectDisplay)
    #expect(topo.displays[mainID]?.bounds.origin == .zero)
    #expect(topo.displays[alreadyMirroredID]?.mirrorMaster == mainID)
    #expect(topo.mainID == mainID)
  }

  @Test("DisplayMirrorController returns headless when 0 physical displays are online and rolls back on failure")
  func mirrorHeadlessAndFailureRollback() async {
    let virtualID: CGDirectDisplayID = 9001
    let headlessTopo = FakeMirrorTopology(
      displays: [.init(id: virtualID, bounds: CGRect(x: 0, y: 0, width: 1280, height: 720), mirrorMaster: kCGNullDirectDisplay)],
      mainID: virtualID
    )
    let headlessController = DisplayMirrorController(backend: headlessTopo.makeBackend(), hardwareMirroringEnabled: true)
    let headlessOutcome = await headlessController.mirrorPhysicalDisplays(onto: virtualID)
    #expect(headlessOutcome == .headless)
    #expect(!headlessController.isMirroring)
    #expect(headlessTopo.transactions.isEmpty)

    let physicalID: CGDirectDisplayID = 1
    let failingTopo = FakeMirrorTopology(
      displays: [
        .init(id: physicalID, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), mirrorMaster: kCGNullDirectDisplay),
        .init(id: virtualID, bounds: CGRect(x: 1512, y: 0, width: 1280, height: 720), mirrorMaster: kCGNullDirectDisplay),
      ],
      mainID: physicalID
    )
    failingTopo.nextTransactionError = .failure
    let failingController = DisplayMirrorController(backend: failingTopo.makeBackend(), hardwareMirroringEnabled: true)
    if case .failed = await failingController.mirrorPhysicalDisplays(onto: virtualID) {
      #expect(!failingController.isMirroring)
      #expect(failingTopo.mainID == physicalID)
    } else {
      Issue.record("Expected mirror failure on CGError.failure")
    }

    // Settle timeout also rolls back cleanly.
    failingTopo.freezeSettle = true
    if case .failed = await failingController.mirrorPhysicalDisplays(onto: virtualID) {
      #expect(!failingController.isMirroring)
      #expect(failingTopo.displays[physicalID]?.mirrorMaster == kCGNullDirectDisplay)
    } else {
      Issue.record("Expected mirror failure on settle timeout")
    }
  }

  // MARK: - DesktopModeController Lifecycle Tests

  private final class Harness {
    let virtualID: CGDirectDisplayID = 9001
    let mainID: CGDirectDisplayID = 1
    let allowHardwareMirroring: Bool
    var stage: DesktopModeController.VirtualStageSnapshot
    var mirrorOutcome: DisplayMirrorController.MirrorOutcome = .mirrored(physicalCount: 1)
    var fallbackMain: (id: CGDirectDisplayID, size: DisplaySize)? = (1, DisplaySize(width: 3024, height: 1964))
    var stageWindowID: CGWindowID? = 42
    var isMirrored = false

    var events: [String] = []
    var captureTargets: [ScreenStreamer.CaptureTarget] = []
    var resizedGeometries: [DisplaySize] = []
    var broadcasts: [(mode: DesktopMode, display: DisplaySize)] = []
    var showsWindows: [Bool] = []
    var privacyPolicies: [(kept: Set<CGDirectDisplayID>, passThrough: Set<CGDirectDisplayID>, holdDock: Bool)] = []
    var setModeSuspension: CheckedContinuation<Void, Never>?
    var mirrorResumeContinuation: CheckedContinuation<Void, Never>?
    var restoreWindowsSuspension: CheckedContinuation<Void, Never>?
    var restoreWindowsResumeContinuation: CheckedContinuation<Void, Never>?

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
          let requested = geometry ?? self.stage.geometry
          self.events.append("configureVirtualDisplay:\(mode):\(requested.width)x\(requested.height)")
          if mode == .fullDesktop {
            let spec = VirtualDisplay.fullDesktopModeSpec(for: requested, supportsHiDPI: true)
            self.stage.geometry = spec.pixelSize
            self.stage.menuBarHeight = 0
            self.stage.area = CGRect(x: 0, y: 0, width: spec.pointWidth, height: spec.pointHeight)
            self.stage.fullBounds = self.stage.area
          } else {
            self.stage.geometry = requested
            self.stage.menuBarHeight = 24
            let ptW = Double(requested.width) / 2
            let ptH = Double(requested.height) / 2
            self.stage.area = CGRect(x: 1512, y: 24, width: ptW, height: ptH)
            self.stage.fullBounds = CGRect(x: 1512, y: 0, width: ptW, height: ptH + 56)
          }
          return self.stage
        },
        mirrorPhysicalDisplays: { onto in
          self.events.append("mirror:\(onto)")
          if let started = self.setModeSuspension {
            self.setModeSuspension = nil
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
          let wasMirrored = self.isMirrored
          self.isMirrored = false
          return wasMirrored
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
        currentStageWindowID: {
          self.stageWindowID
        },
        updateWindowSettler: { id, menuBar, windowID in
          self.events.append("settler:\(id):\(menuBar):\(windowID.map(String.init) ?? "nil")")
        },
        cancelWindowSettlerTarget: {
          self.events.append("cancelSettler")
        },
        applyPrivacyAndDockPolicy: {
          let policy = self.controller.privacyScreenPolicy(virtualDisplayID: self.stage.id, spareDisplayID: nil)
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
        broadcastControllerShowsWindow: { shows in
          self.showsWindows.append(shows)
          self.events.append("showsWindow:\(shows)")
        },
        releasePointerButtons: {
          self.events.append("releaseButtons")
        },
        followFocus: {
          self.events.append("followFocus")
        }
      )
    }
  }

  @Test("Default fullDesktop uses safe Tier 2 main display direct capture with zero mirror configurations")
  func defaultTier2EnterResizeExitAndTeardownWithoutMirroring() async throws {
    let harness = Harness(initialSize: DisplaySize(width: 1180, height: 2556))
    harness.fallbackMain = (id: harness.mainID, size: DisplaySize(width: 3024, height: 1964))
    let controller = harness.controller
    #expect(!controller.allowHardwareMirroring)

    // Enter fullDesktop at 3840x2160 -> Tier 2 direct main display capture without touching display mirror config.
    await controller.setMode(.fullDesktop, display: DisplaySize(width: 3840, height: 2160))

    #expect(controller.mode == .fullDesktop)
    #expect(controller.backend == .fullDesktopMainDisplayFallback(displayID: harness.mainID))
    #expect(controller.activeCaptureDisplayID == harness.mainID)
    #expect(controller.activeDisplaySize == DisplaySize(width: 3024, height: 1964))
    #expect(harness.captureTargets.last == ScreenStreamer.CaptureTarget(
      displayID: harness.mainID,
      menuBarHeight: 0,
      geometry: DisplaySize(width: 3024, height: 1964),
      desktopMode: .fullDesktop
    ))
    #expect(harness.broadcasts.last?.mode == .fullDesktop)
    #expect(harness.broadcasts.last?.display == DisplaySize(width: 3024, height: 1964))
    #expect(harness.showsWindows.last == true)
    #expect(harness.privacyPolicies.last?.kept == [])
    #expect(harness.privacyPolicies.last?.passThrough == [harness.mainID])
    #expect(harness.privacyPolicies.last?.holdDock == false)

    let restoreIdx = try #require(harness.events.firstIndex { $0.hasPrefix("restoreWindows:") })
    let privacyIdx = try #require(harness.events.firstIndex { $0.hasPrefix("privacy:") })
    let captureIdx = try #require(harness.events.firstIndex { $0.hasPrefix("setCaptureTarget:") })
    #expect(restoreIdx < privacyIdx)
    #expect(privacyIdx < captureIdx)

    // Resize while in Tier 2 preserves physical aspect ratio and never invokes StageWindows resize.
    await controller.resize(to: DisplaySize(width: 1920, height: 1080))
    #expect(controller.activeDisplaySize == DisplaySize(width: 1662, height: 1080))
    #expect(harness.resizedGeometries.last == DisplaySize(width: 1662, height: 1080))
    #expect(!harness.events.contains("stageWillResize"))
    #expect(!harness.events.contains("stageResized"))

    // Exit back to singleApp restores original 1180x2556 and StageWindows single-app policy.
    await controller.setMode(.singleApp, display: nil)
    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)
    #expect(controller.activeCaptureDisplayID == harness.virtualID)
    #expect(controller.activeDisplaySize == DisplaySize(width: 1180, height: 2556))
    #expect(harness.captureTargets.last == ScreenStreamer.CaptureTarget(
      displayID: harness.virtualID,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      desktopMode: .singleApp
    ))
    #expect(harness.privacyPolicies.last?.kept == [harness.virtualID])
    #expect(harness.privacyPolicies.last?.passThrough == [])
    #expect(harness.privacyPolicies.last?.holdDock == true)
    #expect(harness.broadcasts.last?.mode == .singleApp)
    #expect(harness.broadcasts.last?.display == DisplaySize(width: 1180, height: 2556))

    // Re-enter fullDesktop and disconnect cleanly.
    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(controller.backend == .fullDesktopMainDisplayFallback(displayID: harness.mainID))
    let firstTeardown = await controller.teardownOnLastSessionEnd()
    let secondTeardown = await controller.teardownOnLastSessionEnd()
    #expect(firstTeardown == true)
    #expect(secondTeardown == false)
    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)

    // Entire enter -> resize -> exit -> re-enter -> teardown lifecycle never touches mirroring or virtual reconfiguration.
    #expect(!harness.events.contains { $0.hasPrefix("mirror:") })
    #expect(!harness.events.contains { $0.hasPrefix("restoreMirror:") })
    #expect(!harness.events.contains { $0.hasPrefix("configureVirtualDisplay:") })
  }

  @Test("Default headless Mac enters virtual headless fullDesktop without hardware mirroring")
  func defaultHeadlessFullDesktopWithoutMirroring() async {
    let harnessWhenMainEqualsVirtual = Harness()
    harnessWhenMainEqualsVirtual.fallbackMain = (
      id: harnessWhenMainEqualsVirtual.virtualID,
      size: DisplaySize(width: 2560, height: 1440)
    )
    let controllerA = harnessWhenMainEqualsVirtual.controller

    await controllerA.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(controllerA.mode == .fullDesktop)
    #expect(controllerA.backend == .fullDesktopVirtualHeadless(displayID: harnessWhenMainEqualsVirtual.virtualID))
    #expect(controllerA.activeCaptureDisplayID == harnessWhenMainEqualsVirtual.virtualID)
    #expect(harnessWhenMainEqualsVirtual.privacyPolicies.last?.kept == [harnessWhenMainEqualsVirtual.virtualID])
    #expect(harnessWhenMainEqualsVirtual.privacyPolicies.last?.passThrough == [])
    #expect(harnessWhenMainEqualsVirtual.privacyPolicies.last?.holdDock == false)
    #expect(await controllerA.teardownOnLastSessionEnd() == true)
    #expect(!harnessWhenMainEqualsVirtual.events.contains { $0.hasPrefix("mirror:") })
    #expect(!harnessWhenMainEqualsVirtual.events.contains { $0.hasPrefix("restoreMirror:") })

    let harnessWhenNoMain = Harness()
    harnessWhenNoMain.fallbackMain = nil
    let controllerB = harnessWhenNoMain.controller

    await controllerB.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(controllerB.mode == .fullDesktop)
    #expect(controllerB.backend == .fullDesktopVirtualHeadless(displayID: harnessWhenNoMain.virtualID))
    #expect(await controllerB.teardownOnLastSessionEnd() == true)
    #expect(!harnessWhenNoMain.events.contains { $0.hasPrefix("mirror:") })
    #expect(!harnessWhenNoMain.events.contains { $0.hasPrefix("restoreMirror:") })
  }

  @Test("Default Tier 2 disconnect teardown awaits in-flight transition without calling restoreMirror")
  func defaultTier2TeardownSerializesWithoutMirrorRestore() async {
    let harness = Harness()
    let controller = harness.controller

    var setModeTask: Task<Void, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      harness.restoreWindowsSuspension = started
      setModeTask = Task { @MainActor in
        await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
      }
    }

    let resizeTask = Task { @MainActor in
      await controller.resize(to: DisplaySize(width: 3840, height: 2160))
    }
    await Task.yield()

    let teardownTask = Task { @MainActor in
      await controller.teardownOnLastSessionEnd()
    }
    await Task.yield()

    harness.restoreWindowsResumeContinuation?.resume()
    harness.restoreWindowsResumeContinuation = nil

    await setModeTask?.value
    await resizeTask.value
    let firstTeardown = await teardownTask.value

    #expect(firstTeardown == true)
    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)
    #expect(controller.activeCaptureDisplayID == nil)
    #expect(harness.resizedGeometries.isEmpty)
    #expect(!harness.events.contains { $0.hasPrefix("mirror:") })
    #expect(!harness.events.contains { $0.hasPrefix("restoreMirror:") })

    let secondTeardown = await controller.teardownOnLastSessionEnd()
    #expect(secondTeardown == false)
    #expect(controller.mode == .singleApp)
  }

  @Test("Duplicate setDesktopMode calls in default Tier 2 mode are idempotent and never invoke mirroring")
  func defaultDuplicateSetModeIdempotency() async {
    let harness = Harness()
    harness.fallbackMain = (id: harness.mainID, size: DisplaySize(width: 3024, height: 1964))
    let controller = harness.controller

    await controller.setMode(.singleApp, display: nil)
    #expect(harness.captureTargets.isEmpty)

    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(harness.captureTargets.count == 1)

    await controller.setMode(.fullDesktop, display: nil)
    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(harness.captureTargets.count == 1)
    #expect(harness.resizedGeometries.isEmpty)
    #expect(!harness.events.contains { $0.hasPrefix("mirror:") })
    #expect(!harness.events.contains { $0.hasPrefix("restoreMirror:") })
  }

  @Test("Opt-in Tier 1 fullDesktop enter -> resize -> singleApp exit restores geometry, privacy, DockHold, and capture filter")
  func tier1EnterResizeAndExitRoundTrip() async throws {
    let harness = Harness(initialSize: DisplaySize(width: 1180, height: 2556), allowHardwareMirroring: true)
    let controller = harness.controller

    // Enter fullDesktop at 2560x1440.
    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))

    #expect(controller.mode == .fullDesktop)
    #expect(controller.backend == .fullDesktopVirtualMirror(displayID: harness.virtualID))
    #expect(controller.activeCaptureDisplayID == harness.virtualID)
    #expect(controller.activeDisplaySize == DisplaySize(width: 2560, height: 1440))
    #expect(harness.captureTargets.last == ScreenStreamer.CaptureTarget(
      displayID: harness.virtualID,
      menuBarHeight: 0,
      geometry: DisplaySize(width: 2560, height: 1440),
      desktopMode: .fullDesktop
    ))
    #expect(harness.broadcasts.last?.mode == .fullDesktop)
    #expect(harness.broadcasts.last?.display == DisplaySize(width: 2560, height: 1440))
    #expect(harness.showsWindows.last == true)
    #expect(harness.privacyPolicies.last?.kept == [])
    #expect(harness.privacyPolicies.last?.passThrough == [harness.virtualID])
    #expect(harness.privacyPolicies.last?.holdDock == false)

    // Verify ordering: privacy/DockHold applied BEFORE switching ScreenStreamer target, and single-app windows
    // were restored before mirroring.
    let restoreIdx = try #require(harness.events.firstIndex { $0.hasPrefix("restoreWindows:") })
    let mirrorIdx = try #require(harness.events.firstIndex { $0.hasPrefix("mirror:") })
    let privacyIdx = try #require(harness.events.firstIndex { $0.hasPrefix("privacy:") })
    let captureIdx = try #require(harness.events.firstIndex { $0.hasPrefix("setCaptureTarget:") })
    #expect(restoreIdx < mirrorIdx)
    #expect(mirrorIdx < privacyIdx)
    #expect(privacyIdx < captureIdx)

    // Resize external display to 3840x2160 while in fullDesktop (does not invoke StageWindows resize).
    await controller.resize(to: DisplaySize(width: 3840, height: 2160))
    #expect(controller.activeDisplaySize == DisplaySize(width: 3840, height: 2160))
    #expect(harness.resizedGeometries.last == DisplaySize(width: 3840, height: 2160))
    #expect(!harness.events.contains("stageWillResize"))
    #expect(!harness.events.contains("stageResized"))

    // Exit back to singleApp without explicit size -> restores original 1180x2556.
    await controller.setMode(.singleApp, display: nil)
    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)
    #expect(controller.activeDisplaySize == DisplaySize(width: 1180, height: 2556))
    let stageFullFalseIdx = try #require(harness.events.firstIndex(of: "stageFullDesktop:false"))
    let restoreMirrorIdx = try #require(harness.events.firstIndex(of: "restoreMirror:\(harness.virtualID)"))
    #expect(restoreMirrorIdx < stageFullFalseIdx)
    #expect(harness.captureTargets.last == ScreenStreamer.CaptureTarget(
      displayID: harness.virtualID,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      desktopMode: .singleApp
    ))
    #expect(harness.privacyPolicies.last?.kept == [harness.virtualID])
    #expect(harness.privacyPolicies.last?.passThrough == [])
    #expect(harness.privacyPolicies.last?.holdDock == true)
    #expect(harness.broadcasts.last?.mode == .singleApp)
    #expect(harness.broadcasts.last?.display == DisplaySize(width: 1180, height: 2556))
  }

  @Test("Opt-in Tier 1 falls back to Tier 2 main display cleanly when virtual mirroring fails")
  func tier2FallbackOnMirrorFailure() async {
    let harness = Harness(initialSize: DisplaySize(width: 1180, height: 2556), allowHardwareMirroring: true)
    harness.mirrorOutcome = .failed("CGCompleteDisplayConfiguration error -1")
    harness.fallbackMain = (id: harness.mainID, size: DisplaySize(width: 3024, height: 1964))
    let controller = harness.controller

    await controller.setMode(.fullDesktop, display: DisplaySize(width: 3840, height: 2160))
    #expect(controller.mode == .fullDesktop)
    #expect(controller.backend == .fullDesktopMainDisplayFallback(displayID: harness.mainID))
    #expect(controller.activeCaptureDisplayID == harness.mainID)
    #expect(controller.activeDisplaySize == DisplaySize(width: 3024, height: 1964))
    #expect(harness.privacyPolicies.last?.kept == [])
    #expect(harness.privacyPolicies.last?.passThrough == [harness.mainID])
    #expect(harness.privacyPolicies.last?.holdDock == false)

    // Resize while in Tier 2 preserves physical aspect ratio (never upscales past 3024x1964).
    await controller.resize(to: DisplaySize(width: 1920, height: 1080))
    #expect(controller.activeDisplaySize == DisplaySize(width: 1662, height: 1080))
    #expect(harness.resizedGeometries.last == DisplaySize(width: 1662, height: 1080))

    // Exit restores singleApp cleanly on virtual display without needing unmirror.
    await controller.setMode(.singleApp, display: nil)
    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)
    #expect(!harness.events.contains { $0.hasPrefix("restoreMirror:") })
    #expect(harness.captureTargets.last?.displayID == harness.virtualID)
    #expect(harness.captureTargets.last?.desktopMode == .singleApp)
  }

  @Test("Opt-in Tier 1 headless Mac keeps virtual display uncovered in fullDesktop mode")
  func headlessFullDesktopPolicy() async {
    let harness = Harness(allowHardwareMirroring: true)
    harness.mirrorOutcome = .headless
    let controller = harness.controller

    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(controller.backend == .fullDesktopVirtualHeadless(displayID: harness.virtualID))
    #expect(harness.privacyPolicies.last?.kept == [harness.virtualID])
    #expect(harness.privacyPolicies.last?.passThrough == [])
    #expect(harness.privacyPolicies.last?.holdDock == false)
  }

  @Test("Opt-in Tier 1 disconnect teardown awaits in-flight transition, unmirrors cleanly, and is idempotent")
  func teardownSerializesAndIsIdempotent() async {
    let harness = Harness(allowHardwareMirroring: true)
    let controller = harness.controller

    var setModeTask: Task<Void, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
      harness.setModeSuspension = started
      setModeTask = Task { @MainActor in
        await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
      }
    }

    // Enqueue a resize behind the suspended transition so it sits in pendingActions.
    let resizeTask = Task { @MainActor in
      await controller.resize(to: DisplaySize(width: 3840, height: 2160))
    }
    await Task.yield()

    // Trigger teardown while mirrorPhysicalDisplays is still suspended; it clears pending resize and awaits in-flight work.
    let teardownTask = Task { @MainActor in
      await controller.teardownOnLastSessionEnd()
    }
    await Task.yield()

    harness.mirrorResumeContinuation?.resume()
    harness.mirrorResumeContinuation = nil

    await setModeTask?.value
    await resizeTask.value
    let firstTeardown = await teardownTask.value

    #expect(firstTeardown == true)
    #expect(controller.mode == .singleApp)
    #expect(controller.backend == .singleApp)
    #expect(controller.activeCaptureDisplayID == nil)
    #expect(harness.events.contains("restoreMirror:\(harness.virtualID)"))
    #expect(harness.resizedGeometries.isEmpty)

    // Second teardown is clean and returns false.
    let secondTeardown = await controller.teardownOnLastSessionEnd()
    #expect(secondTeardown == false)
    #expect(controller.mode == .singleApp)
  }

  @Test("Opt-in Tier 1 duplicate setDesktopMode calls are idempotent")
  func duplicateSetModeIdempotency() async {
    let harness = Harness(allowHardwareMirroring: true)
    let controller = harness.controller

    // Duplicate singleApp stays singleApp without restarting capture.
    await controller.setMode(.singleApp, display: nil)
    #expect(harness.captureTargets.isEmpty)

    // Duplicate fullDesktop with same size stays fullDesktop without re-mirroring.
    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    let mirrorCount = harness.events.filter { $0.hasPrefix("mirror:") }.count
    await controller.setMode(.fullDesktop, display: nil)
    await controller.setMode(.fullDesktop, display: DisplaySize(width: 2560, height: 1440))
    #expect(harness.events.filter { $0.hasPrefix("mirror:") }.count == mirrorCount)
    #expect(harness.captureTargets.count == 1)
  }
}
