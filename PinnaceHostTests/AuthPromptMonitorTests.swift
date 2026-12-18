import CoreGraphics
import Dispatch
import Foundation
import PinnaceProtocol
import Synchronization
import Testing

@Suite("AuthPromptMonitor")
nonisolated struct AuthPromptMonitorTests {
  private struct Emitted: Equatable, Sendable {
    var sessionID: UUID
    var response: ControlResponse
  }

  private func sampleCandidate(
    pid: pid_t = 9001,
    windowID: CGWindowID = 101,
    kind: AuthPromptKind = .touchID,
    appName: String = "SecurityAgent",
    bundleID: String? = "com.apple.SecurityAgent",
    reason: String? = "Install helper",
    hasSecureTextField: Bool = false,
    hasPasswordFallbackButton: Bool = true
  ) -> AuthPromptMonitor.PromptCandidate {
    AuthPromptMonitor.PromptCandidate(
      pid: pid,
      windowID: windowID,
      kind: kind,
      appName: appName,
      bundleID: bundleID,
      reason: reason,
      hasSecureTextField: hasSecureTextField,
      hasPasswordFallbackButton: hasPasswordFallbackButton,
      fingerprint: "\(pid):\(windowID):\(bundleID ?? appName)"
    )
  }

  @Test("Classification rules distinguish SecurityAgent, CoreServicesUIAgent, Safari/Passwords, and sudo")
  func classificationRules() {
    #expect(AuthPromptMonitor.classify(
      bundleID: "com.apple.CoreServicesUIAgent",
      appName: "CoreServicesUIAgent",
      reasonText: "sudo wants to use Touch ID",
      hasSecureTextField: false,
      hasPasswordFallbackButton: true
    ) == .sudo)

    #expect(AuthPromptMonitor.classify(
      bundleID: "com.apple.CoreServicesUIAgent",
      appName: "CoreServicesUIAgent",
      reasonText: "Touch ID to unlock System Settings",
      hasSecureTextField: false,
      hasPasswordFallbackButton: true
    ) == .touchID)

    #expect(AuthPromptMonitor.classify(
      bundleID: "com.apple.SecurityAgent",
      appName: "SecurityAgent",
      reasonText: "Enter password to allow changes",
      hasSecureTextField: true,
      hasPasswordFallbackButton: false
    ) == .password)

    #expect(AuthPromptMonitor.classify(
      bundleID: "com.apple.Safari",
      appName: "Safari",
      reasonText: "View saved passwords",
      hasSecureTextField: true,
      hasPasswordFallbackButton: false
    ) == .safariPasswords)

    #expect(AuthPromptMonitor.classify(
      bundleID: "com.apple.Passwords",
      appName: "Passwords",
      reasonText: nil,
      hasSecureTextField: false,
      hasPasswordFallbackButton: true
    ) == .safariPasswords)
  }

  @Test("Subscribing pushes detected prompts once, deduplicates polls, and notifies dismissal")
  func subscriptionAndDedupLifecycle() async throws {
    let queue = DispatchQueue(label: "test.authPrompt.lifecycle")
    let currentCandidate = Mutex<AuthPromptMonitor.PromptCandidate?>(nil)
    let emitted = Mutex<[Emitted]>([])
    let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    let sessionA = UUID()
    let sessionB = UUID()

    let monitor = AuthPromptMonitor(
      queue: queue,
      pollInterval: .milliseconds(15),
      detectPrompt: { currentCandidate.withLock { $0 } },
      performAction: { _ in AuthPromptMonitor.ActionOutcome(ok: true, reason: nil, dismissed: true) },
      send: { response, sessionID in
        emitted.withLock { $0.append(Emitted(sessionID: sessionID, response: response)) }
        continuation.yield()
      },
      makeID: { "prompt-1" }
    )

    // Unsubscribed sessions never receive detections.
    currentCandidate.withLock { $0 = sampleCandidate() }
    try await Task.sleep(for: .milliseconds(35))
    #expect(emitted.withLock { $0.isEmpty })

    // Subscribing detects immediately and pushes once.
    monitor.subscribe(session: sessionA)
    var iterator = stream.makeAsyncIterator()
    _ = await iterator.next()
    try await Task.sleep(for: .milliseconds(50))

    let firstBatch = emitted.withLock { $0 }
    #expect(firstBatch.count == 1)
    #expect(firstBatch[0].sessionID == sessionA)
    guard case .authPromptDetected(let prompt) = firstBatch[0].response else {
      Issue.record("Expected authPromptDetected")
      return
    }
    #expect(prompt.id == "prompt-1")
    #expect(prompt.kind == .touchID)
    #expect(prompt.appName == "SecurityAgent")

    // Late subscriber receives the already-active prompt immediately; sessionB was never subscribed so not notified.
    let sessionC = UUID()
    monitor.subscribe(session: sessionC)
    _ = await iterator.next()
    #expect(emitted.withLock { $0.last?.sessionID } == sessionC)
    #expect(emitted.withLock { $0.allSatisfy { $0.sessionID != sessionB } })

    // Clearing the prompt causes authPromptDismissed after threshold polls.
    currentCandidate.withLock { $0 = nil }
    _ = await iterator.next()
    _ = await iterator.next()
    let dismissedEvents = emitted.withLock { $0.suffix(2) }
    #expect(dismissedEvents.allSatisfy { $0.response == .authPromptDismissed(id: "prompt-1") })

    monitor.unsubscribe(session: sessionA)
    monitor.unsubscribe(session: sessionC)
    queue.sync {}
  }

  @Test("authPromptRespond delegates approval/cancel, handles stale IDs, and never leaks password in replies")
  func responseHandlingAndSecretSafety() async throws {
    let queue = DispatchQueue(label: "test.authPrompt.respond")
    let candidate = sampleCandidate(hasSecureTextField: false, hasPasswordFallbackButton: true)
    let currentCandidate = Mutex<AuthPromptMonitor.PromptCandidate?>(candidate)
    let emitted = Mutex<[Emitted]>([])
    let replies = Mutex<[ControlResponse]>([])
    let capturedPasswords = Mutex<[String?]>([])
    let secret = "SuperSecret-Passw0rd!"

    let monitor = AuthPromptMonitor(
      queue: queue,
      pollInterval: .milliseconds(25),
      detectPrompt: { currentCandidate.withLock { $0 } },
      performAction: { action in
        switch action {
        case .approve(_, let password):
          capturedPasswords.withLock { $0.append(password) }
          if let password, !password.isEmpty {
            currentCandidate.withLock { $0 = nil }
            return AuthPromptMonitor.ActionOutcome(ok: true, reason: nil, dismissed: true)
          }
          return AuthPromptMonitor.ActionOutcome(
            ok: false,
            reason: "A password is required to complete this dialog.",
            dismissed: false
          )
        case .cancel:
          currentCandidate.withLock { $0 = nil }
          return AuthPromptMonitor.ActionOutcome(ok: true, reason: nil, dismissed: true)
        }
      },
      send: { response, sessionID in
        emitted.withLock { $0.append(Emitted(sessionID: sessionID, response: response)) }
      },
      makeID: { "prompt-42" }
    )

    let sessionID = UUID()
    monitor.subscribe(session: sessionID)
    queue.sync {}

    // Stale/unknown prompt ID is rejected cleanly.
    await monitor.respond(id: "stale-id", approved: true, password: secret) { resp in
      replies.withLock { $0.append(resp) }
    }
    #expect(replies.withLock { $0.last } == .authPromptResult(
      id: "stale-id", ok: false, reason: "Authentication prompt is no longer active."
    ))

    // Approval without password returns honest failure reason without dismissing.
    await monitor.respond(id: "prompt-42", approved: true, password: nil) { resp in
      replies.withLock { $0.append(resp) }
    }
    #expect(replies.withLock { $0.last } == .authPromptResult(
      id: "prompt-42", ok: false, reason: "A password is required to complete this dialog."
    ))

    // Approval with password succeeds, passes secret to action only, emits dismissed + result, and never leaks secret.
    await monitor.respond(id: "prompt-42", approved: true, password: secret) { resp in
      replies.withLock { $0.append(resp) }
    }
    queue.sync {}

    #expect(capturedPasswords.withLock { $0 } == [nil, secret])
    #expect(replies.withLock { $0.last } == .authPromptResult(id: "prompt-42", ok: true, reason: nil))
    #expect(emitted.withLock { $0.contains(Emitted(sessionID: sessionID, response: .authPromptDismissed(id: "prompt-42"))) })

    let allText = replies.withLock { $0 }.map { String(describing: $0) }.joined(separator: "\n")
    #expect(!allText.contains(secret))

    monitor.unsubscribe(session: sessionID)
    queue.sync {}
  }
}
