import AppKit
import Foundation
import Observation
import SwiftUI

/// Standard macOS status item + `NSPopover` controller with top arrow beak and intrinsic auto-layout sizing.
final class StatusBarController: NSObject, NSPopoverDelegate {
  private let model: HostModel
  private let permissions: HostPermissions
  private let statusItem: NSStatusItem
  private let popover = NSPopover()
  private var outsideClickMonitor: Any?

  init(model: HostModel, permissions: HostPermissions, updater: HostUpdater) {
    self.model = model
    self.permissions = permissions
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    super.init()

    let hosting = NSHostingController(
      rootView: HostPanel(
        model: model,
        permissions: permissions,
        updater: updater,
        onPreviewPrivacyScreen: { [weak self] in self?.previewPrivacyScreen() }
      )
    )
    hosting.sizingOptions = [.preferredContentSize]

    popover.contentViewController = hosting
    popover.behavior = .transient
    popover.animates = true
    popover.delegate = self

    if let button = statusItem.button {
      button.target = self
      button.action = #selector(togglePopover(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    observeStatus()
  }

  func closePopover() {
    guard popover.isShown else { return }
    popover.animates = true
    popover.performClose(nil)
  }

  private func previewPrivacyScreen() {
    closePopover()
    model.previewPrivacyScreen()
  }

  @objc private func previewPrivacyScreenItem(_ sender: AnyObject?) {
    previewPrivacyScreen()
  }

  @objc private func quitItem(_ sender: AnyObject?) {
    NSApp.terminate(sender)
  }

  private func showContextMenu(from button: NSStatusBarButton) {
    closePopover()
    let menu = NSMenu()
    let preview = NSMenuItem(
      title: String(localized: .Panel.previewPrivacyScreen),
      action: #selector(previewPrivacyScreenItem(_:)),
      keyEquivalent: ""
    )
    preview.target = self
    menu.addItem(preview)
    menu.addItem(.separator())
    let quit = NSMenuItem(
      title: String(localized: .Panel.quit),
      action: #selector(quitItem(_:)),
      keyEquivalent: "q"
    )
    quit.target = self
    menu.addItem(quit)
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
  }

  @objc private func togglePopover(_ sender: AnyObject?) {
    if let button = statusItem.button,
       let event = NSApp.currentEvent,
       event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
      showContextMenu(from: button)
      return
    }
    if popover.isShown {
      popover.animates = true
      popover.performClose(sender)
    } else if let button = statusItem.button {
      permissions.refresh()
      popover.animates = true
      NSApp.activate()
      popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
      popover.contentViewController?.view.window?.makeKey()
      installOutsideClickMonitor()
    }
  }

  func popoverDidShow(_ notification: Notification) {
    // Let SwiftUI drive in-place accordion/tab resizing directly without competing AppKit window animations.
    popover.animates = false
  }

  func popoverDidClose(_ notification: Notification) {
    popover.animates = true
    removeOutsideClickMonitor()
  }

  private func installOutsideClickMonitor() {
    removeOutsideClickMonitor()
    outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.popover.isShown else { return }
        self.popover.animates = true
        self.popover.performClose(nil)
      }
    }
  }

  private func removeOutsideClickMonitor() {
    if let monitor = outsideClickMonitor {
      NSEvent.removeMonitor(monitor)
      outsideClickMonitor = nil
    }
  }

  private func observeStatus() {
    let allGranted = withObservationTracking {
      permissions.allGranted
    } onChange: { [weak self] in
      Task { @MainActor in self?.observeStatus() }
    }
    let hasRelayIssue = withObservationTracking {
      model.relayFailure != nil || model.trust == nil
    } onChange: { [weak self] in
      Task { @MainActor in self?.observeStatus() }
    }

    // The panel and setup window look at the permissions every second while they show, which is when someone changes
    // them; nothing polls in the background.
    updateIcon(hasWarning: !allGranted || hasRelayIssue)
  }

  private func updateIcon(hasWarning: Bool) {
    guard let button = statusItem.button else { return }
    guard let base = NSImage(named: "MenuBarIcon") else { return }
    if !hasWarning {
      base.isTemplate = true
      button.image = base
      return
    }
    let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    guard let warning = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(symbolConfig)
    else {
      base.isTemplate = true
      button.image = base
      return
    }
    let spacing: CGFloat = 3
    let height = max(base.size.height, warning.size.height)
    let totalSize = NSSize(width: base.size.width + spacing + warning.size.width, height: height)
    let combined = NSImage(size: totalSize, flipped: false) { _ in
      base.draw(
        in: NSRect(
          x: 0,
          y: (height - base.size.height) / 2,
          width: base.size.width,
          height: base.size.height
        )
      )
      warning.draw(
        in: NSRect(
          x: base.size.width + spacing,
          y: (height - warning.size.height) / 2,
          width: warning.size.width,
          height: warning.size.height
        )
      )
      return true
    }
    combined.isTemplate = true
    button.image = combined
  }
}
