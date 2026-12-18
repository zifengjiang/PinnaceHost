import AppKit
import ApplicationServices
import CoreGraphics
import Dispatch
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let log = Logger.host("AuthPromptMonitor")

/// Monitors macOS authentication dialogs (SecurityAgent, CoreServicesUIAgent, Passwords/Safari sheets, and sudo prompts)
/// and delegates Touch ID / password approval to an authenticated Veil client.
///
/// Security invariant: passwords received via `authPromptRespond` are NEVER written to logs, error messages, or pasteboards.
nonisolated final class AuthPromptMonitor: @unchecked Sendable {
  struct PromptCandidate: Equatable, Sendable {
    var pid: pid_t
    var windowID: CGWindowID?
    var kind: AuthPromptKind
    var appName: String
    var bundleID: String?
    var reason: String?
    var hasSecureTextField: Bool
    var hasPasswordFallbackButton: Bool
    var fingerprint: String
  }

  enum PromptAction: Sendable {
    case approve(candidate: PromptCandidate, password: String?)
    case cancel(candidate: PromptCandidate)
  }

  struct ActionOutcome: Equatable, Sendable {
    var ok: Bool
    var reason: String?
    var dismissed: Bool
  }

  static let defaultPollInterval: Duration = .milliseconds(300)
  private static let missingPollThreshold = 2

  private let queue: DispatchQueue
  private let pollInterval: Duration
  private let detectPrompt: @Sendable () -> PromptCandidate?
  private let performAction: @Sendable (PromptAction) async -> ActionOutcome
  private let send: @Sendable (ControlResponse, UUID) -> Void
  private let makeID: @Sendable () -> String

  private var subscribers: Set<UUID> = []
  private var timer: DispatchSourceTimer?
  private var generation: UInt64 = 0
  private var activePrompt: (info: AuthPromptInfo, candidate: PromptCandidate, missingCount: Int)?
  private var isResponding = false

  init(
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.authPromptMonitor", qos: .userInitiated),
    pollInterval: Duration = AuthPromptMonitor.defaultPollInterval,
    detectPrompt: @escaping @Sendable () -> PromptCandidate? = AuthPromptMonitor.defaultDetectPrompt,
    performAction: @escaping @Sendable (PromptAction) async -> ActionOutcome = AuthPromptMonitor.defaultPerformAction,
    send: @escaping @Sendable (ControlResponse, UUID) -> Void,
    makeID: @escaping @Sendable () -> String = { UUID().uuidString }
  ) {
    self.queue = queue
    self.pollInterval = pollInterval
    self.detectPrompt = detectPrompt
    self.performAction = performAction
    self.send = send
    self.makeID = makeID
  }

  deinit {
    timer?.setEventHandler {}
    timer?.cancel()
  }

  /// Subscribes `sessionID` to `authPromptDetected` / `authPromptDismissed` notifications.
  func subscribe(session sessionID: UUID) {
    queue.async { [self] in
      let wasNew = subscribers.insert(sessionID).inserted
      startPollingIfNeeded()
      pollOnce(announceActiveTo: wasNew ? sessionID : nil)
    }
  }

  /// Removes `sessionID` when its connection ends.
  func unsubscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.remove(sessionID)
      if subscribers.isEmpty {
        stopPolling()
        activePrompt = nil
      }
    }
  }

  /// Handles `ControlRequest.authPromptRespond` from the active controller session.
  /// Passwords are held only in memory for typing and are never logged.
  func respond(
    id promptID: String,
    approved: Bool,
    password: String?,
    reply: @escaping @Sendable (ControlResponse) -> Void
  ) async {
    let candidate: PromptCandidate? = await withCheckedContinuation { continuation in
      queue.async { [self] in
        guard !isResponding else {
          continuation.resume(returning: nil)
          return
        }
        guard let active = activePrompt, active.info.id == promptID else {
          continuation.resume(returning: nil)
          return
        }
        isResponding = true
        continuation.resume(returning: active.candidate)
      }
    }

    guard let candidate else {
      let message = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
        queue.async { [self] in
          if isResponding {
            continuation.resume(returning: "Another authentication prompt response is already in progress.")
          } else {
            continuation.resume(returning: "Authentication prompt is no longer active.")
          }
        }
      }
      reply(.authPromptResult(id: promptID, ok: false, reason: message))
      return
    }

    let action: PromptAction = approved
      ? .approve(candidate: candidate, password: password)
      : .cancel(candidate: candidate)
    let outcome = await performAction(action)

    queue.async { [self] in
      isResponding = false
      if outcome.dismissed, activePrompt?.info.id == promptID {
        emitToSubscribers(.authPromptDismissed(id: promptID))
        activePrompt = nil
      }
    }
    reply(.authPromptResult(id: promptID, ok: outcome.ok, reason: outcome.reason))
  }

  /// Pure classification helper shared between live detection and unit tests.
  static func classify(
    bundleID: String?,
    appName: String,
    reasonText: String?,
    hasSecureTextField: Bool,
    hasPasswordFallbackButton: Bool
  ) -> AuthPromptKind {
    let combined = "\(appName) \(reasonText ?? "")".lowercased()
    if combined.contains("sudo") || combined.contains("command line") || combined.contains("命令行") {
      return .sudo
    }
    if let bundleID {
      if bundleID == "com.apple.Safari" || bundleID.hasPrefix("com.apple.Passwords") {
        return .safariPasswords
      }
      if bundleID == "com.apple.CoreServicesUIAgent" || bundleID == "com.apple.LocalAuthentication.UIAgent" {
        return (hasSecureTextField && !hasPasswordFallbackButton) ? .password : .touchID
      }
      if bundleID == "com.apple.SecurityAgent" {
        if hasPasswordFallbackButton || combined.contains("touch id") || combined.contains("触控 id") {
          return .touchID
        }
        return .password
      }
    }
    if hasPasswordFallbackButton || combined.contains("touch id") || combined.contains("触控 id") {
      return .touchID
    }
    return .password
  }

  // MARK: - Polling

  private func startPollingIfNeeded() {
    guard timer == nil, !subscribers.isEmpty else { return }
    generation &+= 1
    let currentGeneration = generation
    let source = DispatchSource.makeTimerSource(queue: queue)
    let interval = Self.dispatchInterval(from: pollInterval)
    source.schedule(deadline: .now() + interval, repeating: interval)
    source.setEventHandler { [weak self] in
      guard let self, self.generation == currentGeneration else { return }
      self.pollOnce(announceActiveTo: nil)
    }
    timer = source
    source.resume()
  }

  private static func dispatchInterval(from duration: Duration) -> DispatchTimeInterval {
    let (seconds, attoseconds) = duration.components
    let nanoseconds = seconds &* 1_000_000_000 &+ attoseconds / 1_000_000_000
    return .nanoseconds(Int(max(1, nanoseconds)))
  }

  private func stopPolling() {
    generation &+= 1
    timer?.setEventHandler {}
    timer?.cancel()
    timer = nil
  }

  private func pollOnce(announceActiveTo newSubscriber: UUID?) {
    guard !subscribers.isEmpty else { return }
    let detected = detectPrompt()

    if let detected {
      if var current = activePrompt {
        if current.candidate.fingerprint == detected.fingerprint {
          current.missingCount = 0
          // Keep the existing ID while updating mutable field state (e.g. Touch ID -> Password field).
          current.candidate = detected
          activePrompt = current
          if let newSubscriber {
            send(.authPromptDetected(prompt: current.info), newSubscriber)
          }
          return
        }
        // Prompt changed to a different dialog.
        emitToSubscribers(.authPromptDismissed(id: current.info.id))
      }

      let info = AuthPromptInfo(
        id: makeID(),
        kind: detected.kind,
        appName: detected.appName,
        bundleID: detected.bundleID,
        reason: detected.reason
      )
      activePrompt = (info: info, candidate: detected, missingCount: 0)
      log.notice("Detected auth prompt \(info.id, privacy: .public) kind=\(String(describing: info.kind), privacy: .public) app=\(info.appName, privacy: .public)")
      emitToSubscribers(.authPromptDetected(prompt: info))
      return
    }

    if var current = activePrompt {
      current.missingCount += 1
      if current.missingCount >= Self.missingPollThreshold {
        log.notice("Auth prompt dismissed: \(current.info.id, privacy: .public)")
        emitToSubscribers(.authPromptDismissed(id: current.info.id))
        activePrompt = nil
      } else {
        activePrompt = current
        if let newSubscriber {
          send(.authPromptDetected(prompt: current.info), newSubscriber)
        }
      }
    }
  }

  private func emitToSubscribers(_ response: ControlResponse) {
    for sessionID in subscribers {
      send(response, sessionID)
    }
  }
}

// MARK: - Live macOS Accessibility Detection & Approval

nonisolated extension AuthPromptMonitor {
  private static let systemAuthBundleIDs: Set<String> = [
    "com.apple.SecurityAgent",
    "com.apple.CoreServicesUIAgent",
    "com.apple.LocalAuthentication.UIAgent",
    "com.apple.Passwords",
    "com.apple.Passwords.MenuBarExtra",
  ]

  private static let systemAuthOwnerNames: Set<String> = [
    "SecurityAgent",
    "CoreServicesUIAgent",
    "LocalAuthentication",
    "Passwords",
  ]

  private static let terminalBundleIDs: Set<String> = [
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "dev.warp.Warp-Stable",
    "com.mitchellh.ghostty",
    "net.kovidgoyal.kitty",
    "io.alacritty",
  ]

  private static let passwordFallbackTitles: [String] = [
    "Use Password",
    "Use Password…",
    "Use Password...",
    "Enter Password",
    "Enter Password…",
    "使用密码",
    "使用密码…",
    "使用密码...",
    "输入密码",
  ]

  private static let cancelButtonTitles: [String] = [
    "Cancel",
    "取消",
    "Not Now",
    "以后再说",
  ]

  static let defaultDetectPrompt: @Sendable () -> PromptCandidate? = {
    guard AXIsProcessTrusted() else { return nil }

    let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]) ?? []

    // 1. Prioritize dedicated macOS authentication agents visible on screen.
    var inspectedPIDs: Set<pid_t> = []
    for window in windows {
      guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
            let layer = window[kCGWindowLayer as String] as? Int,
            layer >= 0
      else { continue }
      let ownerName = window[kCGWindowOwnerName as String] as? String ?? ""
      let app = NSRunningApplication(processIdentifier: pid)
      let bundleID = app?.bundleIdentifier
      let isSystemAuth = (bundleID.map { systemAuthBundleIDs.contains($0) } ?? false)
        || systemAuthOwnerNames.contains(ownerName)
      guard isSystemAuth, inspectedPIDs.insert(pid).inserted else { continue }

      let windowID = window[kCGWindowNumber as String] as? CGWindowID
      if let candidate = inspectApplication(
        pid: pid,
        windowID: windowID,
        appName: app?.localizedName ?? (ownerName.isEmpty ? "macOS" : ownerName),
        bundleID: bundleID,
        allowStandardWindows: true
      ) {
        return candidate
      }
    }

    // 2. Check the frontmost application for native dialogs/sheets (e.g. Safari Passwords / sudo).
    if let front = NSWorkspace.shared.frontmostApplication {
      let pid = front.processIdentifier
      let bundleID = front.bundleIdentifier
      let appName = front.localizedName ?? bundleID ?? "macOS"
      if bundleID == "com.apple.Safari" {
        if let candidate = inspectApplication(
          pid: pid, windowID: nil, appName: appName, bundleID: bundleID, allowStandardWindows: false
        ) {
          return candidate
        }
      } else if let bundleID, terminalBundleIDs.contains(bundleID) {
        if let sudoCandidate = inspectTerminalSudoPrompt(pid: pid, appName: appName, bundleID: bundleID) {
          return sudoCandidate
        }
      } else if !inspectedPIDs.contains(pid) {
        if let candidate = inspectApplication(
          pid: pid, windowID: nil, appName: appName, bundleID: bundleID, allowStandardWindows: false
        ) {
          return candidate
        }
      }
    }

    return nil
  }

  private static func inspectApplication(
    pid: pid_t,
    windowID: CGWindowID?,
    appName: String,
    bundleID: String?,
    allowStandardWindows: Bool
  ) -> PromptCandidate? {
    let appElement = AXUIElementCreateApplication(pid)
    var candidateWindows: [AXUIElement] = []
    if let focused = appElement.axElement(kAXFocusedWindowAttribute) {
      candidateWindows.append(focused)
    }
    if let windows = appElement.axValue(kAXWindowsAttribute) as? [AXUIElement] {
      for win in windows where !candidateWindows.contains(where: { CFEqual($0, win) }) {
        candidateWindows.append(win)
      }
    }

    for window in candidateWindows {
      if let sheet = window.axElement("AXSheet") {
        if let parsed = inspectDialogElement(
          sheet, pid: pid, windowID: windowID, appName: appName, bundleID: bundleID
        ) {
          return parsed
        }
      }

      let subrole = window.axString(kAXSubroleAttribute)
      let isDialogWindow = subrole == kAXDialogSubrole
        || subrole == kAXSystemDialogSubrole
        || subrole == "AXSheet"
        || subrole == "AXFloatingWindow"
      guard allowStandardWindows || isDialogWindow else { continue }

      if let parsed = inspectDialogElement(
        window, pid: pid, windowID: windowID, appName: appName, bundleID: bundleID
      ) {
        return parsed
      }
    }
    return nil
  }

  private static func inspectDialogElement(
    _ root: AXUIElement,
    pid: pid_t,
    windowID: CGWindowID?,
    appName: String,
    bundleID: String?
  ) -> PromptCandidate? {
    let elements = collectDialogElements(root, maxDepth: 7, maxCount: 160)
    var hasSecureField = false
    var hasFallbackButton = false
    var texts: [String] = []

    for element in elements {
      let role = element.axString(kAXRoleAttribute)
      let subrole = element.axString(kAXSubroleAttribute)
      if role == kAXTextFieldRole && subrole == kAXSecureTextFieldSubrole {
        hasSecureField = true
      } else if role == "AXSecureTextField" {
        hasSecureField = true
      } else if role == kAXButtonRole {
        let title = element.axString(kAXTitleAttribute) ?? element.axString(kAXDescriptionAttribute) ?? ""
        if matchesTitle(title, candidates: passwordFallbackTitles) {
          hasFallbackButton = true
        }
      } else if role == kAXStaticTextRole {
        if let value = element.axString(kAXValueAttribute)?
          .trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty, value.count <= 220 {
          texts.append(value)
        }
      }
    }

    // Require either a secure password field or an explicit password fallback / system auth dialog with text.
    let isSystemAuth = bundleID.map { systemAuthBundleIDs.contains($0) } ?? false
    guard hasSecureField || hasFallbackButton || (isSystemAuth && !texts.isEmpty) else {
      return nil
    }

    let reason = texts.prefix(2).joined(separator: " — ")
    let trimmedReason = reason.isEmpty ? nil : reason
    let kind = classify(
      bundleID: bundleID,
      appName: appName,
      reasonText: trimmedReason,
      hasSecureTextField: hasSecureField,
      hasPasswordFallbackButton: hasFallbackButton
    )
    let resolvedWindowID = windowID ?? root.axWindowID
    let fingerprint = "\(pid):\(resolvedWindowID ?? 0):\(bundleID ?? appName)"
    return PromptCandidate(
      pid: pid,
      windowID: resolvedWindowID,
      kind: kind,
      appName: appName,
      bundleID: bundleID,
      reason: trimmedReason,
      hasSecureTextField: hasSecureField,
      hasPasswordFallbackButton: hasFallbackButton,
      fingerprint: fingerprint
    )
  }

  private static func inspectTerminalSudoPrompt(
    pid: pid_t,
    appName: String,
    bundleID: String
  ) -> PromptCandidate? {
    let appElement = AXUIElementCreateApplication(pid)
    guard let focused = appElement.axElement(kAXFocusedUIElementAttribute) else { return nil }
    let role = focused.axString(kAXRoleAttribute)
    guard role == kAXTextAreaRole || role == kAXTextFieldRole else { return nil }
    guard let rawText = focused.axString(kAXValueAttribute), !rawText.isEmpty else { return nil }
    let tail = String(rawText.suffix(256))
    let lines = tail.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard let lastLine = lines.last else { return nil }
    let lowered = lastLine.lowercased()
    let isSudoPrompt = (lowered.contains("sudo") && lowered.hasSuffix(":"))
      || lowered == "password:"
      || lowered.hasPrefix("password for ") && lowered.hasSuffix(":")
    guard isSudoPrompt else { return nil }

    let windowID = appElement.axElement(kAXFocusedWindowAttribute)?.axWindowID
    return PromptCandidate(
      pid: pid,
      windowID: windowID,
      kind: .sudo,
      appName: appName,
      bundleID: bundleID,
      reason: "Terminal sudo password prompt",
      hasSecureTextField: true,
      hasPasswordFallbackButton: false,
      fingerprint: "sudo:\(pid):\(windowID ?? 0)"
    )
  }

  static let defaultPerformAction: @Sendable (PromptAction) async -> ActionOutcome = { action in
    guard AXIsProcessTrusted() else {
      return ActionOutcome(
        ok: false,
        reason: "Accessibility permission is required on the Mac host to interact with authentication dialogs.",
        dismissed: false
      )
    }

    switch action {
    case .cancel(let candidate):
      let cancelled = await cancelPrompt(candidate)
      return ActionOutcome(
        ok: cancelled,
        reason: cancelled ? nil : "Could not locate or press a Cancel button on the authentication dialog.",
        dismissed: cancelled
      )

    case .approve(let candidate, let password):
      return await approvePrompt(candidate, password: password)
    }
  }

  private static func cancelPrompt(_ candidate: PromptCandidate) async -> Bool {
    if let root = locatePromptWindow(for: candidate),
       let cancelButton = findButton(in: root, matching: cancelButtonTitles) {
      if AXUIElementPerformAction(cancelButton, kAXPressAction as CFString) == .success {
        return true
      }
    }
    if candidate.kind == .sudo && terminalBundleIDs.contains(candidate.bundleID ?? "") {
      // Send Ctrl+C to abort a terminal sudo prompt safely.
      guard let app = NSRunningApplication(processIdentifier: candidate.pid) else { return false }
      app.activate()
      try? await Task.sleep(for: .milliseconds(60))
      postKey(virtualKey: 0x08, flags: .maskControl) // 'c' with Control
      return true
    }
    guard let app = NSRunningApplication(processIdentifier: candidate.pid) else { return false }
    app.activate()
    try? await Task.sleep(for: .milliseconds(60))
    postKey(virtualKey: 0x35, flags: []) // Escape
    return true
  }

  private static func approvePrompt(_ candidate: PromptCandidate, password: String?) async -> ActionOutcome {
    guard var root = locatePromptWindow(for: candidate) else {
      return ActionOutcome(ok: false, reason: "Authentication dialog is no longer visible.", dismissed: true)
    }

    var secureField = findSecureTextField(in: root)
    let isTerminalSudo = candidate.kind == .sudo && terminalBundleIDs.contains(candidate.bundleID ?? "")

    if secureField == nil && !isTerminalSudo {
      guard let fallbackButton = findButton(in: root, matching: passwordFallbackTitles) else {
        return ActionOutcome(
          ok: false,
          reason: "macOS Secure Enclave Touch ID prompt has no 'Use Password' fallback button; Touch ID cannot be approved programmatically.",
          dismissed: false
        )
      }
      guard let password, !password.isEmpty else {
        return ActionOutcome(
          ok: false,
          reason: "A login password is required to fall back from Touch ID and auto-fill this authentication dialog.",
          dismissed: false
        )
      }
      guard AXUIElementPerformAction(fallbackButton, kAXPressAction as CFString) == .success else {
        return ActionOutcome(
          ok: false,
          reason: "Failed to press the 'Use Password' fallback button in the authentication dialog.",
          dismissed: false
        )
      }

      // Wait up to 1.2 s for the dialog to reveal its secure password field.
      for _ in 0..<15 {
        try? await Task.sleep(for: .milliseconds(80))
        if let refreshedRoot = locatePromptWindow(for: candidate),
           let field = findSecureTextField(in: refreshedRoot) {
          root = refreshedRoot
          secureField = field
          break
        }
      }
      guard secureField != nil else {
        return ActionOutcome(
          ok: false,
          reason: "Pressed 'Use Password', but no password field became available in time.",
          dismissed: false
        )
      }
    }

    guard let password, !password.isEmpty else {
      return ActionOutcome(
        ok: false,
        reason: "A non-empty password is required to complete this authentication prompt.",
        dismissed: false
      )
    }

    // Re-verify the prompt is still alive right before typing so the secret never lands in another window.
    guard let verifiedRoot = locatePromptWindow(for: candidate) else {
      return ActionOutcome(ok: false, reason: "Authentication dialog closed before input.", dismissed: true)
    }

    NSRunningApplication(processIdentifier: candidate.pid)?.activate()
    AXUIElementPerformAction(verifiedRoot, kAXRaiseAction as CFString)
    if let verifiedField = findSecureTextField(in: verifiedRoot) {
      AXUIElementSetAttributeValue(verifiedField, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
    try? await Task.sleep(for: .milliseconds(80))

    // Double-check the dialog still exists immediately before synthesizing keystrokes.
    guard locatePromptWindow(for: candidate) != nil else {
      return ActionOutcome(ok: false, reason: "Authentication dialog closed before typing.", dismissed: true)
    }

    typeSecretWithoutLogging(password)

    // Poll up to 1.5 s to observe whether the prompt dismissed.
    for _ in 0..<15 {
      try? await Task.sleep(for: .milliseconds(100))
      if isTerminalSudo {
        if inspectTerminalSudoPrompt(
          pid: candidate.pid,
          appName: candidate.appName,
          bundleID: candidate.bundleID ?? ""
        ) == nil {
          return ActionOutcome(ok: true, reason: nil, dismissed: true)
        }
      } else if locatePromptWindow(for: candidate) == nil {
        return ActionOutcome(ok: true, reason: nil, dismissed: true)
      }
    }

    return ActionOutcome(
      ok: false,
      reason: "Password was submitted, but the authentication dialog remained open (incorrect password or macOS blocked synthetic input).",
      dismissed: false
    )
  }

  private static func locatePromptWindow(for candidate: PromptCandidate) -> AXUIElement? {
    let appElement = AXUIElementCreateApplication(candidate.pid)
    var roots: [AXUIElement] = []
    if let focused = appElement.axElement(kAXFocusedWindowAttribute) {
      roots.append(focused)
    }
    if let windows = appElement.axValue(kAXWindowsAttribute) as? [AXUIElement] {
      roots.append(contentsOf: windows)
    }
    for window in roots {
      if let sheet = window.axElement("AXSheet") {
        if let targetID = candidate.windowID, sheet.axWindowID == targetID { return sheet }
        if findSecureTextField(in: sheet) != nil || findButton(in: sheet, matching: passwordFallbackTitles) != nil {
          return sheet
        }
      }
      if let targetID = candidate.windowID, window.axWindowID == targetID {
        return window
      }
      if candidate.kind == .sudo && terminalBundleIDs.contains(candidate.bundleID ?? "") {
        return window
      }
      if findSecureTextField(in: window) != nil || findButton(in: window, matching: passwordFallbackTitles) != nil {
        return window
      }
    }
    return nil
  }

  private static func collectDialogElements(_ root: AXUIElement, maxDepth: Int, maxCount: Int) -> [AXUIElement] {
    var result: [AXUIElement] = []
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    while let (node, depth) = stack.popLast(), result.count < maxCount {
      result.append(node)
      guard depth < maxDepth else { continue }
      // Never descend into web content so webpage password forms are not flagged as macOS system dialogs.
      if node.axString(kAXRoleAttribute) == "AXWebArea" { continue }
      if let children = node.axValue(kAXChildrenAttribute) as? [AXUIElement] {
        for child in children.reversed() {
          stack.append((child, depth + 1))
        }
      }
    }
    return result
  }

  private static func findSecureTextField(in root: AXUIElement) -> AXUIElement? {
    collectDialogElements(root, maxDepth: 7, maxCount: 160).first { element in
      let role = element.axString(kAXRoleAttribute)
      let subrole = element.axString(kAXSubroleAttribute)
      return role == "AXSecureTextField" || (role == kAXTextFieldRole && subrole == kAXSecureTextFieldSubrole)
    }
  }

  private static func findButton(in root: AXUIElement, matching candidates: [String]) -> AXUIElement? {
    collectDialogElements(root, maxDepth: 7, maxCount: 160).first { element in
      guard element.axString(kAXRoleAttribute) == kAXButtonRole else { return false }
      let title = element.axString(kAXTitleAttribute) ?? element.axString(kAXDescriptionAttribute) ?? ""
      return matchesTitle(title, candidates: candidates)
    }
  }

  private static func matchesTitle(_ title: String, candidates: [String]) -> Bool {
    let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !normalized.isEmpty else { return false }
    return candidates.contains { candidate in
      let target = candidate.lowercased()
      return normalized == target || normalized.hasPrefix(target)
    }
  }

  private static func typeSecretWithoutLogging(_ secret: String) {
    let source = CGEventSource(stateID: .hidSystemState)
    for character in secret {
      let units = Array(String(character).utf16)
      for isDown in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: 0x31, keyDown: isDown)
        event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        event?.post(tap: .cghidEventTap)
      }
    }
    postKey(virtualKey: 0x24, flags: [], source: source) // Return
  }

  private static func postKey(virtualKey: CGKeyCode, flags: CGEventFlags, source: CGEventSource? = nil) {
    for isDown in [true, false] {
      let event = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: isDown)
      event?.flags = flags
      event?.post(tap: .cghidEventTap)
    }
  }
}

private nonisolated extension AXUIElement {
  func axValue(_ name: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    return AXUIElementCopyAttributeValue(self, name as CFString, &raw) == .success ? raw : nil
  }

  func axElement(_ name: String) -> AXUIElement? {
    guard let raw = axValue(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
    return (raw as! AXUIElement)
  }

  func axString(_ name: String) -> String? {
    axValue(name) as? String
  }

  private static let axWindowIDFn: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
    guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW),
          let sym = dlsym(handle, "_AXUIElementGetWindow")
    else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
  }()

  var axWindowID: CGWindowID? {
    guard let fn = Self.axWindowIDFn else { return nil }
    var id = CGWindowID(0)
    return fn(self, &id) == .success && id != 0 ? id : nil
  }
}
