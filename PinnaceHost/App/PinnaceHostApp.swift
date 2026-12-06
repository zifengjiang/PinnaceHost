import PinnaceHostKit
import SwiftUI

/// Runs the app, unless the executable was run to build the Touch Bar symbol index, which ends before any UI.
@main
enum Main {
  static func main() {
    if CommandLine.arguments.contains(TouchBarSymbols.indexArgument) { return TouchBarSymbols.writeIndex() }
    PinnaceHostApp.main()
  }
}

struct PinnaceHostApp: App {
  @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var delegate
  @AppStorage(SetupView.finishedKey) private var setupFinished = false
  @AppStorage(SetupView.resumesKey) private var setupResumes = false

  var body: some Scene {
    // Status bar popover is managed by StatusBarController (NSPopover); this setup window comes up only until setup
    // finishes once, or when the app quit with it open.
    Window(Text(.Setup.windowTitle), id: SetupView.windowID) {
      SetupView(model: delegate.model, permissions: delegate.permissions)
    }
    .windowResizability(.contentSize)
    .windowStyle(.hiddenTitleBar)
    .restorationBehavior(.disabled)
    .defaultLaunchBehavior(setupFinished && !setupResumes ? .suppressed : .presented)
    .commands {
      CommandGroup(after: .appInfo) {
        Divider()
        Button {
          delegate.previewPrivacyScreen()
        } label: {
          Text(.Panel.previewPrivacyScreen)
        }
      }
    }
  }
}
