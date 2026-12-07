import CoreGraphics
import Foundation
import PinnaceProtocol
import Synchronization
import Testing

@Suite("WindowSettler")
nonisolated struct WindowSettlerTests {
  /// Default session display snapshot: 590x1278 pt at 2x scale (= 1180x2556 physical pixels), with a 24 pt menu bar and
  /// 32 pt Dock strip (full display 590x1334 pt).
  private static let display = WindowSettler.DisplaySnapshot(
    areaBounds: CGRect(x: 1920, y: 24, width: 590, height: 1278),
    fullBounds: CGRect(x: 1920, y: 0, width: 590, height: 1334),
    menuBarHeight: 24,
    scale: 2
  )

  /// Test ②: Fake sample sequence (尺寸变 → 不变 → 不变) asserts `.windowSettled` is emitted only on the second
  /// consecutive identical `kCGWindowBounds` size, then stops sampling so subsequent identical samples do not re-emit.
  @Test("Emits windowSettled only on the second consecutive identical size")
  func emitsOnlyOnSecondConsecutiveIdenticalSize() async throws {
    let targetID: CGWindowID = 101
    let appPID: pid_t = 501
    let sessionID = UUID()

    // Sequence:
    // 1) 589x1278 (initial / changing size; already within 2 pt display tolerance so A, C, D all hold, only B is false)
    // 2) 590x1278 (尺寸变: size changed to 590x1278 — 1st sample at 590x1278; B is still false, must NOT emit)
    // 3) 590x1278 (不变: 2nd consecutive sample at 590x1278 — B becomes true, MUST emit here)
    // 4) 590x1278 (不变: extra sample — sampling must already have stopped, must NOT emit again)
    let sequence: [CGRect] = [
      CGRect(x: 1920, y: 24, width: 589, height: 1278),
      CGRect(x: 1920, y: 24, width: 590, height: 1278),
      CGRect(x: 1920, y: 24, width: 590, height: 1278),
      CGRect(x: 1920, y: 24, width: 590, height: 1278),
    ]

    struct State {
      var sampleCount = 0
      var emitted: [(sampleIndex: Int, sessionID: UUID, response: ControlResponse)] = []
    }
    let state = Mutex(State())
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)

    let settler = WindowSettler(
      pollInterval: .milliseconds(15),
      timeout: .seconds(1),
      sample: {
        let index = state.withLock { current -> Int in
          let idx = min(current.sampleCount, sequence.count - 1)
          current.sampleCount += 1
          return idx
        }
        return WindowSettler.EnvironmentSample(
          windows: [
            WindowSettler.WindowSample(id: targetID, ownerPID: appPID, bounds: sequence[index], isOnScreen: true)
          ],
          frontmostPID: appPID,
          display: Self.display
        )
      },
      send: { response, recipient in
        state.withLock { current in
          current.emitted.append((sampleIndex: current.sampleCount, sessionID: recipient, response: response))
        }
        continuation.yield()
      }
    )

    settler.subscribe(session: sessionID)
    settler.watch(windowID: targetID)

    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()

    // Allow a couple more poll intervals to verify sampling stopped after emitting once.
    try await Task.sleep(for: .milliseconds(50))

    let snapshot = state.withLock { $0 }
    #expect(snapshot.emitted.count == 1)
    #expect(snapshot.emitted[0].sampleIndex == 3)
    #expect(snapshot.emitted[0].sessionID == sessionID)
    #expect(snapshot.emitted[0].response == .windowSettled(id: targetID, width: 1180, height: 2556))
  }

  /// Test ③: Unsubscribed connections never receive `.windowSettled`, even when A–D all pass; when multiple sessions
  /// share the stage, only subscribed connections receive `.windowSettled`.
  @Test("Does not emit when unsubscribed, and sends only to subscribed sessions")
  func doesNotEmitWhenUnsubscribed() async throws {
    let targetID: CGWindowID = 202
    let appPID: pid_t = 601
    let officialClientID = UUID()
    let subscribedClientID = UUID()

    let emitted = Mutex<[(UUID, ControlResponse)]>([])

    let unsubscribedSettler = WindowSettler(
      pollInterval: .milliseconds(15),
      timeout: .milliseconds(120),
      sample: {
        WindowSettler.EnvironmentSample(
          windows: [
            WindowSettler.WindowSample(
              id: targetID,
              ownerPID: appPID,
              bounds: Self.display.areaBounds,
              isOnScreen: true
            )
          ],
          frontmostPID: appPID,
          display: Self.display
        )
      },
      send: { response, recipient in
        emitted.withLock { $0.append((recipient, response)) }
      }
    )

    // No session calls `subscribe(session:)` (simulating official 0.1.1 client `officialClientID`).
    _ = officialClientID
    unsubscribedSettler.watch(windowID: targetID)
    try await Task.sleep(for: .milliseconds(90))
    #expect(emitted.withLock { $0.isEmpty })

    // Now subscribe `subscribedClientID` only; `officialClientID` remains unsubscribed.
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)
    let mixedSettler = WindowSettler(
      pollInterval: .milliseconds(15),
      timeout: .seconds(1),
      sample: {
        WindowSettler.EnvironmentSample(
          windows: [
            WindowSettler.WindowSample(
              id: targetID,
              ownerPID: appPID,
              bounds: Self.display.areaBounds,
              isOnScreen: true
            )
          ],
          frontmostPID: appPID,
          display: Self.display
        )
      },
      send: { response, recipient in
        emitted.withLock { $0.append((recipient, response)) }
        continuation.yield()
      }
    )
    mixedSettler.subscribe(session: subscribedClientID)
    mixedSettler.watch(windowID: targetID)

    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()

    let results = emitted.withLock { $0 }
    #expect(results.count == 1)
    #expect(results[0].0 == subscribedClientID)
    #expect(results[0].0 != officialClientID)
    #expect(results[0].1 == .windowSettled(id: targetID, width: 1180, height: 2556))
  }

  /// Test ④: Target window belonging to a background app (`ownerPID != frontmostPID`) never emits `.windowSettled` and
  /// gives up once the timeout elapses.
  @Test("Does not emit when target window belongs to a background app")
  func doesNotEmitForBackgroundApp() async throws {
    let targetID: CGWindowID = 303
    let backgroundPID: pid_t = 701
    let frontmostPID: pid_t = 888
    let sessionID = UUID()

    let emitted = Mutex<[ControlResponse]>([])
    let (giveUps, continuation) = AsyncStream.makeStream(of: (CGWindowID, CGSize?, pid_t?).self)

    let settler = WindowSettler(
      pollInterval: .milliseconds(15),
      timeout: .milliseconds(90),
      sample: {
        WindowSettler.EnvironmentSample(
          windows: [
            WindowSettler.WindowSample(
              id: targetID,
              ownerPID: backgroundPID,
              bounds: Self.display.areaBounds,
              isOnScreen: true
            )
          ],
          frontmostPID: frontmostPID,
          display: Self.display
        )
      },
      onGiveUp: { id, lastSize, frontmost in
        continuation.yield((id, lastSize, frontmost))
      },
      send: { response, _ in
        emitted.withLock { $0.append(response) }
      }
    )

    settler.subscribe(session: sessionID)
    settler.watch(windowID: targetID)

    var iterator = giveUps.makeAsyncIterator()
    let giveUpRecord = try #require(await iterator.next())
    #expect(emitted.withLock { $0.isEmpty })
    #expect(giveUpRecord.0 == targetID)
    #expect(giveUpRecord.1 == Self.display.areaBounds.size)
    #expect(giveUpRecord.2 == frontmostPID)
  }

  /// Verifies Condition C's 2 pt tolerance (including full-screen display bounds) and the 500 ms per-target cooldown.
  @Test("Supports 2pt tolerance, full-screen bounds, and 500ms per-target deduplication")
  func toleranceFullScreenAndDeduplication() async throws {
    // 2 pt tolerance around areaBounds
    #expect(
      WindowSettler.matchesDisplayBounds(
        CGRect(x: 1922, y: 22, width: 588, height: 1280),
        display: Self.display,
        tolerance: 2.0
      )
    )
    // Native full-screen bounds covering the entire virtual display
    #expect(
      WindowSettler.matchesDisplayBounds(
        CGRect(x: 1920, y: 0, width: 590, height: 1334),
        display: Self.display,
        tolerance: 2.0
      )
    )
    // Bounds outside 2 pt tolerance are rejected
    #expect(
      !WindowSettler.matchesDisplayBounds(
        CGRect(x: 1920, y: 24, width: 585, height: 1278),
        display: Self.display,
        tolerance: 2.0
      )
    )

    // 500 ms per-target deduplication
    let targetID: CGWindowID = 404
    let appPID: pid_t = 901
    let sessionID = UUID()
    let clock = Mutex(ContinuousClock.now)
    let emitted = Mutex<[ControlResponse]>([])
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)

    let settler = WindowSettler(
      pollInterval: .milliseconds(10),
      timeout: .milliseconds(200),
      dedupInterval: .milliseconds(500),
      now: { clock.withLock { $0 } },
      sample: {
        WindowSettler.EnvironmentSample(
          windows: [
            WindowSettler.WindowSample(
              id: targetID,
              ownerPID: appPID,
              bounds: Self.display.fullBounds,
              isOnScreen: true
            )
          ],
          frontmostPID: appPID,
          display: Self.display
        )
      },
      send: { response, _ in
        emitted.withLock { $0.append(response) }
        continuation.yield()
      }
    )

    var iterator = events.makeAsyncIterator()
    settler.subscribe(session: sessionID)
    settler.watch(windowID: targetID)
    _ = await iterator.next()
    #expect(emitted.withLock { $0 } == [.windowSettled(id: targetID, width: 1180, height: 2668)])

    // Re-watching the same target 100 ms later (< 500 ms) must NOT emit a duplicate.
    clock.withLock { $0 += .milliseconds(100) }
    settler.watch(windowID: targetID)
    try await Task.sleep(for: .milliseconds(60))
    #expect(emitted.withLock { $0.count } == 1)

    // Advancing past 500 ms allows a new settle notification for the same target.
    clock.withLock { $0 += .milliseconds(450) }
    settler.watch(windowID: targetID)
    _ = await iterator.next()
    #expect(emitted.withLock { $0.count } == 2)
  }
}
