import Foundation

/// How the host presents and streams the Mac screen during a session.
public enum DesktopMode: Int, Codable, Hashable, Sendable {
  /// Isolated virtual display hosting one focused/full-screen app window on a black background (default for phone screens).
  case singleApp = 0
  /// Full macOS desktop (wallpaper, menu bar, Dock, and freely arranged windows), intended for external displays.
  case fullDesktop = 1
}
