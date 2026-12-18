import AppKit
import SwiftUI

/// Covers the Mac's own displays while a phone uses it, so no one at the Mac sees the session: a window above
/// everything, the menu bar and the Dock included, on every display but the phone's, saying what is going on.
///
/// The windows belong to this app, so they go when it quits or crashes.
///
/// The pointer is clear over them: the phone moves it and draws its own, and the stream leaves it out, so it is only
/// ever seen here. It turns back into an arrow whenever another app comes forward, which WindowServer tells no client
/// about, and clears again when it next moves.
@MainActor
public final class PrivacyScreen {
  private var windows: [CGDirectDisplayID: (window: NSWindow, passThrough: Bool)] = [:]

  public init() {
    let connection = CGSDefaultConnection()
    // Without this, WindowServer takes the pointer's look only from the frontmost app, never this one.
    _ = CGSSetConnectionProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
  }

  /// Covers every display but `kept`, and follows displays that came, went or changed size since the last call.
  public func cover(keeping kept: Set<CGDirectDisplayID>) {
    cover(keeping: kept, passThrough: [])
  }

  /// Covers every display not in `kept`. Displays in `passThrough` receive a mouse-transparent, unshared black
  /// shield (`sharingType = .none`, `ignoresMouseEvents = true`, no pointer-hiding tracking view) so physical screens
  /// stay dark during `.fullDesktop` mirroring/capture without blocking pointer events or cursor-shape tracking.
  public func cover(keeping kept: Set<CGDirectDisplayID>, passThrough: Set<CGDirectDisplayID>) {
    let screens = Dictionary(
      NSScreen.screens.compactMap { screen in
        screen.displayID.map { ($0, screen) }
      }.filter { !kept.contains($0.0) },
      uniquingKeysWith: { first, _ in first }
    )
    var droppedBlockingCover = false
    windows.filter { screens[$0.key] == nil }.forEach {
      $0.value.window.orderOut(nil)
      if !$0.value.passThrough { droppedBlockingCover = true }
      windows[$0.key] = nil
    }
    screens.forEach { id, screen in
      let wantsPassThrough = passThrough.contains(id)
      let window: NSWindow
      if let existing = windows[id], existing.passThrough == wantsPassThrough {
        window = existing.window
      } else {
        if let existing = windows[id] {
          existing.window.orderOut(nil)
          if !existing.passThrough { droppedBlockingCover = true }
        }
        window = Self.window(passThrough: wantsPassThrough)
      }
      // Display changes come with every resize of the phone's display, and redrawing a cover that is already right flickers.
      if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
      if !window.isVisible { window.orderFrontRegardless() }
      windows[id] = (window, wantsPassThrough)
    }
    if droppedBlockingCover {
      NSCursor.arrow.set()
    }
  }

  public func uncover() {
    guard !windows.isEmpty else { return }
    windows.values.forEach { $0.window.orderOut(nil) }
    windows.removeAll()
    // Where no app sets the pointer, as over the desktop, it would stay clear until something did.
    NSCursor.arrow.set()
  }

  private static func window(passThrough: Bool) -> NSWindow {
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    window.backgroundColor = .black
    window.isOpaque = true
    window.isReleasedWhenClosed = false
    window.animationBehavior = .none
    window.sharingType = .none
    window.ignoresMouseEvents = passThrough
    let hostView = NSHostingView(rootView: Cover())
    window.contentView = passThrough ? hostView : ClearPointerView(content: hostView)
    return window
  }
}

/// Shows `content` with the pointer clear over it, though this app is in the background.
private final class ClearPointerView: NSView {
  private static let clear = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

  init(content: NSView) {
    super.init(frame: .zero)
    content.frame = bounds
    content.autoresizingMask = [.width, .height]
    addSubview(content)
    addTrackingArea(NSTrackingArea(
      rect: .zero, options: [.activeAlways, .inVisibleRect, .cursorUpdate, .mouseEnteredAndExited, .mouseMoved],
      owner: self
    ))
  }

  required init?(coder: NSCoder) { nil }

  // The pointer's updates come to the view under it, which is this one rather than the content's.
  override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
  override func cursorUpdate(with event: NSEvent) { Self.clear.set() }
  override func mouseEntered(with event: NSEvent) { Self.clear.set() }
  // Another app coming forward turns the pointer back into an arrow.
  override func mouseMoved(with event: NSEvent) { Self.clear.set() }
}

private struct Cover: View {
  var body: some View {
    Color.black.ignoresSafeArea()
  }
}

