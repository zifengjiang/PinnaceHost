import AppKit
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let log = Logger.host("ManagedServiceController")

/// Executes strictly allowlisted service restarts (`Orca.app` and `PinnaceHost.app` self-restart).
/// Arbitrary commands, arguments, or paths are structurally impossible because only `ManagedServiceKind` is accepted.
nonisolated final class ManagedServiceController: @unchecked Sendable {
  static let pinnaceHostAppPath = "/Applications/PinnaceHost.app"
  static let orcaAppPath = "/Applications/Orca.app"
  static let orcaBundleIdentifier = "com.stablyai.orca"

  private let fileExists: @Sendable (String) -> Bool
  private let restartOrcaHandler: @Sendable () async -> (ok: Bool, message: String)
  private let scheduleSelfRelaunch: @Sendable (pid_t, String) throws -> Void
  private let terminateSelf: @Sendable () async -> Void
  private let selfRestartDelay: Duration

  init(
    fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
    restartOrca: @escaping @Sendable () async -> (ok: Bool, message: String) = ManagedServiceController.defaultRestartOrca,
    scheduleSelfRelaunch: @escaping @Sendable (pid_t, String) throws -> Void = ManagedServiceController.defaultScheduleSelfRelaunch,
    terminateSelf: @escaping @Sendable () async -> Void = {
      await MainActor.run {
        NSApp.terminate(nil)
      }
    },
    selfRestartDelay: Duration = .milliseconds(250)
  ) {
    self.fileExists = fileExists
    self.restartOrcaHandler = restartOrca
    self.scheduleSelfRelaunch = scheduleSelfRelaunch
    self.terminateSelf = terminateSelf
    self.selfRestartDelay = selfRestartDelay
  }

  /// Restarts the strictly allowlisted `service` and emits `ControlResponse.managedServiceRestarted`.
  /// For `.pinnaceHostSelf`, the response is emitted before termination so the client receives confirmation.
  func restart(_ service: ManagedServiceKind, reply: @escaping @Sendable (ControlResponse) -> Void) async {
    switch service {
    case .orca:
      guard fileExists(Self.orcaAppPath) else {
        let message = "\(Self.orcaAppPath) is not installed."
        log.error("Refused Orca restart: \(message, privacy: .public)")
        reply(.managedServiceRestarted(service: .orca, ok: false, message: message))
        return
      }
      log.notice("Restarting managed service: Orca")
      let outcome = await restartOrcaHandler()
      reply(.managedServiceRestarted(service: .orca, ok: outcome.ok, message: outcome.message))

    case .pinnaceHostSelf:
      guard fileExists(Self.pinnaceHostAppPath) else {
        let message = "\(Self.pinnaceHostAppPath) is not installed; refusing self-restart to preserve Keychain ACL path."
        log.error("Refused PinnaceHost self-restart: \(message, privacy: .public)")
        reply(.managedServiceRestarted(service: .pinnaceHostSelf, ok: false, message: message))
        return
      }

      let currentPID = ProcessInfo.processInfo.processIdentifier
      do {
        try scheduleSelfRelaunch(currentPID, Self.pinnaceHostAppPath)
      } catch {
        let message = "Failed to schedule relaunch of \(Self.pinnaceHostAppPath): \(error.localizedDescription)"
        log.error("PinnaceHost self-restart failed: \(message, privacy: .public)")
        reply(.managedServiceRestarted(service: .pinnaceHostSelf, ok: false, message: message))
        return
      }

      log.notice("Scheduling PinnaceHost self-restart from \(Self.pinnaceHostAppPath, privacy: .public)")
      reply(.managedServiceRestarted(
        service: .pinnaceHostSelf,
        ok: true,
        message: "Restarting PinnaceHost from \(Self.pinnaceHostAppPath)."
      ))
      try? await Task.sleep(for: selfRestartDelay)
      await terminateSelf()
    }
  }

  static let defaultRestartOrca: @Sendable () async -> (ok: Bool, message: String) = {
    let running = await MainActor.run {
      NSRunningApplication.runningApplications(withBundleIdentifier: orcaBundleIdentifier)
    }
    if !running.isEmpty {
      await MainActor.run {
        for app in running { _ = app.terminate() }
      }
      // Wait up to 5 seconds for graceful termination.
      for _ in 0..<50 {
        try? await Task.sleep(for: .milliseconds(100))
        let stillAlive = await MainActor.run {
          !NSRunningApplication.runningApplications(withBundleIdentifier: orcaBundleIdentifier).isEmpty
        }
        if !stillAlive { break }
      }
      let remaining = await MainActor.run {
        NSRunningApplication.runningApplications(withBundleIdentifier: orcaBundleIdentifier)
      }
      if !remaining.isEmpty {
        await MainActor.run {
          for app in remaining { _ = app.forceTerminate() }
        }
        for _ in 0..<20 {
          try? await Task.sleep(for: .milliseconds(100))
          let stillAlive = await MainActor.run {
            !NSRunningApplication.runningApplications(withBundleIdentifier: orcaBundleIdentifier).isEmpty
          }
          if !stillAlive { break }
        }
      }
    }

    let appURL = URL(filePath: orcaAppPath)
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    do {
      _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
      return (true, "Orca restarted from \(orcaAppPath).")
    } catch {
      return (false, "Failed to launch \(orcaAppPath): \(error.localizedDescription)")
    }
  }

  static let defaultScheduleSelfRelaunch: @Sendable (pid_t, String) throws -> Void = { pid, appPath in
    // Strictly relaunch `/Applications/PinnaceHost.app` without `-n` so LaunchServices keeps a single instance
    // and Keychain ACL binds to the canonical signed bundle path.
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = [
      "-c",
      "pid=\"$1\"; app=\"$2\"; i=0; while kill -0 \"$pid\" 2>/dev/null && [ \"$i\" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done; /usr/bin/open \"$app\"",
      "sh",
      String(pid),
      appPath,
    ]
    try process.run()
  }
}
