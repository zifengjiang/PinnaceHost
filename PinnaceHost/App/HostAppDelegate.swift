import AppKit
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("Push")

/// Keeps setup going across a quit for a permission: macOS gives Screen Recording only to a new process, so System
/// Settings offers Quit & Reopen once it is allowed, and the setup window comes back where it was. Before the app goes,
/// `beforeQuit` puts the Mac back as a session's end does. Also hosts the status bar `NSPopover` and registers for
/// silent CloudKit remote notifications so incoming ICE offers on the iCloud account wake `CloudKitSignalChannel`.
final class HostAppDelegate: NSObject, NSApplicationDelegate {
  static var beforeQuit: (() async -> Void)?

  let model = HostModel()
  let permissions = HostPermissions()
  let updater = HostUpdater()
  private var statusBar: StatusBarController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    statusBar = StatusBarController(model: model, permissions: permissions, updater: updater)
    NSApplication.shared.registerForRemoteNotifications()
  }

  func previewPrivacyScreen() {
    statusBar?.closePopover()
    model.previewPrivacyScreen()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    log.info("APNs registration unavailable: \(error.localizedDescription, privacy: .public)")
  }

  func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
    if CloudKitMailbox.isSignalNotification(userInfo) {
      CloudKitMailbox.postPush()
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if NSApp.windows.contains(where: { SetupView.isSetupWindow($0) && $0.isVisible }) {
      UserDefaults.standard.set(true, forKey: SetupView.resumesKey)
      // System Settings opens the app again only after a quit it asked for; this also covers it not doing so.
      let asker = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: keySenderPIDAttr)
      if let pid = asker?.int32Value,
         NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.systempreferences" {
        HostPermissions.reopenAfterQuit()
      }
    }
    guard let beforeQuit = Self.beforeQuit else { return .terminateNow }
    Task {
      await beforeQuit()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}
