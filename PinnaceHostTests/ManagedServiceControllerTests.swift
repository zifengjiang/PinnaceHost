import Foundation
import PinnaceProtocol
import Synchronization
import Testing

@Suite("ManagedServiceController")
nonisolated struct ManagedServiceControllerTests {
  @Test("Orca restart succeeds when installed and fails cleanly when missing")
  func orcaRestartAllowlist() async {
    let installed = Mutex(true)
    let orcaCalls = Mutex(0)
    let replies = Mutex<[ControlResponse]>([])

    let controller = ManagedServiceController(
      fileExists: { path in
        #expect(path == ManagedServiceController.orcaAppPath)
        return installed.withLock { $0 }
      },
      restartOrca: {
        orcaCalls.withLock { $0 += 1 }
        return (true, "Orca restarted.")
      }
    )

    await controller.restart(.orca) { response in
      replies.withLock { $0.append(response) }
    }
    #expect(orcaCalls.withLock { $0 } == 1)
    #expect(replies.withLock { $0 } == [
      .managedServiceRestarted(service: .orca, ok: true, message: "Orca restarted."),
    ])

    installed.withLock { $0 = false }
    await controller.restart(.orca) { response in
      replies.withLock { $0.append(response) }
    }
    #expect(orcaCalls.withLock { $0 } == 1)
    #expect(replies.withLock { $0.last } == .managedServiceRestarted(
      service: .orca,
      ok: false,
      message: "/Applications/Orca.app is not installed."
    ))
  }

  @Test("PinnaceHost self-restart requires /Applications/PinnaceHost.app and replies before terminating")
  func pinnaceHostSelfRestartEnforcesCanonicalPathAndOrder() async {
    let timeline = Mutex<[String]>([])
    let scheduledPaths = Mutex<[String]>([])
    let replies = Mutex<[ControlResponse]>([])

    let controller = ManagedServiceController(
      fileExists: { path in path == ManagedServiceController.pinnaceHostAppPath },
      scheduleSelfRelaunch: { _, appPath in
        scheduledPaths.withLock { $0.append(appPath) }
        timeline.withLock { $0.append("scheduled") }
      },
      terminateSelf: {
        timeline.withLock { $0.append("terminated") }
      },
      selfRestartDelay: .milliseconds(10)
    )

    await controller.restart(.pinnaceHostSelf) { response in
      replies.withLock { $0.append(response) }
      timeline.withLock { $0.append("replied") }
    }

    #expect(scheduledPaths.withLock { $0 } == ["/Applications/PinnaceHost.app"])
    #expect(timeline.withLock { $0 } == ["scheduled", "replied", "terminated"])
    #expect(replies.withLock { $0 } == [
      .managedServiceRestarted(
        service: .pinnaceHostSelf,
        ok: true,
        message: "Restarting PinnaceHost from /Applications/PinnaceHost.app."
      ),
    ])

    // Refuses self-restart if /Applications/PinnaceHost.app is absent (Keychain ACL protection).
    let missingTimeline = Mutex<[String]>([])
    let missingReplies = Mutex<[ControlResponse]>([])
    let refusingController = ManagedServiceController(
      fileExists: { _ in false },
      scheduleSelfRelaunch: { _, _ in
        missingTimeline.withLock { $0.append("scheduled") }
      },
      terminateSelf: {
        missingTimeline.withLock { $0.append("terminated") }
      },
      selfRestartDelay: .milliseconds(10)
    )

    await refusingController.restart(.pinnaceHostSelf) { response in
      missingReplies.withLock { $0.append(response) }
    }
    #expect(missingTimeline.withLock { $0.isEmpty })
    #expect(missingReplies.withLock { $0 } == [
      .managedServiceRestarted(
        service: .pinnaceHostSelf,
        ok: false,
        message: "/Applications/PinnaceHost.app is not installed; refusing self-restart to preserve Keychain ACL path."
      ),
    ])
  }
}
