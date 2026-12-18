import CoreGraphics
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("DesktopMode")

/// Coordinates serialized transitions between `.singleApp` (cropped virtual stage) and `.fullDesktop`
/// (safe Tier 2 direct main-display capture via `CGMainDisplayID()`, with Tier 1 hardware mirroring disabled by default
/// due to the macOS 27.4 SkyLight `PKGManagedMenuSpaceSetNeedsMenuBarRebuildType` WindowServer deadlock).
@MainActor
final class DesktopModeController {
  enum ActiveBackend: Equatable, Sendable {
    case singleApp
    case fullDesktopVirtualMirror(displayID: CGDirectDisplayID)
    case fullDesktopVirtualHeadless(displayID: CGDirectDisplayID)
    case fullDesktopMainDisplayFallback(displayID: CGDirectDisplayID)
  }

  struct VirtualStageSnapshot: Equatable, Sendable {
    var id: CGDirectDisplayID
    var geometry: DisplaySize
    var menuBarHeight: Int
    var area: CGRect
    var fullBounds: CGRect
  }

  struct Hooks {
    var currentVirtualStage: @MainActor () -> VirtualStageSnapshot?
    var configureVirtualDisplay: @MainActor (_ mode: DesktopMode, _ geometry: DisplaySize?) async -> VirtualStageSnapshot?
    var mirrorPhysicalDisplays: @MainActor (_ onto: CGDirectDisplayID) async -> DisplayMirrorController.MirrorOutcome
    var restoreMirror: @MainActor (_ relocatingVirtualDisplay: CGDirectDisplayID?) async -> Bool
    var fallbackMainDisplay: @MainActor () -> (id: CGDirectDisplayID, size: DisplaySize)?
    var restoreSingleAppWindows: @MainActor (_ offStage: CGRect) async -> Void
    var setStageWindowsFullDesktop: @MainActor (_ enabled: Bool) -> Void
    var onStageWillResize: @MainActor () -> Void
    var onStageResized: @MainActor () async -> Void
    var currentStageWindowID: @MainActor () -> CGWindowID?
    var updateWindowSettler: @MainActor (_ displayID: CGDirectDisplayID, _ menuBarHeight: Int, _ targetWindowID: CGWindowID?) -> Void
    var cancelWindowSettlerTarget: @MainActor () -> Void
    var applyPrivacyAndDockPolicy: @MainActor () -> Void
    var setCaptureTarget: @MainActor (_ target: ScreenStreamer.CaptureTarget) -> Void
    var resizeStreamers: @MainActor (_ geometry: DisplaySize) -> Void
    var broadcastDesktopMode: @MainActor (_ mode: DesktopMode, _ display: DisplaySize) -> Void
    var broadcastControllerShowsWindow: @MainActor (_ showsWindow: Bool) -> Void
    var releasePointerButtons: @MainActor () -> Void
    var followFocus: @MainActor () -> Void
  }

  private enum ActionKind {
    case setMode(DesktopMode, DisplaySize?)
    case resize(DisplaySize)
  }

  private struct QueuedAction {
    var kind: ActionKind
    var waiters: [CheckedContinuation<Void, Never>]
  }

  /// Disabled by default: Tier 1 hardware mirroring (`CGConfigureDisplayMirrorOfDisplay` /
  /// `CGCompleteDisplayConfiguration`) triggers a macOS 27.4 (`26D5036g`) SkyLight
  /// (`PKGManagedMenuSpaceSetNeedsMenuBarRebuildType`) vs CoreAnimation `render-server` 40s WindowServer Watchdog
  /// deadlock. Full desktop mode therefore uses safe Tier 2 direct main-display capture (`CGMainDisplayID()`).
  static let defaultAllowHardwareMirroring = false

  private let hooks: Hooks
  let allowHardwareMirroring: Bool
  private(set) var mode: DesktopMode = .singleApp
  private(set) var backend: ActiveBackend = .singleApp
  private(set) var activeCaptureDisplayID: CGDirectDisplayID?
  private(set) var activeDisplaySize: DisplaySize?
  private(set) var preFullDesktopGeometry: DisplaySize?

  private var pendingActions: [QueuedAction] = []
  private var isProcessing = false
  private var isTearingDown = false
  private var abortedFullDesktopTransition = false
  private var teardownWaiters: [CheckedContinuation<Void, Never>] = []

  init(hooks: Hooks, allowHardwareMirroring: Bool = DesktopModeController.defaultAllowHardwareMirroring) {
    self.hooks = hooks
    self.allowHardwareMirroring = allowHardwareMirroring
  }

  /// Active `ScreenStreamer.CaptureTarget` for newly joining sessions while a session is already running.
  var currentCaptureTarget: ScreenStreamer.CaptureTarget? {
    guard let displayID = activeCaptureDisplayID ?? hooks.currentVirtualStage()?.id,
          let size = activeDisplaySize ?? hooks.currentVirtualStage()?.geometry
    else { return nil }
    let menuBarHeight = mode == .fullDesktop ? 0 : (hooks.currentVirtualStage()?.menuBarHeight ?? 0)
    return ScreenStreamer.CaptureTarget(
      displayID: displayID,
      menuBarHeight: menuBarHeight,
      geometry: size,
      desktopMode: mode
    )
  }

  /// Pure policy determining which displays stay uncovered, which receive a pass-through privacy cover,
  /// and whether `DockHold` should remain active.
  func privacyScreenPolicy(
    virtualDisplayID: CGDirectDisplayID?,
    spareDisplayID: CGDirectDisplayID?
  ) -> (kept: Set<CGDirectDisplayID>, passThrough: Set<CGDirectDisplayID>, holdDock: Bool) {
    switch backend {
    case .singleApp:
      let kept = Set([virtualDisplayID, spareDisplayID].compactMap { $0 })
      return (kept: kept, passThrough: [], holdDock: true)
    case .fullDesktopVirtualMirror(let displayID):
      return (kept: [], passThrough: [displayID], holdDock: false)
    case .fullDesktopVirtualHeadless(let displayID):
      return (kept: [displayID], passThrough: [], holdDock: false)
    case .fullDesktopMainDisplayFallback(let displayID):
      return (kept: [], passThrough: [displayID], holdDock: false)
    }
  }

  /// Serializes switching between `.singleApp` and `.fullDesktop` with an optional external display pixel size.
  func setMode(_ targetMode: DesktopMode, display: DisplaySize?) async {
    await enqueue(.setMode(targetMode, display))
  }

  /// Serializes display resizing according to the current desktop mode and backend.
  func resize(to geometry: DisplaySize) async {
    await enqueue(.resize(geometry))
  }

  /// Cancels queued actions, awaits any in-flight transition, restores any mirrored physical displays,
  /// and resets state back to `.singleApp` when the last session ends. Returns `true` if fullDesktop state was active
  /// or mirrored displays were restored.
  @discardableResult
  func teardownOnLastSessionEnd() async -> Bool {
    isTearingDown = true
    let queued = pendingActions
    pendingActions.removeAll()
    for action in queued {
      action.waiters.forEach { $0.resume() }
    }
    if isProcessing {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        teardownWaiters.append(continuation)
      }
    }

    let wasFullDesktop = mode == .fullDesktop || backend != .singleApp || abortedFullDesktopTransition
    hooks.releasePointerButtons()
    hooks.cancelWindowSettlerTarget()
    hooks.setStageWindowsFullDesktop(false)
    let restored: Bool
    if case .fullDesktopVirtualMirror = backend {
      let stageID = hooks.currentVirtualStage()?.id
      restored = await hooks.restoreMirror(stageID)
    } else {
      restored = false
    }

    mode = .singleApp
    backend = .singleApp
    activeCaptureDisplayID = nil
    activeDisplaySize = nil
    preFullDesktopGeometry = nil
    abortedFullDesktopTransition = false
    isTearingDown = false
    return wasFullDesktop || restored
  }

  private func enqueue(_ kind: ActionKind) async {
    guard !isTearingDown else { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      if case .resize = kind, let lastIndex = pendingActions.indices.last,
         case .resize = pendingActions[lastIndex].kind {
        pendingActions[lastIndex].kind = kind
        pendingActions[lastIndex].waiters.append(continuation)
      } else {
        pendingActions.append(QueuedAction(kind: kind, waiters: [continuation]))
      }
      if !isProcessing {
        isProcessing = true
        Task { @MainActor [weak self] in
          await self?.drainQueue()
        }
      }
    }
  }

  private func drainQueue() async {
    while !pendingActions.isEmpty {
      let next = pendingActions.removeFirst()
      switch next.kind {
      case .setMode(let targetMode, let display):
        await performSetMode(targetMode, display: display)
      case .resize(let geometry):
        await performResize(to: geometry)
      }
      next.waiters.forEach { $0.resume() }
    }
    isProcessing = false
    let waiters = teardownWaiters
    teardownWaiters.removeAll()
    waiters.forEach { $0.resume() }
  }

  private func performSetMode(_ targetMode: DesktopMode, display: DisplaySize?) async {
    switch targetMode {
    case .fullDesktop:
      if mode == .fullDesktop {
        if let display, display != activeDisplaySize {
          await performResize(to: display)
        } else if let effectiveSize = activeDisplaySize ?? hooks.currentVirtualStage()?.geometry {
          hooks.broadcastDesktopMode(.fullDesktop, effectiveSize)
        }
        return
      }
      await enterFullDesktop(requestedDisplay: display)

    case .singleApp:
      if mode == .singleApp {
        if let display, display != (activeDisplaySize ?? hooks.currentVirtualStage()?.geometry) {
          await performResize(to: display)
        }
        if let effectiveSize = activeDisplaySize ?? hooks.currentVirtualStage()?.geometry {
          hooks.broadcastDesktopMode(.singleApp, effectiveSize)
        }
        return
      }
      await exitFullDesktop(requestedDisplay: display)
    }
  }

  private func enterFullDesktop(requestedDisplay: DisplaySize?) async {
    guard let stage = hooks.currentVirtualStage() else { return }
    if preFullDesktopGeometry == nil {
      preFullDesktopGeometry = stage.geometry
    }
    let targetGeometry = requestedDisplay ?? stage.geometry

    hooks.releasePointerButtons()
    hooks.cancelWindowSettlerTarget()
    hooks.setStageWindowsFullDesktop(true)
    await hooks.restoreSingleAppWindows(stage.fullBounds)
    guard !isTearingDown else {
      abortedFullDesktopTransition = true
      return
    }

    if !allowHardwareMirroring {
      if let fallback = hooks.fallbackMainDisplay(), fallback.id != stage.id {
        let captureSize = Self.aspectPreservingCaptureSize(native: fallback.size, requested: targetGeometry)
        log.notice("Entering fullDesktop via safe Tier 2 direct main display capture \(fallback.id) (\(captureSize.width)x\(captureSize.height)); Tier 1 hardware mirroring disabled")
        mode = .fullDesktop
        backend = .fullDesktopMainDisplayFallback(displayID: fallback.id)
        activeCaptureDisplayID = fallback.id
        activeDisplaySize = captureSize
      } else {
        let configured = await hooks.configureVirtualDisplay(.fullDesktop, targetGeometry)
        guard !isTearingDown else {
          abortedFullDesktopTransition = true
          return
        }
        if let configured {
          log.notice("No physical main display available; entering fullDesktop headlessly on virtual display \(configured.id)")
          mode = .fullDesktop
          backend = .fullDesktopVirtualHeadless(displayID: configured.id)
          activeCaptureDisplayID = configured.id
          activeDisplaySize = configured.geometry
        } else {
          hooks.setStageWindowsFullDesktop(false)
          mode = .singleApp
          backend = .singleApp
          activeCaptureDisplayID = stage.id
          activeDisplaySize = stage.geometry
          hooks.applyPrivacyAndDockPolicy()
          hooks.broadcastDesktopMode(.singleApp, stage.geometry)
          return
        }
      }
    } else {
      let configured = await hooks.configureVirtualDisplay(.fullDesktop, targetGeometry)
      guard !isTearingDown else {
        abortedFullDesktopTransition = true
        return
      }
      guard let configured else {
        hooks.setStageWindowsFullDesktop(false)
        hooks.applyPrivacyAndDockPolicy()
        return
      }

      let mirrorOutcome = await hooks.mirrorPhysicalDisplays(configured.id)
      if isTearingDown {
        abortedFullDesktopTransition = true
        if case .mirrored = mirrorOutcome {
          backend = .fullDesktopVirtualMirror(displayID: configured.id)
        }
        return
      }
      switch mirrorOutcome {
      case .mirrored:
        mode = .fullDesktop
        backend = .fullDesktopVirtualMirror(displayID: configured.id)
        activeCaptureDisplayID = configured.id
        activeDisplaySize = configured.geometry

      case .headless:
        mode = .fullDesktop
        backend = .fullDesktopVirtualHeadless(displayID: configured.id)
        activeCaptureDisplayID = configured.id
        activeDisplaySize = configured.geometry

      case .failed(let reason):
        log.error("Tier 1 virtual mirror failed (\(reason, privacy: .public)); trying Tier 2 main display fallback")
        _ = await hooks.configureVirtualDisplay(.singleApp, preFullDesktopGeometry ?? stage.geometry)
        guard !isTearingDown else {
          abortedFullDesktopTransition = true
          return
        }
        if let fallback = hooks.fallbackMainDisplay() {
          let captureSize = Self.aspectPreservingCaptureSize(native: fallback.size, requested: targetGeometry)
          mode = .fullDesktop
          backend = .fullDesktopMainDisplayFallback(displayID: fallback.id)
          activeCaptureDisplayID = fallback.id
          activeDisplaySize = captureSize
        } else {
          hooks.setStageWindowsFullDesktop(false)
          mode = .singleApp
          backend = .singleApp
          activeCaptureDisplayID = stage.id
          activeDisplaySize = stage.geometry
          hooks.applyPrivacyAndDockPolicy()
          hooks.broadcastDesktopMode(.singleApp, stage.geometry)
          return
        }
      }
    }

    guard let captureID = activeCaptureDisplayID, let effectiveSize = activeDisplaySize else { return }
    // Apply pass-through PrivacyScreen & release DockHold BEFORE switching ScreenStreamer so SCShareableContent
    // excludes PinnaceHost's cover window and exposes the live Dock.
    hooks.applyPrivacyAndDockPolicy()
    hooks.updateWindowSettler(captureID, 0, nil)
    hooks.setCaptureTarget(ScreenStreamer.CaptureTarget(
      displayID: captureID,
      menuBarHeight: 0,
      geometry: effectiveSize,
      desktopMode: .fullDesktop
    ))
    hooks.broadcastDesktopMode(.fullDesktop, effectiveSize)
    hooks.broadcastControllerShowsWindow(true)
    hooks.followFocus()
  }

  private func exitFullDesktop(requestedDisplay: DisplaySize?) async {
    let stage = hooks.currentVirtualStage()
    hooks.releasePointerButtons()
    hooks.cancelWindowSettlerTarget()

    if case .fullDesktopVirtualMirror = backend {
      _ = await hooks.restoreMirror(stage?.id)
      guard !isTearingDown else { return }
    }

    let restoreSize = requestedDisplay ?? preFullDesktopGeometry ?? stage?.geometry
    preFullDesktopGeometry = nil

    let needsVirtualReconfigure: Bool = switch backend {
    case .fullDesktopMainDisplayFallback:
      restoreSize != nil && restoreSize != stage?.geometry
    case .fullDesktopVirtualMirror, .fullDesktopVirtualHeadless, .singleApp:
      true
    }
    let restoredStage: VirtualStageSnapshot? = if needsVirtualReconfigure {
      await hooks.configureVirtualDisplay(.singleApp, restoreSize)
    } else {
      stage
    }
    guard !isTearingDown else { return }
    mode = .singleApp
    backend = .singleApp
    activeCaptureDisplayID = restoredStage?.id ?? stage?.id
    activeDisplaySize = restoredStage?.geometry ?? restoreSize

    hooks.setStageWindowsFullDesktop(false)
    hooks.applyPrivacyAndDockPolicy()

    if let targetStage = restoredStage ?? stage {
      hooks.updateWindowSettler(targetStage.id, targetStage.menuBarHeight, nil)
      hooks.setCaptureTarget(ScreenStreamer.CaptureTarget(
        displayID: targetStage.id,
        menuBarHeight: targetStage.menuBarHeight,
        geometry: targetStage.geometry,
        desktopMode: .singleApp
      ))
      hooks.broadcastDesktopMode(.singleApp, targetStage.geometry)
    } else if let restoreSize {
      hooks.broadcastDesktopMode(.singleApp, restoreSize)
    }
    hooks.broadcastControllerShowsWindow(hooks.currentStageWindowID() != nil)
    hooks.followFocus()
  }

  private func performResize(to geometry: DisplaySize) async {
    switch backend {
    case .singleApp:
      guard hooks.currentVirtualStage() != nil else { return }
      hooks.cancelWindowSettlerTarget()
      hooks.onStageWillResize()
      guard let updated = await hooks.configureVirtualDisplay(.singleApp, geometry), !isTearingDown else { return }
      activeCaptureDisplayID = updated.id
      activeDisplaySize = updated.geometry
      await hooks.onStageResized()
      guard !isTearingDown else { return }
      hooks.resizeStreamers(updated.geometry)
      hooks.updateWindowSettler(updated.id, updated.menuBarHeight, hooks.currentStageWindowID())
      hooks.followFocus()

    case .fullDesktopVirtualMirror, .fullDesktopVirtualHeadless:
      guard let updated = await hooks.configureVirtualDisplay(.fullDesktop, geometry), !isTearingDown else { return }
      activeCaptureDisplayID = updated.id
      activeDisplaySize = updated.geometry
      hooks.applyPrivacyAndDockPolicy()
      hooks.resizeStreamers(updated.geometry)
      hooks.broadcastDesktopMode(.fullDesktop, updated.geometry)
      hooks.followFocus()

    case .fullDesktopMainDisplayFallback(let mainID):
      let effectiveSize = hooks.fallbackMainDisplay().map {
        Self.aspectPreservingCaptureSize(native: $0.size, requested: geometry)
      } ?? DisplayMirrorController.clampToEncoderLimit(width: geometry.width, height: geometry.height)
      let changed = activeCaptureDisplayID != mainID || activeDisplaySize != effectiveSize
      activeCaptureDisplayID = mainID
      activeDisplaySize = effectiveSize
      hooks.applyPrivacyAndDockPolicy()
      if changed {
        hooks.resizeStreamers(effectiveSize)
      }
      hooks.broadcastDesktopMode(.fullDesktop, effectiveSize)
      hooks.followFocus()
    }
  }

  static func aspectPreservingCaptureSize(native: DisplaySize, requested: DisplaySize) -> DisplaySize {
    let nativeW = Double(max(2, native.width))
    let nativeH = Double(max(2, native.height))
    let reqW = Double(max(2, requested.width))
    let reqH = Double(max(2, requested.height))
    let scale = min(1.0, reqW / nativeW, reqH / nativeH, 4096.0 / nativeW, 4096.0 / nativeH)
    return DisplaySize(
      width: max(2, Int((nativeW * scale).rounded()) & ~1),
      height: max(2, Int((nativeH * scale).rounded()) & ~1)
    )
  }
}
