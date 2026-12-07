import AppKit
import CoreGraphics
import Dispatch
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let settleLog = Logger.host("WindowSettler")

/// Samples CoreGraphics window state on a background queue until the target stage window settles, then notifies
/// connections that opted in via `ControlRequest.subscribeWindowSettled`.
nonisolated final class WindowSettler: @unchecked Sendable {
  nonisolated struct WindowSample: Equatable, Sendable {
    var id: CGWindowID
    var ownerPID: pid_t
    var bounds: CGRect
    var isOnScreen: Bool
  }

  nonisolated struct DisplaySnapshot: Equatable, Sendable {
    /// Usable window area on the session display (`VirtualDisplay.area`), in global points.
    var areaBounds: CGRect
    /// Full bounds of the session display (`CGDisplayBounds`), in global points, for native full-screen windows.
    var fullBounds: CGRect
    /// Menu bar height on the session display in points, for full-screen windows positioned below the menu bar.
    var menuBarHeight: CGFloat
    /// Physical pixels per point on the session display.
    var scale: CGFloat

    init(areaBounds: CGRect, fullBounds: CGRect? = nil, menuBarHeight: CGFloat = 0, scale: CGFloat = 2) {
      self.areaBounds = areaBounds
      self.fullBounds = fullBounds ?? areaBounds
      self.menuBarHeight = menuBarHeight
      self.scale = scale
    }
  }

  nonisolated struct EnvironmentSample: Sendable {
    var windows: [WindowSample]
    var frontmostPID: pid_t?
    var display: DisplaySnapshot?
  }

  static let defaultPollInterval: Duration = .milliseconds(60)
  static let defaultTimeout: Duration = .seconds(3)
  static let defaultDedupInterval: Duration = .milliseconds(500)
  static let defaultBoundsTolerance: CGFloat = 2.0

  private let queue: DispatchQueue
  private let pollInterval: Duration
  private let timeout: Duration
  private let dedupInterval: Duration
  private let boundsTolerance: CGFloat
  private let now: @Sendable () -> ContinuousClock.Instant
  private let customSampler: (@Sendable () -> EnvironmentSample)?
  private let onGiveUp: (@Sendable (CGWindowID, CGSize?, pid_t?) -> Void)?
  private let send: @Sendable (ControlResponse, UUID) -> Void

  /// Session connection IDs that sent `subscribeWindowSettled`. Unsubscribed connections never receive `windowSettled`.
  private var subscribers: Set<UUID> = []
  /// Active session display metadata used by the live CoreGraphics sampler.
  private var activeDisplay: (id: CGDirectDisplayID, menuBarHeight: Int)?
  /// Active target window watch state, confined to `queue`.
  private var activeWatch: ActiveWatch?
  /// Monotonic counter so timer callbacks from a cancelled watch are ignored.
  private var generation: UInt64 = 0
  /// When `windowSettled` was last emitted for a target window ID, enforcing the 500 ms per-target cooldown.
  private var lastEmittedAt: [CGWindowID: ContinuousClock.Instant] = [:]

  private struct ActiveWatch {
    var generation: UInt64
    var targetID: CGWindowID
    var startedAt: ContinuousClock.Instant
    var previousSize: CGSize?
    var lastSeenSize: CGSize?
    var lastFrontmostPID: pid_t?
    var timer: DispatchSourceTimer
  }

  init(
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.windowSettler", qos: .userInitiated),
    pollInterval: Duration = WindowSettler.defaultPollInterval,
    timeout: Duration = WindowSettler.defaultTimeout,
    dedupInterval: Duration = WindowSettler.defaultDedupInterval,
    boundsTolerance: CGFloat = WindowSettler.defaultBoundsTolerance,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
    sample: (@Sendable () -> EnvironmentSample)? = nil,
    onGiveUp: (@Sendable (CGWindowID, CGSize?, pid_t?) -> Void)? = nil,
    send: @escaping @Sendable (ControlResponse, UUID) -> Void
  ) {
    self.queue = queue
    self.pollInterval = pollInterval
    self.timeout = timeout
    self.dedupInterval = dedupInterval
    self.boundsTolerance = boundsTolerance
    self.now = now
    self.customSampler = sample
    self.onGiveUp = onGiveUp
    self.send = send
  }

  /// Marks `sessionID` as subscribed to `windowSettled` notifications.
  func subscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.insert(sessionID)
    }
  }

  /// Removes `sessionID` when its connection or session ends.
  func unsubscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.remove(sessionID)
    }
  }

  /// Updates the virtual display ID and menu bar height used to read live session display bounds on `queue`.
  func setDisplay(id: CGDirectDisplayID, menuBarHeight: Int) {
    queue.async { [self] in
      activeDisplay = (id, menuBarHeight)
    }
  }

  /// Cancels any in-flight target sampling when a new transition starts (`openApp`, `showWindow`, `awaitingWindow`,
  /// `resizeDisplay`, or window close) so stale targets cannot emit mid-transition.
  func cancelCurrentTarget() {
    queue.async { [self] in
      stopActiveWatch()
    }
  }

  /// Cancels active sampling and clears session state when the last session ends.
  func sessionEnded() {
    queue.async { [self] in
      stopActiveWatch()
      activeDisplay = nil
      subscribers.removeAll()
      lastEmittedAt.removeAll()
    }
  }

  /// Starts sampling `windowID` every 60 ms (up to 3 s) on the background queue until conditions A–D all hold.
  func watch(windowID: CGWindowID) {
    guard windowID != 0 else { return }
    queue.async { [self] in
      stopActiveWatch()
      generation &+= 1
      let currentGeneration = generation
      let timer = DispatchSource.makeTimerSource(queue: queue)
      let interval = Self.dispatchInterval(from: pollInterval)
      timer.schedule(deadline: .now(), repeating: interval)
      timer.setEventHandler { [weak self] in
        self?.poll(generation: currentGeneration)
      }
      activeWatch = ActiveWatch(
        generation: currentGeneration,
        targetID: windowID,
        startedAt: now(),
        previousSize: nil,
        lastSeenSize: nil,
        lastFrontmostPID: nil,
        timer: timer
      )
      timer.resume()
    }
  }

  private func stopActiveWatch() {
    generation &+= 1
    activeWatch?.timer.setEventHandler {}
    activeWatch?.timer.cancel()
    activeWatch = nil
  }

  private func poll(generation expectedGeneration: UInt64) {
    guard var watch = activeWatch, watch.generation == expectedGeneration else { return }
    let snapshot = customSampler?() ?? captureLiveSample()
    watch.lastFrontmostPID = snapshot.frontmostPID

    let target = snapshot.windows.first { $0.id == watch.targetID }
    if let target {
      watch.lastSeenSize = target.bounds.size
    }

    // Condition A: target window is currently on screen (`isOnScreen == true`).
    let conditionA = target?.isOnScreen == true

    // Condition B: target window's `kCGWindowBounds` width and height are identical across two consecutive samples.
    let conditionB: Bool
    if conditionA, let currentSize = target?.bounds.size {
      conditionB = watch.previousSize == currentSize
      watch.previousSize = currentSize
    } else {
      conditionB = false
      watch.previousSize = nil
    }

    // Condition C: target window's bounds match the session display's bounds within 2 pt tolerance (allowing full-screen).
    let conditionC: Bool = if let target, let display = snapshot.display {
      Self.matchesDisplayBounds(target.bounds, display: display, tolerance: boundsTolerance)
    } else {
      false
    }

    // Condition D: target window belongs to the frontmost application (`NSWorkspace.shared.frontmostApplication` PID).
    let conditionD = if let target, let frontmostPID = snapshot.frontmostPID {
      target.ownerPID == frontmostPID
    } else {
      false
    }

    activeWatch = watch

    if conditionA, conditionB, conditionC, conditionD, let target, let display = snapshot.display {
      let targetID = watch.targetID
      stopActiveWatch()
      guard !subscribers.isEmpty else { return }
      let timestamp = now()
      if let previousEmit = lastEmittedAt[targetID], timestamp - previousEmit < dedupInterval {
        return
      }
      lastEmittedAt[targetID] = timestamp
      let scale = max(1, display.scale)
      let width = UInt32(max(0, (target.bounds.width * scale).rounded()))
      let height = UInt32(max(0, (target.bounds.height * scale).rounded()))
      let response = ControlResponse.windowSettled(id: targetID, width: width, height: height)
      settleLog.notice(
        "[settle] settled id=\(targetID, privacy: .public) size=\(width, privacy: .public)x\(height, privacy: .public)"
      )
      for sessionID in subscribers {
        send(response, sessionID)
      }
      return
    }

    if now() - watch.startedAt >= timeout {
      let targetID = watch.targetID
      let lastSize = watch.lastSeenSize
      let frontmostPID = watch.lastFrontmostPID
      stopActiveWatch()
      let sizeText = lastSize.map { "\(Int($0.width.rounded()))x\(Int($0.height.rounded()))" } ?? "none"
      let frontmostText = frontmostPID.map(String.init) ?? "none"
      settleLog.notice(
        "[settle] give up id=\(targetID, privacy: .public) lastSize=\(sizeText, privacy: .public) frontmost=\(frontmostText, privacy: .public)"
      )
      onGiveUp?(targetID, lastSize, frontmostPID)
    }
  }

  static func matchesDisplayBounds(_ bounds: CGRect, display: DisplaySnapshot, tolerance: CGFloat = 2.0) -> Bool {
    guard bounds.width > 0, bounds.height > 0 else { return false }
    let visibleFullBounds = CGRect(
      x: display.fullBounds.minX,
      y: display.fullBounds.minY + display.menuBarHeight,
      width: display.fullBounds.width,
      height: max(0, display.fullBounds.height - display.menuBarHeight)
    )
    return rectsMatch(bounds, display.areaBounds, tolerance: tolerance)
      || rectsMatch(bounds, display.fullBounds, tolerance: tolerance)
      || rectsMatch(bounds, visibleFullBounds, tolerance: tolerance)
  }

  private static func rectsMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
    abs(a.minX - b.minX) <= tolerance
      && abs(a.minY - b.minY) <= tolerance
      && abs(a.width - b.width) <= tolerance
      && abs(a.height - b.height) <= tolerance
  }

  private func captureLiveSample() -> EnvironmentSample {
    let rawWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    let windows: [WindowSample] = rawWindows.compactMap { entry in
      guard let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
            let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
      else { return nil }
      let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
      return WindowSample(id: id, ownerPID: ownerPID, bounds: bounds, isOnScreen: isOnScreen)
    }
    let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let display = activeDisplay.flatMap { info -> DisplaySnapshot? in
      let fullBounds = CGDisplayBounds(info.id)
      guard fullBounds.width > 0, fullBounds.height > 0 else { return nil }
      let menuBar = CGFloat(info.menuBarHeight)
      let areaBounds = CGRect(
        x: fullBounds.minX,
        y: fullBounds.minY + menuBar,
        width: fullBounds.width,
        height: max(0, fullBounds.height - menuBar - CGFloat(VirtualDisplay.dockStrip))
      )
      let scale: CGFloat = if let mode = CGDisplayCopyDisplayMode(info.id), mode.width > 0 {
        max(1, CGFloat(mode.pixelWidth) / CGFloat(mode.width))
      } else {
        2
      }
      return DisplaySnapshot(
        areaBounds: areaBounds,
        fullBounds: fullBounds,
        menuBarHeight: menuBar,
        scale: scale
      )
    }
    return EnvironmentSample(windows: windows, frontmostPID: frontmostPID, display: display)
  }

  private static func dispatchInterval(from duration: Duration) -> DispatchTimeInterval {
    let (seconds, attoseconds) = duration.components
    let nanoseconds = seconds &* 1_000_000_000 &+ attoseconds / 1_000_000_000
    return .nanoseconds(Int(max(1, nanoseconds)))
  }
}
