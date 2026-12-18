import AppKit
import ApplicationServices
import OSLog
import PinnaceProtocol

/// Steps of opening, showing and restoring windows are timed at notice level, so they're kept on disk:
/// `log show --last 10m --predicate 'category == "AppLauncher"'`.
private let log = Logger.host("AppLauncher")

/// Lists the Mac's windows and apps for the phone's launcher, and puts the chosen one filling the area of the phone's
/// virtual display.
///
/// Windows are moved with the Accessibility API, whose calls are synchronous IPC to the owning app, so every call runs
/// off the caller's actor.
public struct AppLauncher: Sendable {
  public init() {}

  /// Where a window goes: the usable part of the phone's display, in global coordinates, top-left origin, as
  /// `CGDisplayBounds` gives them, once the display is made ready for the window with the ID passed, 0 for none.
  public typealias WindowArea = @MainActor @Sendable (CGWindowID) async -> CGRect

  /// Opens the app at `path` and puts its front window filling the area `room` gives for it.
  @concurrent
  public func open(appAt path: String, in room: WindowArea) async throws(LaunchError) -> WindowPlacement {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Open \(path, privacy: .public): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    let wasRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.path == path }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    // Only events about every window come, as none is watched. A running app reopened brings back its windows, or opens
    // one, within 0.4 s as logged, so 2 s is all one that does neither is waited for, as Parallels Desktop with its
    // virtual machine suspended.
    let wait: Double = wasRunning ? 2 : 30
    let events = WindowServer.events(for: wait)
    let processIdentifier: pid_t
    do {
      processIdentifier = try await NSWorkspace.shared.openApplication(at: URL(filePath: path), configuration: configuration)
        .processIdentifier
    } catch {
      throw .openFailed(error.localizedDescription)
    }
    step(wasRunning ? "reopened" : "launched")
    let app = AXUIElementCreateApplication(processIdentifier)
    // An app without a Dock icon, as one in the status bar or in the background, opens no window by being opened, so
    // only one it already has open is shown.
    let hasDockIcon = NSRunningApplication(processIdentifier: processIdentifier)?.activationPolicy == .regular
    // A cold launch can take many seconds before its first window, and a running app without windows opens one when
    // reopened. Accessibility lists the window by the time the window server puts it on a Space, so it is looked for
    // then, or when a Space changes, as reopening an app on another Space does, or when the app itself says a window
    // came forward.
    let found = hasDockIcon
      ? await check({ app.standardWindow }, on: events.merged(withWindowNotificationsOf: processIdentifier))
      : app.standardWindow
    guard let window = found else {
      let why = hasDockIcon ? "in \(Int(wait)) s" : "having no Dock icon"
      log.error("\(path, privacy: .public) showed no standard window, \(why, privacy: .public); AX lists \(app.windows.count) windows")
      throw .noWindow
    }
    step("standard window found")
    return try await place(window, of: app, processIdentifier: processIdentifier, in: room, step: step)
  }

  /// Opens or activates the app at `path` in place without moving or resizing any windows (used in `.fullDesktop` mode).
  @concurrent
  public func launchWithoutPlacing(appAt path: String) async throws(LaunchError) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    do {
      _ = try await NSWorkspace.shared.openApplication(at: URL(filePath: path), configuration: configuration)
    } catch {
      throw .openFailed(error.localizedDescription)
    }
  }

  /// Raises and focuses window `id` of `processIdentifier` in place without moving or resizing it (used in `.fullDesktop` mode).
  @concurrent
  public func focusWithoutPlacing(window id: UInt32, of processIdentifier: pid_t) async throws(LaunchError) {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let app = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let find = { app.windows.first { $0.windowID == id } }
    let events = WindowServer.events(watching: [id], for: 2)
    guard let current = app.answeringWindows else {
      throw .notResponding(AXError.cannotComplete.rawValue)
    }
    if !current.contains(where: { $0.windowID == id }) {
      app.set(kAXFrontmostAttribute, true as CFBoolean)
    }
    guard let window = await check(find, on: events) else {
      throw missingWindow(id, of: app, processIdentifier: processIdentifier)
    }
    if window.value(kAXMinimizedAttribute) as? Bool == true {
      window.set(kAXMinimizedAttribute, false as CFBoolean)
    }
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    app.set(kAXFrontmostAttribute, true as CFBoolean)
  }

  /// Puts window `id` of `processIdentifier` filling the area `room` gives for it, like `open(appAt:in:)`.
  @concurrent
  public func show(
    window id: UInt32, of processIdentifier: pid_t, in room: WindowArea
  ) async throws(LaunchError) -> WindowPlacement {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let app = AXUIElementCreateApplication(processIdentifier)
    // A hung app is given up on after 1 s, as the window it would show isn't going to come any sooner.
    AXUIElementSetMessagingTimeout(app, 1)
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Show window \(id): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    let find = { app.windows.first { $0.windowID == id } }
    let events = WindowServer.events(watching: [id], for: 2)
    guard let current = app.answeringWindows else {
      step("app didn't answer")
      throw .notResponding(AXError.cannotComplete.rawValue)
    }
    let listed = current.contains { $0.windowID == id }
    // AX lists only the windows on each display's current Space; bringing the app forward switches to its Space.
    if !listed { app.set(kAXFrontmostAttribute, true as CFBoolean) }
    guard let window = await check(find, on: events) else {
      throw missingWindow(id, of: app, processIdentifier: processIdentifier)
    }
    step(listed ? "window found" : "window found after bringing its app forward")
    return try await place(window, of: app, processIdentifier: processIdentifier, in: room, step: step)
  }

  /// Presses the close button of window `id` of `processIdentifier`, and returns whether the window server saw it
  /// close within 2 s: an app may ask first whether to save, and the window stays open meanwhile.
  @concurrent
  public func close(window id: UInt32, of processIdentifier: pid_t) async throws(LaunchError) -> Bool {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let app = AXUIElementCreateApplication(processIdentifier)
    // A hung app is given up on after 1 s, like `show`.
    AXUIElementSetMessagingTimeout(app, 1)
    guard let current = app.answeringWindows else { throw .notResponding(AXError.cannotComplete.rawValue) }
    guard let window = current.first(where: { $0.windowID == id }) else {
      throw missingWindow(id, of: app, processIdentifier: processIdentifier)
    }
    guard let button = window.element(kAXCloseButtonAttribute) else { throw .cannotClose }
    let events = WindowServer.events(watching: [id], for: 2)
    let pressed = AXUIElementPerformAction(button, kAXPressAction as CFString)
    guard pressed == .success else { throw .notResponding(pressed.rawValue) }
    for await event in events where event == .closed(id) {
      return true
    }
    return false
  }

  /// Logs what the window server and Accessibility know of window `id`, which Accessibility didn't list, and tells
  /// a window that is gone from one Accessibility can't reach. See them with
  /// `log show --last 10m --predicate 'category == "AppLauncher"'`.
  private func missingWindow(_ id: UInt32, of app: AXUIElement, processIdentifier: pid_t) -> LaunchError {
    let info = WindowServer.info(of: id)
    var raw: CFTypeRef?
    let axError = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
    let listed = (raw as? [AXUIElement] ?? []).compactMap(\.windowID)
    let running = NSRunningApplication(processIdentifier: processIdentifier)
    log.error("""
      Window \(id) of \(running?.bundleIdentifier ?? "pid \(processIdentifier)", privacy: .public) not in AX: \
      window server has it \(info != nil), on screen \(info?[kCGWindowIsOnscreen as String] as? Bool ?? false), \
      layer \(info?[kCGWindowLayer as String] as? Int ?? -1), \
      bounds \(String(describing: info?[kCGWindowBounds as String]), privacy: .public); \
      app running \(running != nil), hidden \(running?.isHidden ?? false), frontmost \(running?.isActive ?? false); \
      AX windows error \(axError.rawValue), listed \(listed.map(String.init).joined(separator: ","), privacy: .public)
      """)
    guard info != nil, running != nil else { return .windowNotFound }
    guard axError == .success else { return .notResponding(axError.rawValue) }
    return .windowUnreachable
  }

  /// The window with keyboard focus in an app.
  public struct FocusedWindow: Sendable {
    public enum Kind: Sendable {
      case standard, auxiliary, ignored
    }

    public let id: CGWindowID
    public let kind: Kind
    public let frame: CGRect?
  }

  /// The focused window of `processIdentifier`. The system-wide element's focused application fails while some apps,
  /// such as Microsoft Word, are in front, so the app is asked directly.
  @concurrent
  public func focusedWindow(of processIdentifier: pid_t) async -> FocusedWindow? {
    let app = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    guard let window = app.element(kAXFocusedWindowAttribute), let id = window.windowID else { return nil }
    let role = window.value(kAXRoleAttribute) as? String
    let subrole = window.value(kAXSubroleAttribute) as? String ?? ""
    let identifier = window.value(kAXIdentifierAttribute) as? String
    // Modeless open/save panels (`NSOpenPanel.begin`) report `AXStandardWindow`, though they are transient dialogs.
    let isDialogPanel = window.value(kAXModalAttribute) as? Bool == true
      || identifier == "open-panel" || identifier == "save-panel"
      || (window.element(kAXCancelButtonAttribute) != nil && window.element(kAXFullScreenButtonAttribute) == nil)
    let kind: FocusedWindow.Kind = if role == kAXSheetRole || subrole.isEmpty || subrole == "AXSheet" || subrole == kAXUnknownSubrole {
      .ignored
    } else if subrole == kAXStandardWindowSubrole, !isDialogPanel {
      .standard
    } else {
      .auxiliary
    }
    return FocusedWindow(id: id, kind: kind, frame: window.frame)
  }

  /// Moves an off-stage or oversized auxiliary panel (such as Quick Look or an open dialog) into `area`, shrinking it
  /// only when it exceeds `area`, and re-applying once if an opening animation pulls it back.
  @concurrent
  public func fitAuxiliary(window id: CGWindowID, of processIdentifier: pid_t, in area: CGRect) async {
    let app = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let candidates = [app.element(kAXFocusedWindowAttribute)].compactMap { $0 } + app.windows
    guard let window = candidates.first(where: { $0.windowID == id }) else { return }
    let sizable = window.isSettable(kAXSizeAttribute) == true
    let place = {
      guard let current = window.frame, current.width > 0, current.height > 0 else { return }
      let size = sizable
        ? CGSize(width: min(current.width, area.width), height: min(current.height, area.height))
        : current.size
      let target = CGRect(origin: self.origin(of: size, centeredIn: area), size: size)
      if sizable, size != current.size {
        window.setFrame(target)
      } else {
        var point = target.origin
        if let position = AXValueCreate(.cgPoint, &point) { window.set(kAXPositionAttribute, position) }
      }
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }
    place()
    try? await Task.sleep(for: .milliseconds(250))
    if window.frame.map({ !area.insetBy(dx: -2, dy: -2).contains($0) }) == true { place() }
  }

  /// Puts a window back where it was before `open` or `show` moved it: at `frame`, then full screen or minimized again.
  @concurrent
  public func restore(_ placement: WindowPlacement, to frame: CGRect?) async {
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Restore window \(placement.windowID): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    let app = AXUIElementCreateApplication(placement.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let find = { app.windows.first { $0.windowID == placement.windowID } }
    let events = WindowServer.events(watching: [placement.windowID], for: 2)
    // A hung app's window stays where it is, and the next window to come over doesn't wait on it.
    guard let current = app.answeringWindows else { return step("app didn't answer, window left as it is") }
    // As in `show`: a window on a Space that isn't current is listed only once its app is brought forward.
    if !current.contains(where: { $0.windowID == placement.windowID }) { app.set(kAXFrontmostAttribute, true as CFBoolean) }
    guard let window = await check(find, on: events) else {
      let why = missingWindow(placement.windowID, of: app, processIdentifier: placement.processIdentifier)
      return step("window not found, \(why.description)")
    }
    step("window found")
    // Put in full screen from the phone, it can't move until it has left.
    if window.value(fullScreenAttribute) as? Bool == true {
      guard await window.setFullScreen(false) else {
        return step("full screen exit didn't settle in 3 s, window left as it is")
      }
      step("left full screen")
    }
    guard let frame else { return step("done, no frame to restore") }
    let tries = await window.setFrame(frame) { window.frame == frame }
    // Whether the app took the frame and the window server didn't follow, or the app kept the window where it was.
    step(tries.map { "frame \(frame) set \($0) times" } ?? """
      frame \(frame) set 6 times, doesn't match: AX has \(String(describing: window.frame)), window server has \
      \(String(describing: WindowServer.frame(of: placement.windowID))), position settable \
      \(String(describing: window.isSettable(kAXPositionAttribute))), size settable \
      \(String(describing: window.isSettable(kAXSizeAttribute))), app active \
      \(NSRunningApplication(processIdentifier: placement.processIdentifier)?.isActive ?? false)
      """)
    if placement.wasMinimized { window.set(kAXMinimizedAttribute, true as CFBoolean) }
    if placement.wasFullScreen { window.set(fullScreenAttribute, true as CFBoolean) }
    step("done")
  }

  /// Moves the window into `area`, filling it, and brings it forward. It doesn't go full screen: with the Mac's
  /// displays sharing their Spaces, full screen switches the Space of every display, the covered ones too, with an
  /// animation of about a second on the way in and again on the way out. Each step is passed to `step` to be logged
  /// with the time since the launch began.
  private func place(
    _ window: AXUIElement, of app: AXUIElement, processIdentifier: pid_t, in room: WindowArea, step: (String) -> Void
  ) async throws(LaunchError) -> WindowPlacement {
    // Windows without an ID can't be found again, so 0 leaves them where they end up.
    let windowID = window.windowID ?? 0
    // Asked before the window moves, so the display is already the size it needs when it arrives.
    let area = await room(windowID)
    let isInArea = { window.frame.map { area.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false }
    let wasFullScreen = window.value(fullScreenAttribute) as? Bool == true
    let wasMinimized = window.value(kAXMinimizedAttribute) as? Bool == true

    // Already on the phone's display, full screen or shown earlier in the session: it only comes forward. The session's
    // first placement of it is kept.
    if isInArea(), !wasMinimized {
      if !wasFullScreen { await fill(window, in: area, step: step) }
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      app.set(kAXFrontmostAttribute, true as CFBoolean)
      step("window \(windowID) already here, raised")
      return WindowPlacement(
        processIdentifier: processIdentifier, windowID: windowID, frame: wasFullScreen ? nil : window.frame,
        wasFullScreen: false, wasMinimized: false
      )
    }

    if wasMinimized {
      let events = WindowServer.events(watching: [windowID], for: 1)
      window.set(kAXMinimizedAttribute, false as CFBoolean)
      let restored = await check({ window.value(kAXMinimizedAttribute) as? Bool == false ? true : nil }, on: events) {
        $0 == .orderedIn(windowID)
      }
      step(restored != nil ? "unminimized" : "still minimized after 1 s")
    }
    // A full-screen window can't move: it leaves its Space first.
    if wasFullScreen {
      step(await window.setFullScreen(false) ? "left full screen" : "full screen exit didn't settle in 3 s")
    }
    let placement = WindowPlacement(
      processIdentifier: processIdentifier, windowID: windowID, frame: window.frame, wasFullScreen: wasFullScreen,
      wasMinimized: wasMinimized
    )

    // Size, position, then size again: a window larger than its old display is clamped on the way over.
    guard await window.setFrame(area, until: isInArea) != nil else {
      log.error("""
        Window \(windowID) of pid \(processIdentifier) didn't move into \(String(describing: area), privacy: .public): \
        at \(String(describing: window.frame), privacy: .public), position settable \
        \(String(describing: window.isSettable(kAXPositionAttribute))), size settable \
        \(String(describing: window.isSettable(kAXSizeAttribute)))
        """)
      throw .cannotMove
    }
    step("window \(windowID) moved to the phone's display")
    // Sized again once there: a size set while it was still on its old display was clamped to that display.
    await fill(window, in: area, step: step)
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    app.set(kAXFrontmostAttribute, true as CFBoolean)
    step("raised")
    return placement
  }

  /// Makes the window `placement` put on the phone's display fill `area` again, as the display changed size under it
  /// (`resized`) or its app laid it out again, and returns the size its app kept when it answered and refused `area`.
  @concurrent
  @discardableResult
  public func fill(_ placement: WindowPlacement, in area: CGRect, resized: Bool = false) async -> CGSize? {
    guard resized ? !matches(placement.windowID, area) : !isPlaced(placement.windowID, in: area) else { return nil }
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Fill window \(placement.windowID): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    guard let window = await answeringWindow(placement, step: step) else { return nil }
    return await fill(window, in: area, step: step)
  }

  /// Where the minimize, zoom and full-screen buttons of the window `placement` put on the phone's display are, from the
  /// window's top-left corner; nil when its app didn't answer.
  @concurrent
  public func titleBarButtons(of placement: WindowPlacement) async -> [CGRect]? {
    let step = { (name: String) in log.notice("Title bar buttons of window \(placement.windowID): \(name, privacy: .public)") }
    guard let window = await answeringWindow(placement, step: step), let origin = window.frame?.origin else { return nil }
    let buttons = [kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, kAXFullScreenButtonAttribute].compactMap { name -> CGRect? in
      guard let raw = window.value(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
      return (raw as! AXUIElement).frame?.offsetBy(dx: -origin.x, dy: -origin.y)
    }
    step("\(buttons.count) found")
    return buttons
  }

  /// The window `placement` put on the phone's display, from its app once it answers. Right after its window first comes
  /// to the phone's display an app is often too busy to answer for seconds, as it lays the window out again for a display
  /// with twice the pixels per point, so it is asked again for up to 10 s. Nil when it never answered or doesn't list the
  /// window.
  private func answeringWindow(_ placement: WindowPlacement, step: (String) -> Void) async -> AXUIElement? {
    let app = AXUIElementCreateApplication(placement.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let start = ContinuousClock.now
    var windows = app.answeringWindows
    // No event tells an app answering again; each ask waits out the 1 s timeout while it doesn't.
    while windows == nil, ContinuousClock.now - start < .seconds(10) {
      try? await Task.sleep(for: .milliseconds(100))
      windows = app.answeringWindows
    }
    guard let windows else {
      step("app didn't answer in 10 s")
      return nil
    }
    guard let window = windows.first(where: { $0.windowID == placement.windowID }) else {
      step("not listed by its app")
      return nil
    }
    return window
  }

  /// Sizes `window`, already on the phone's display, until it matches `area`, as the window server shows it. Accessibility
  /// reports the frame asked for at once, while Chromium and Electron apps such as magpie apply it a moment later, if at
  /// all. Returns the size its app kept when it answered and refused `area`: centered when smaller, or from the top-left
  /// corner when larger so the display can make room.
  @discardableResult
  private func fill(_ window: AXUIElement, in area: CGRect, step: (String) -> Void) async -> CGSize? {
    guard let id = window.windowID, !matches(id, area) else { return nil }
    // A fixed-size window, such as a settings window, would never take the size. Only a refusal says so: an app too busy
    // to answer leaves it unknown, and it is still asked.
    let sizable = window.isSettable(kAXSizeAttribute)
    if sizable != false, let tries = await window.setFrame(area, until: { self.matches(id, area) }) {
      step("window \(id) filled the display, frame set \(tries) times")
      return nil
    }
    // Its app keeps its own size, as for a settings window, Photo Booth's keeping its aspect ratio or Parallels Desktop's
    // Control Center its height. An app that never answered may still take the size once it does, so its window is left
    // to be filled again.
    guard (sizable ?? window.isSettable(kAXSizeAttribute)) != nil, let size = WindowServer.frame(of: id)?.size else {
      step("window \(id) at \(String(describing: WindowServer.frame(of: id))) after 6 sets, wanted \(area)")
      return nil
    }
    let frame = CGRect(origin: origin(of: size, centeredIn: area), size: size)
    let tries = await window.setFrame(frame) { self.isAt(id, frame.origin) }
    step(tries.map { "window \(id) keeps its size \(size), placed in \($0) sets" }
      ?? "window \(id) at \(String(describing: WindowServer.frame(of: id))) after 6 sets, wanted \(frame)")
    return size
  }

  /// Whether window `id` already fits inside `area` where `fill` puts it: filling `area`, or kept smaller by its app and
  /// centered in it.
  private func isPlaced(_ id: CGWindowID, in area: CGRect) -> Bool {
    WindowServer.frame(of: id).map {
      $0.width <= area.width + 1 && $0.height <= area.height + 1
        && isAt($0.origin, origin(of: $0.size, centeredIn: area))
    } ?? false
  }

  /// Where a window of `size` goes in `area`: centered along each side it is shorter than, and from the area's start along
  /// each it isn't, the display making room for the rest.
  private func origin(of size: CGSize, centeredIn area: CGRect) -> CGPoint {
    CGPoint(
      x: size.width < area.width - 1 ? (area.midX - size.width / 2).rounded() : area.minX,
      y: size.height < area.height - 1 ? (area.midY - size.height / 2).rounded() : area.minY
    )
  }

  /// Whether window `id` fills `area` from its top-left corner, as the window server shows it.
  private func matches(_ id: CGWindowID, _ area: CGRect) -> Bool {
    WindowServer.frame(of: id).map {
      isAt($0.origin, area.origin) && abs($0.width - area.width) <= 1 && abs($0.height - area.height) <= 1
    } ?? false
  }

  private func isAt(_ id: CGWindowID, _ point: CGPoint) -> Bool {
    WindowServer.frame(of: id).map { isAt($0.origin, point) } ?? false
  }

  private func isAt(_ a: CGPoint, _ b: CGPoint) -> Bool {
    abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1
  }
}
