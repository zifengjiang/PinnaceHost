import AppKit
import ApplicationServices
import Foundation
import IOKit.pwr_mgt
import Observation
import OSLog
import PinnaceHostKit
import PinnaceProtocol
import Synchronization
import UserNotifications

private let log = Logger.host("AppLauncher")
/// Session ends and how long giving the Mac back takes, at notice level so they're kept on disk:
/// `log show --last 1h --predicate 'category == "Session" OR category == "AppLauncher"'`.
private let sessionLog = Logger.host("Session")

private nonisolated final class RelayRouter: Sendable {
  private let server = Mutex<RelayServer?>(nil)

  func attach(_ server: RelayServer) {
    self.server.withLock { $0 = server }
  }

  func send(_ response: ControlResponse, to id: UUID) {
    let target = server.withLock { $0 }
    target?.send(response, to: id)
  }

  func send(_ blob: Blob, to id: UUID) {
    let target = server.withLock { $0 }
    target?.send(blob, to: id)
  }
}

/// Runs the relay and the sessions phones begin over it: who watches the stage and who operates the Mac, the stage
/// itself and its spare, the privacy screen, and keeping the Mac awake. What happens on the stage is `StageWindows`'s,
/// `StagePointer`'s and `FrontAppFeed`'s.
@Observable
final class HostModel {
  /// Which phones may connect; nil when this Mac's key can't be read or made.
  let trust: DeviceTrust?
  private(set) var relayPort: UInt16?
  private(set) var relayFailure: String?
  private(set) var activeSessionCount = 0
  /// Displays ColorSync keeps that aren't connected, once there are enough to make apps hang coming forward; else 0.
  private(set) var disconnectedDisplays = 0
  private let launcher = AppLauncher()
  private let privacyScreen = PrivacyScreen()
  /// Disabled by default (`DisplayMirrorController.defaultHardwareMirroringEnabled == false`) due to a macOS 27.4
  /// SkyLight (`PKGManagedMenuSpaceSetNeedsMenuBarRebuildType`) WindowServer Watchdog deadlock.
  private let mirrorController = DisplayMirrorController()
  private let pointer = StagePointer()
  private var keys = KeyInjector()
  /// The display every session shows, made at the size of the first one's phone; the operating session's phone resizes
  /// it.
  @ObservationIgnored private let stageLifecycle = HostStageLifecycle<VirtualDisplay>()
  private var stage: VirtualDisplay? { stageLifecycle.stage }
  /// Pauses active media and holds the detached muted audio tap briefly when the last session disconnects.
  @ObservationIgnored private let disconnectMediaPause = DisconnectMediaPauseController()
  /// Coordinates switching between `.singleApp` and `.fullDesktop` mode.
  @ObservationIgnored private var desktopMode: DesktopModeController!
  /// The windows shown on the stage.
  @ObservationIgnored private var windows: StageWindows!
  /// Tracks target windows on a background queue and sends `windowSettled` to subscribed connections.
  @ObservationIgnored private var windowSettler: WindowSettler!
  /// Polls the Mac pasteboard for subscribed connections and serves `fetchClipboard*` / `setClipboard*`.
  @ObservationIgnored private nonisolated let clipboardSync: ClipboardSync
  /// Streams bidirectional chunked file transfers between clients and `~/Downloads/Veil/`.
  @ObservationIgnored private nonisolated let fileTransfers: FileTransferManager
  /// Detects macOS authentication prompts and handles Face ID-delegated approvals.
  @ObservationIgnored private nonisolated let authPromptMonitor: AuthPromptMonitor
  /// Performs strictly allowlisted managed service restarts (`Orca.app` / `PinnaceHost.app`).
  @ObservationIgnored private nonisolated let managedServices: ManagedServiceController
  /// Tracks `NSCursor.currentSystem` changes and emits deduplicated `cursorShape` updates.
  @ObservationIgnored private nonisolated let cursorShapeMonitor: CursorShapeMonitor
  @ObservationIgnored private nonisolated let relayRouter = RelayRouter()
  /// The frontmost app's menu bar, Touch Bar and text input, for the phones.
  @ObservationIgnored private var frontApp: FrontAppFeed!
  /// The sessions showing `stage`, with their device's key and name.
  private var viewers: [UUID: HostStageLifecycle<VirtualDisplay>.Viewer] { stageLifecycle.viewers }
  /// The one session operating the Mac. The others watch: their input, launches, presses and unlocking are ignored, as
  /// two phones operating at once would fight over the pointer, the keys held and the window shown.
  private var controller: UUID? { stageLifecycle.controller }
  /// The display of the last session to end, kept `spareTime` for the phone to come back to, as after a dropped
  /// connection.
  private var spareDisplay: VirtualDisplay?
  private var spareRelease: Task<Void, Never>?
  /// Where the Mac's pointer was when the first session began, for it to go back to when the last one ends.
  private var pointerHome: CGPoint?
  /// Whether the screen was locked when the first session began, so it is locked again when the last one ends.
  private var relocks = false
  /// Keeps the Mac's displays awake while any phone is connected, a sleeping Mac drawing nothing to capture, and until
  /// the spare display is gone, since WindowServer puts off taking a display away while they sleep: one let go then
  /// would stay until someone woke the Mac. The privacy screen keeps them black meanwhile.
  private var displayAwake: IOPMAssertionID = 0
  /// Keeps the Mac off its input methods while any phone is connected: the phone types with its own.
  @ObservationIgnored private var keyboardLayout: KeyboardLayoutHold?
  @ObservationIgnored private var dock: DockHold?
  @ObservationIgnored private var focusWatcher: FocusWatcher?
  private var relayServer: RelayServer?
  @ObservationIgnored private var afarResponder: AfarResponder?
  /// Connecting from afar on the same iCloud account via CloudKit + silent APNs pushes; nil in builds without iCloud.
  @ObservationIgnored private(set) var cloudKitChannel: CloudKitSignalChannel?
  /// Embedded userspace Tailscale / Headscale overlay node; nil without this Mac's key.
  @ObservationIgnored private(set) var tailscale: TailscaleAccess?
  /// Connecting from afar through Cloudflare; nil without this Mac's key or a Cloudflare OAuth client in the build.
  @ObservationIgnored private(set) var remote: RemoteAccess?
  /// Optional; installed from the setup window.
  @ObservationIgnored let camera = CameraExtension()

  init() {
    trust = DeviceIdentity.load(tag: (Bundle.main.bundleIdentifier ?? "PinnaceHost") + ".identity")
      .map(DeviceTrust.init(identity:))
    let router = relayRouter
    let fileTransfers = FileTransferManager(
      sendControl: { response, sessionID in router.send(response, to: sessionID) },
      sendBlob: { blob, sessionID in router.send(blob, to: sessionID) },
      notifyReceived: { url, name in HostModel.postFileReceivedNotification(filename: name, destinationURL: url) }
    )
    self.fileTransfers = fileTransfers
    self.clipboardSync = ClipboardSync(
      send: { response, sessionID in router.send(response, to: sessionID) },
      sendBlob: { blob, sessionID in router.send(blob, to: sessionID) },
      onClipboardFilesChanged: { urls, sessions in fileTransfers.pushClipboardFiles(urls, to: sessions) }
    )
    windowSettler = WindowSettler { response, sessionID in
      router.send(response, to: sessionID)
    }
    authPromptMonitor = AuthPromptMonitor { response, sessionID in
      router.send(response, to: sessionID)
    }
    managedServices = ManagedServiceController()
    cursorShapeMonitor = CursorShapeMonitor { response, sessionID in
      router.send(response, to: sessionID)
    }
    windows = StageWindows(
      stage: { [weak self] in self?.stage },
      tellController: { [weak self] in self?.tellController($0) },
      onDisplayChanged: { [weak self] in
        self?.relayServer?.displayChanged()
        self?.frontApp.followFocus()
      },
      onPlaced: { [weak self] in self?.frontApp.followFocus() },
      onTargetPending: { [weak self] in self?.windowSettler.cancelCurrentTarget() },
      onTargetWindow: { [weak self] windowID in self?.windowSettler.watch(windowID: windowID) }
    )
    frontApp = FrontAppFeed(
      stageArea: { [weak self] in self?.activeInteractionBounds },
      hasSessions: { [weak self] in self?.viewers.isEmpty == false },
      // Every caller of these replies runs on the main actor, so the sends stay in the order they were made.
      broadcast: Reply(
        control: { [weak self] response in MainActor.assumeIsolated { self?.relayServer?.broadcast(response) } },
        blob: { [weak self] blob in MainActor.assumeIsolated { self?.relayServer?.broadcast(blob) } }
      ),
      tellController: { [weak self] in self?.tellController($0) }
    )
    desktopMode = DesktopModeController(hooks: DesktopModeController.Hooks(
      currentVirtualStage: { [weak self] in
        self?.stage.map {
          DesktopModeController.VirtualStageSnapshot(
            id: $0.id,
            geometry: $0.geometry,
            menuBarHeight: $0.menuBarHeight,
            area: $0.area,
            fullBounds: $0.fullBounds
          )
        }
      },
      configureVirtualDisplay: { [weak self] mode, geometry in
        guard let self, let stage = self.stage else { return nil }
        if stage.desktopMode != mode {
          _ = await stage.setDesktopMode(mode, geometry: geometry)
        } else if let geometry {
          await stage.resize(to: geometry)
        }
        return DesktopModeController.VirtualStageSnapshot(
          id: stage.id,
          geometry: stage.geometry,
          menuBarHeight: stage.menuBarHeight,
          area: stage.area,
          fullBounds: stage.fullBounds
        )
      },
      mirrorPhysicalDisplays: { [weak self] ontoID in
        guard let self else { return .failed("HostModel released") }
        let extraExcluded = Set([self.spareDisplay?.id].compactMap { $0 })
        return await self.mirrorController.mirrorPhysicalDisplays(onto: ontoID, excluding: extraExcluded)
      },
      restoreMirror: { [weak self] virtualID in
        guard let self else { return false }
        return await self.mirrorController.restore(relocatingVirtualDisplay: virtualID)
      },
      fallbackMainDisplay: { [weak self] in
        let excludedIDs = Set([self?.stage?.id, self?.spareDisplay?.id].compactMap { $0 })
        let mainID = CGMainDisplayID()
        let targetID: CGDirectDisplayID = if mainID != 0, !excludedIDs.contains(mainID) {
          mainID
        } else {
          DisplayMirrorController.Backend.live.onlineDisplayIDs().first { !excludedIDs.contains($0) } ?? mainID
        }
        guard targetID != 0, let size = DisplayMirrorController.clampedPixelSize(for: targetID) else { return nil }
        return (id: targetID, size: size)
      },
      restoreSingleAppWindows: { [weak self] offStage in
        _ = await self?.windows.restoreAll(offStage: offStage) ?? 0
      },
      setStageWindowsFullDesktop: { [weak self] enabled in
        self?.windows.setFullDesktopMode(enabled)
      },
      onStageWillResize: { [weak self] in
        self?.windows.stageWillResize()
      },
      onStageResized: { [weak self] in
        await self?.windows.stageResized()
      },
      currentStageWindowID: { [weak self] in
        self?.windows.currentWindowID
      },
      updateWindowSettler: { [weak self] displayID, menuBarHeight, targetWindowID in
        self?.windowSettler.setDisplay(id: displayID, menuBarHeight: menuBarHeight)
        if let targetWindowID {
          self?.windowSettler.watch(windowID: targetWindowID)
        }
      },
      cancelWindowSettlerTarget: { [weak self] in
        self?.windowSettler.cancelCurrentTarget()
      },
      applyPrivacyAndDockPolicy: { [weak self] in
        self?.applyPrivacyScreen()
      },
      setCaptureTarget: { [weak self] target in
        self?.relayServer?.setCaptureTarget(target)
      },
      resizeStreamers: { [weak self] geometry in
        self?.relayServer?.displayResized(to: geometry)
      },
      broadcastDesktopMode: { [weak self] mode, display in
        self?.relayServer?.broadcastDesktopMode(mode, display: display)
      },
      broadcastControllerShowsWindow: { [weak self] _ in
        self?.announceController()
      },
      releasePointerButtons: { [weak self] in
        self?.pointer.releaseButtons()
      },
      followFocus: { [weak self] in
        self?.frontApp.followFocus()
      }
    ))
    // Accessibility and Screen Recording are asked for in the setup window, not here.
    Task.detached(priority: .utility) { TouchBarSymbols.prepare() }
    relayFailure = trust == nil ? "无法在钥匙串中读取或创建这台 Mac 的密钥" : nil
    if let trust {
      startRelay(trust: trust)
      tailscale = TailscaleAccess { [weak self] node in
        self?.relayServer?.setTailnet(node)
      }
      let responder = AfarResponder { [weak self] agent, ufrag, pwd in
        try await self?.relayServer?.answer(agent, remoteUfrag: ufrag, remotePwd: pwd)
      }
      afarResponder = responder
      if let container = trust.containerIdentifier {
        cloudKitChannel = CloudKitSignalChannel(
          containerIdentifier: container, deviceKey: trust.identity.key, responder: responder
        )
      }
      remote = RemoteAccess(
        deviceKey: trust.identity.key,
        hasSessions: { [weak self] in (self?.activeSessionCount ?? 0) > 0 },
        responder: responder
      )
    }
    Task {
      let count = await Task.detached(priority: .utility) { VirtualDisplay.disconnectedColorSyncDisplays() }.value
      // The host's own displays account for at most 4, real ones a few more. With 4 an app coming forward right after
      // a display change hung about 1 s, with 181 about 10 s.
      guard count > 16 else { return log.notice("ColorSync keeps \(count) disconnected displays") }
      log.error("ColorSync keeps \(count) disconnected displays; apps coming forward will hang for seconds")
      disconnectedDisplays = count
    }
    // A display coming, going or changing size needs its cover to follow.
    Task {
      for await _ in NotificationCenter.default.notifications(named: NSApplication.didChangeScreenParametersNotification) {
        applyPrivacyScreen()
      }
    }
    Task {
      for await _ in DistributedNotificationCenter.default().notifications(named: ScreenLock.didLock) {
        relayServer?.broadcast(.screenLocked(user: await LocalMac.user()))
      }
    }
    Task {
      for await _ in DistributedNotificationCenter.default().notifications(named: ScreenLock.didUnlock) {
        relayServer?.broadcast(.screenUnlocked)
      }
    }
    // A cold-launched app comes forward before its menus can be read, so its finished launch is read again.
    [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification].forEach { name in
      Task {
        for await _ in NSWorkspace.shared.notificationCenter.notifications(named: name) {
          await frontApp.followFrontmostApp()
        }
      }
    }
    focusWatcher = FocusWatcher { [weak self] event in
      guard let self else { return }
      switch event {
      case .window:
        Task { await self.windows.focusChanged() }
        frontApp.scheduleTouchBarSync(delay: .milliseconds(120), capturePreview: true)
      case .title:
        frontApp.scheduleTouchBarSync(delay: .milliseconds(300), capturePreview: true)
      case .focus:
        frontApp.followFocus()
        frontApp.scheduleTouchBarSync(delay: .milliseconds(90))
      case .uiChanged:
        frontApp.scheduleTouchBarSync(delay: .milliseconds(90))
      case .text(let element):
        frontApp.textChanged(in: element)
      }
    }
    // Quitting takes the stage with it, and the windows on it would land wherever macOS puts them, the Mac left
    // unlocked and its pointer on a display gone: the sessions end as if their phones had left.
    HostAppDelegate.beforeQuit = { [weak self] in
      guard let self else { return }
      for id in Array(stageLifecycle.viewers.keys) { await endSession(id: id) }
      await stageLifecycle.waitForTeardown()
      await disconnectMediaPause.waitForIdle()
    }
  }

  /// Shows session `id` the stage, making it first, or reusing the display a session left a moment ago, and blacks the
  /// Mac's displays out. With `.control` the session operates the Mac from now on, and the one that did watches.
  func beginSession(id: UUID, options: SessionOptions, role: SessionRole, key: String) async throws -> RelayServer.SessionStart {
    guard CGPreflightScreenCaptureAccess() else { throw HostFailure.screenRecording }
    let stage: VirtualDisplay
    do {
      stage = try await stageLifecycle.beginSession(
        id: id,
        key: key,
        name: trust?.displayName(for: key, fallback: "另一台设备") ?? "另一台设备",
        onBeforeAcquireStage: { [self] in
          disconnectMediaPause.cancelForNewSession()
          spareRelease?.cancel()
          var activity: IOPMAssertionID = 0
          IOPMAssertionDeclareUserActivity("Pinnace" as CFString, kIOPMUserActiveLocal, &activity)
          if displayAwake == 0 {
            IOPMAssertionCreateWithName(
              kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
              "Pinnace" as CFString, &displayAwake
            )
          }
        },
        makeStage: { [self] in
          if let spareDisplay, spareDisplay.highDynamicRange == options.hdr {
            self.spareDisplay = nil
            await spareDisplay.resize(to: options.display)
            return spareDisplay
          }
          // A spare of the other dynamic range, the phone's HDR setting changed since, goes first.
          spareDisplay = nil
          windows.stageWillBeMade()
          return await VirtualDisplay(options.display, highDynamicRange: options.hdr)
        },
        onCancelledOrphanStage: { [self] orphan in
          keepSpare(orphan)
          applyPrivacyScreen()
        },
        onFirstViewer: { [self] in
          pointerHome = CGEvent(source: nil)?.location
          relocks = ScreenLock.isLocked
        },
        onViewerJoined: { [self] joinedStage in
          activeSessionCount = viewers.count
          let activeTarget = desktopMode.currentCaptureTarget
          windowSettler.setDisplay(
            id: activeTarget?.displayID ?? joinedStage.id,
            menuBarHeight: activeTarget?.menuBarHeight ?? joinedStage.menuBarHeight
          )
          // Told to the others now, and to this one with `sessionReady`.
          if role == .control { takeControl(for: id) }
          applyPrivacyScreen()
        }
      )
    } catch HostStageLifecycleError.stageUnavailable {
      throw HostFailure.virtualDisplay
    }
    let activeTarget = desktopMode.currentCaptureTarget
    return RelayServer.SessionStart(
      displayID: activeTarget?.displayID ?? stage.id,
      menuBarHeight: activeTarget?.menuBarHeight ?? stage.menuBarHeight,
      display: activeTarget?.geometry ?? stage.geometry,
      desktopMode: desktopMode.mode,
      highDynamicRange: stage.highDynamicRange,
      controller: controller(seenBy: id),
      showsWindow: desktopMode.mode == .fullDesktop || windows.showsWindow
    )
  }

  private var activeInteractionBounds: CGRect? {
    if desktopMode.mode == .fullDesktop, let captureID = desktopMode.activeCaptureDisplayID {
      let bounds = CGDisplayBounds(captureID)
      return bounds.width > 0 && bounds.height > 0 ? bounds : stage?.fullBounds
    }
    return stage?.area
  }

  /// Makes session `id` the one operating the Mac, and tells every session.
  private func takeControl(for id: UUID) {
    guard viewers[id] != nil, controller != id else { return }
    // Whatever the last one held would stay held, under the new one's fingers.
    pointer.releaseButtons()
    keys.releaseModifiers()
    stageLifecycle.setController(id)
    announceController()
    // The new one's keyboard follows the input focus is in.
    frontApp.followFocus()
  }

  private func announceController() {
    let shows = desktopMode.mode == .fullDesktop || windows.showsWindow
    viewers.keys.forEach { id in
      relayServer?.send(.controller(controller(seenBy: id), showsWindow: shows), to: id)
    }
  }

  private func controller(seenBy id: UUID) -> Controller {
    guard let controller else { return .nobody }
    return controller == id ? .you : .other(name: viewers[controller]?.name ?? "另一台设备")
  }

  /// Sends what only the operating session acts on: its window closing, a window coming in its place, the input focus.
  private func tellController(_ response: ControlResponse) {
    guard let controller else { return }
    relayServer?.send(response, to: controller)
  }

  func resize(session id: UUID, to geometry: DisplaySize) async {
    guard id == controller, stage != nil else { return }
    await desktopMode.resize(to: geometry)
  }

  /// Once the last session ends, gives the Mac back at once, then puts back the windows shown, and keeps the stage
  /// `spareTime` for the phone to come back to (or releases it immediately if ending from `.fullDesktop` mode).
  func endSession(id: UUID, audioHandoff: MutedAudioHandoff? = nil) async {
    var handoffConsumed = false
    defer {
      if !handoffConsumed {
        audioHandoff?.stop()
      }
    }
    windowSettler.unsubscribe(session: id)
    clipboardSync.unsubscribe(session: id)
    authPromptMonitor.unsubscribe(session: id)
    cursorShapeMonitor.unsubscribe(session: id)
    fileTransfers.sessionEnded(sessionID: id)
    await stageLifecycle.endSession(
      id: id,
      onViewerRemoved: { [self] wasController in
        activeSessionCount = viewers.count
        if viewers.isEmpty && stageLifecycle.startingSessions.isEmpty, let audioHandoff {
          handoffConsumed = true
          disconnectMediaPause.beginPauseAndMuteHold(handoff: audioHandoff)
        } else if let audioHandoff {
          handoffConsumed = true
          audioHandoff.stop()
        }
        if wasController {
          // A phone gone mid-drag or with a modifier down would leave it held, and the Mac's own clicks and typing with it.
          pointer.releaseButtons()
          keys.releaseModifiers()
          announceController()
        }
      },
      teardownLastSession: { [self] stage in
        let start = ContinuousClock.now
        let stageBounds = CGDisplayBounds(stage.id)
        // Before the cover comes off, so the Mac a phone unlocked is never left open at the desk.
        if relocks, !ScreenLock.isLocked { ScreenLock.lock() }
        windowSettler.sessionEnded()
        windows.stageClosed()
        let toreDownFullDesktop = await desktopMode.teardownOnLastSessionEnd()
        let wasFullDesktop = toreDownFullDesktop || stage.desktopMode == .fullDesktop
        stageLifecycle.clearStage()
        if wasFullDesktop {
          // Do not keep a full-desktop virtual display around as a spare after disconnect so no orphan screen remains.
          spareDisplay = nil
          releaseDisplayAwakeAfterTeardown()
        } else {
          keepSpare(stage)
        }
        // Before the window goes back, which takes seconds: the cover takes every click and the pointer stays hidden.
        applyPrivacyScreen()
        // Left on the stage, kept as the spare, the pointer would keep the Mac's attention on a display nobody sees: the
        // menu bar, the Dock and the windows of apps brought up next would go there. A posted move, unlike a warp, also
        // moves that attention.
        if let pointerHome, let location = CGEvent(source: nil)?.location, stageBounds.contains(location) {
          pointer.move(to: pointerHome)
        }
        pointerHome = nil
        sessionLog.notice("Session \(id.uuidString, privacy: .public) ended; Mac uncovered in \(ContinuousClock.now - start, privacy: .public)")
        let restored = await windows.restoreAll(offStage: stageBounds)
        guard restored > 0 else { return }
        sessionLog.notice("Session \(id.uuidString, privacy: .public) \(restored) windows restored in \(ContinuousClock.now - start, privacy: .public)")
      }
    )
  }

  /// Releases `displayAwake` after a brief settle window so WindowServer tears down the released virtual display
  /// before physical displays can sleep.
  private func releaseDisplayAwakeAfterTeardown() {
    spareRelease?.cancel()
    spareRelease = Task {
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled, viewers.isEmpty, spareDisplay == nil else { return }
      if displayAwake != 0 {
        IOPMAssertionRelease(displayAwake)
        displayAwake = 0
      }
    }
  }

  /// Keeps `display` `spareTime` for the phone to come back to, then lets the displays sleep if no session is left.
  private func keepSpare(_ display: VirtualDisplay) {
    // A spare from an earlier session goes now, while the displays are still kept awake.
    spareDisplay = display
    spareRelease?.cancel()
    spareRelease = Task {
      try? await Task.sleep(for: Self.spareTime)
      guard !Task.isCancelled else { return }
      spareDisplay = nil
      guard viewers.isEmpty else { return }
      IOPMAssertionRelease(displayAwake)
      displayAwake = 0
    }
  }

  private static let spareTime = Duration.seconds(5)

  /// Covers the Mac's own displays, the pointer clear over them (or pass-through in `.fullDesktop`), while any session runs.
  private func applyPrivacyScreen() {
    guard !viewers.isEmpty else {
      privacyScreen.uncover()
      keyboardLayout?.release()
      keyboardLayout = nil
      dock?.release()
      dock = nil
      return
    }
    let policy = desktopMode.privacyScreenPolicy(virtualDisplayID: stage?.id, spareDisplayID: spareDisplay?.id)
    privacyScreen.cover(keeping: policy.kept, passThrough: policy.passThrough)
    if keyboardLayout == nil { keyboardLayout = KeyboardLayoutHold() }
    if policy.holdDock {
      if dock == nil { dock = DockHold() }
    } else {
      dock?.release()
      dock = nil
    }
  }

  /// Answers the phone's requests once its session is ready.
  func handleControl(_ request: ControlRequest, from id: UUID, reply: Reply) async {
    switch request {
    // A Dock menu shows on the Mac as it is read, so only the operating phone opens one.
    case .leaveTextInput, .openApp, .showWindow, .closeWindow, .pressMenuItem, .pressTouchBarItem, .setTouchBarValue,
      .unlock, .fetchDockMenu, .pressDockMenuItem, .authPromptRespond, .restartManagedService, .setDesktopMode:
      guard id == controller else { return }
    case .takeControl:
      return takeControl(for: id)
    case .subscribeWindowSettled:
      return windowSettler.subscribe(session: id)
    case .subscribeClipboard:
      return clipboardSync.subscribe(session: id)
    case .fetchClipboard:
      return reply(.clipboard(text: clipboardSync.currentText()))
    case .setClipboard(let text):
      return clipboardSync.write(text: text)
    case .subscribeClipboardImage:
      return clipboardSync.subscribeImage(session: id)
    case .fetchClipboardImage:
      if let (info, data) = clipboardSync.currentImage() {
        reply(.clipboardImage(image: info))
        reply.blob(.clipboardImage(id: info.id, data: data))
      } else {
        reply(.clipboardImage(image: nil))
      }
      return
    case .fetchHostFiles:
      return fileTransfers.fetchHostFiles(for: id)
    case .requestHostFile(let fileID):
      return fileTransfers.requestHostFile(id: fileID, for: id)
    case .subscribeHostFiles:
      return clipboardSync.subscribeFiles(session: id)
    case .subscribeAuthPrompts:
      return authPromptMonitor.subscribe(session: id)
    case .subscribeCursorShape:
      return cursorShapeMonitor.subscribe(session: id)
    default:
      break
    }
    switch request {
    case .fetchLauncher(let cachedIcons):
      let start = ContinuousClock.now
      let contents = await launcher.contents()
      reply(.launcher(contents: contents))
      log.notice("Launcher listed \(contents.windows.count) windows, \(contents.apps.count) apps in \(ContinuousClock.now - start, privacy: .public)")
      // The icons, in the launcher's order from the top: the windows' apps, the Dock, the grid. The window previews,
      // slower to capture and larger, come after, and each window shows its app's icon until its own arrives.
      var seen = Set(cachedIcons)
      let paths = contents.windows.compactMap(\.appPath) + contents.dock.map(\.path) + contents.apps.map(\.path)
      let missing = paths.filter { seen.insert($0).inserted }
      await launcher.icons(missing) { reply.blob(.appIcon(path: $0, png: $1)) }
      log.notice("Launcher sent \(missing.count) icons by \(ContinuousClock.now - start, privacy: .public)")
      await launcher.thumbnails(contents.windows.map(\.id)) { reply.blob(.windowThumbnail(id: $0, jpeg: $1)) }
      log.notice("Launcher sent window previews by \(ContinuousClock.now - start, privacy: .public)")
    case .leaveTextInput:
      await frontApp.leaveTextInput()
    case .openApp(let path):
      await windows.open(appAt: path, reply: reply.control)
    case .showWindow(let windowID, let processIdentifier):
      await windows.show(window: windowID, of: processIdentifier, reply: reply.control)
    case .closeWindow(let windowID, let processIdentifier):
      do throws(LaunchError) {
        guard try await launcher.close(window: windowID, of: processIdentifier) else {
          return reply(.closeFailed(message: "App 没有关闭这个窗口，可能在等你确认是否存储"))
        }
        reply(.launcher(contents: await launcher.contents()))
      } catch {
        reply(.closeFailed(message: error.description))
      }
    case .unlock(let password):
      // Checked first, so a wrong password is never typed and the lock screen doesn't shake at the Mac, and only as
      // often as a new phone's is.
      guard let key = viewers[id]?.key, let isRight = await trust?.unlockPassword(password, isRightFrom: key) else {
        return reply(.unlockFailed(reason: .tooManyAttempts))
      }
      guard isRight else { return reply(.unlockFailed(reason: .wrongPassword)) }
      // Typed, the screen's own unlock goes out to every phone as `screenUnlocked`, however long the Mac takes. Only one
      // that wasn't locked any more is answered here, which no notification would tell.
      guard await ScreenLock.unlock(typing: password) else { return }
      reply(.screenUnlocked)
    case .fetchDockMenu(let path):
      do throws(MenuBarError) {
        reply(.dockMenu(path: path, items: try await DockMenuReader().items(ofAppAt: path)))
      } catch {
        reply(.menuFailed(message: error.description))
      }
    case .pressDockMenuItem(let path, let item):
      await windows.pressDockMenuItem(item, ofAppAt: path, reply: reply.control)
    case .fetchTouchBar:
      await frontApp.fetchTouchBar(reply: reply)
    case .pressTouchBarItem(let processIdentifier, let path):
      await frontApp.pressTouchBarItem(at: path, in: processIdentifier, reply: reply)
    case .setTouchBarValue(let processIdentifier, let path, let value):
      await frontApp.setTouchBarValue(value, at: path, in: processIdentifier, reply: reply)
    case .authPromptRespond(let promptID, let approved, let password):
      await authPromptMonitor.respond(id: promptID, approved: approved, password: password, reply: reply.control)
    case .restartManagedService(let service):
      await managedServices.restart(service, reply: reply.control)
    case .setDesktopMode(let mode, let display):
      await desktopMode.setMode(mode, display: display)
    default:
      guard let response = await frontApp.menuResponse(to: request) else { return }
      reply(response)
    }
  }

  /// Applies the phone's input to the Mac, from the phone operating it only.
  func handleInput(_ input: RelayInput, from id: UUID) {
    guard id == controller else { return }
    let avoidedButtons = desktopMode.mode == .fullDesktop ? [] : windows.titleBarButtons
    switch input {
    case .event(.pointer(let x, let y, let buttons)):
      guard let area = activeInteractionBounds else { return }
      pointer.move(x: x, y: y, buttons: buttons, in: area, avoiding: avoidedButtons)
      cursorShapeMonitor.pointerDidMove()
    case .event(.stylus(let x, let y, let pressure, let tiltX, let tiltY, let buttons, let phase)):
      guard let area = activeInteractionBounds else { return }
      pointer.stylus(
        x: x, y: y, pressure: pressure, tiltX: tiltX, tiltY: tiltY,
        buttons: buttons, phase: phase, in: area, avoiding: avoidedButtons
      )
      cursorShapeMonitor.pointerDidMove()
    case .event(.scroll(let x, let y, let dx, let dy, let phase)):
      guard let area = activeInteractionBounds else { return }
      pointer.scroll(
        x: x, y: y, dx: dx, dy: dy, phase: phase,
        in: area, currentArea: { [weak self] in self?.activeInteractionBounds }
      )
    case .event(.magnify(let x, let y, let amount, let phase)):
      guard let area = activeInteractionBounds else { return }
      pointer.magnify(x: x, y: y, amount: amount, phase: phase, in: area)
    case .event(.key(let keysym, let down)):
      keys.key(keysym, down: down)
    case .text(let text):
      keys.type(text)
    }
  }

  private nonisolated func handleTransferControl(_ request: ControlRequest, from id: UUID) {
    switch request {
    case .setClipboardImage(let image):
      clipboardSync.prepareIncomingImage(image, from: id)
    case .fileTransferStart(let file):
      fileTransfers.startUpload(file, from: id)
    case .fileTransferFinish(let transferID, let sha256):
      fileTransfers.finishUpload(id: transferID, sha256: sha256, from: id)
    case .fileTransferCancel(let transferID):
      fileTransfers.cancel(id: transferID, from: id)
    default:
      break
    }
  }

  private nonisolated func handleIncomingBlob(_ blob: Blob, from id: UUID) {
    switch blob {
    case .clipboardImage(let imageID, let data):
      clipboardSync.receiveImageBlob(id: imageID, data: data, from: id)
    case .fileChunk(let transferID, let chunkIndex, let data):
      fileTransfers.receiveChunk(transferID: transferID, chunkIndex: chunkIndex, data: data, from: id)
    case .appIcon, .windowThumbnail, .preview, .touchBarPreview:
      break
    }
  }

  private nonisolated static func postFileReceivedNotification(filename: String, destinationURL: URL) {
    guard Bundle.main.bundleURL.pathExtension == "app" else { return }
    let center = UNUserNotificationCenter.current()
    Task {
      let settings = await center.notificationSettings()
      if settings.authorizationStatus == .notDetermined {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
      }
      let content = UNMutableNotificationContent()
      content.title = "已收到来自手机的文件"
      content.body = "\(filename) 已保存到 \(destinationURL.deletingLastPathComponent().lastPathComponent)"
      content.sound = .default
      let request = UNNotificationRequest(
        identifier: "veil.file.\(UUID().uuidString)",
        content: content,
        trigger: nil
      )
      try? await center.add(request)
    }
  }

  private func startRelay(trust: DeviceTrust) {
    // A relay that can't start says why through onStateChange.
    let server = RelayServer(
      trust: trust,
      capabilities: { [weak self] key in
        // A device coming back, as after a dropped connection, takes over from itself without being asked.
        let operating = self?.controller.flatMap { self?.viewers[$0] }
        return HostInfo(
          computerName: LocalMac.name, platform: .macos,
          features: HostFeature.baselineV1,
          controller: operating?.key == key ? nil : operating?.name,
          locked: ScreenLock.isLocked ? await LocalMac.user() : nil
        )
      },
      extendedFeatures: [
        .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard,
        .stylusPressure, .authApproval, .processRecovery, .cursorShape, .fullDesktop, .highFidelityAudio,
      ],
      onBeginSession: { [weak self] id, options, role, key in
        guard let self else { throw CancellationError() }
        return try await self.beginSession(id: id, options: options, role: role, key: key)
      },
      onResize: { [weak self] id, geometry in await self?.resize(session: id, to: geometry) },
      onEndSession: { [weak self] id, audioHandoff in
        guard let self else {
          audioHandoff?.stop()
          return
        }
        await self.endSession(id: id, audioHandoff: audioHandoff)
      },
      onInput: { [weak self] id, input in self?.handleInput(input, from: id) },
      onControl: { [weak self] id, request, reply in await self?.handleControl(request, from: id, reply: reply) },
      onTransferControl: { [weak self] id, request in self?.handleTransferControl(request, from: id) },
      onBlob: { [weak self] id, blob in self?.handleIncomingBlob(blob, from: id) },
      onStateChange: { [weak self] port, failure in
        self?.relayPort = port
        self?.relayFailure = failure
      }
    )
    relayRouter.attach(server)
    relayServer = server
    server.start()
  }
}

enum HostFailure: Error, CustomStringConvertible {
  case screenRecording
  case virtualDisplay

  var description: String {
    switch self {
    case .screenRecording: "需要录屏权限：在 Mac 的「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host"
    case .virtualDisplay: "无法为 iPhone 创建虚拟显示器"
    }
  }
}
