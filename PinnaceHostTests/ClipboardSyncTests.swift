import Dispatch
import Foundation
import PinnaceProtocol
import Synchronization
import Testing

@Suite("ClipboardSync")
nonisolated struct ClipboardSyncTests {
  private struct EmittedEvent: Equatable, Sendable {
    var sessionID: UUID
    var response: ControlResponse
  }

  private final class FakePasteboard: @unchecked Sendable {
    struct State {
      var changeCount = 0
      var text: String?
      var writes: [String] = []
      var pollReads = 0
    }

    private let state: Mutex<State>

    init(changeCount: Int = 0, text: String? = nil) {
      self.state = Mutex(State(changeCount: changeCount, text: text))
    }

    func readChangeCount() -> Int {
      state.withLock {
        $0.pollReads += 1
        return $0.changeCount
      }
    }

    func readString() -> String? {
      state.withLock { $0.text }
    }

    func writeString(_ newText: String) {
      state.withLock {
        $0.changeCount += 1
        $0.text = newText
        $0.writes.append(newText)
      }
    }

    func setExternal(text: String?) {
      state.withLock {
        $0.changeCount += 1
        $0.text = text
      }
    }

    func snapshot() -> State {
      state.withLock { $0 }
    }
  }

  @Test("Does not push on subscribe, pushes on text change, and deduplicates identical text")
  func subscribePushesOnlyOnChangedText() async throws {
    let pasteboard = FakePasteboard(changeCount: 1, text: "initial")
    let sessionID = UUID()
    let otherID = UUID()
    let queue = DispatchQueue(label: "test.clipboard.dedup")
    let emitted = Mutex<[EmittedEvent]>([])
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)

    let sync = ClipboardSync(
      queue: queue,
      pollInterval: .milliseconds(15),
      readChangeCount: { pasteboard.readChangeCount() },
      readString: { pasteboard.readString() },
      writeString: { pasteboard.writeString($0) },
      send: { response, recipient in
        emitted.withLock { $0.append(EmittedEvent(sessionID: recipient, response: response)) }
        continuation.yield()
      }
    )

    sync.subscribe(session: sessionID)
    queue.sync {}
    // Subscribing must not push the existing pasteboard contents immediately.
    try await Task.sleep(for: .milliseconds(40))
    #expect(emitted.withLock { $0.isEmpty })

    // External change pushes once to subscribed session only.
    pasteboard.setExternal(text: "hello")
    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()
    #expect(emitted.withLock { $0 } == [EmittedEvent(sessionID: sessionID, response: .clipboard(text: "hello"))])
    #expect(emitted.withLock { $0.allSatisfy { $0.sessionID != otherID } })

    // Changing changeCount with identical text does not push again.
    pasteboard.setExternal(text: "hello")
    try await Task.sleep(for: .milliseconds(45))
    #expect(emitted.withLock { $0.count } == 1)

    // Changing to empty or nil does not push.
    pasteboard.setExternal(text: "")
    try await Task.sleep(for: .milliseconds(45))
    pasteboard.setExternal(text: nil)
    try await Task.sleep(for: .milliseconds(45))
    #expect(emitted.withLock { $0.count } == 1)

    // Changing to new text pushes again.
    pasteboard.setExternal(text: "world")
    _ = await iterator.next()
    #expect(emitted.withLock { $0 } == [
      EmittedEvent(sessionID: sessionID, response: .clipboard(text: "hello")),
      EmittedEvent(sessionID: sessionID, response: .clipboard(text: "world")),
    ])

    sync.unsubscribe(session: sessionID)
    queue.sync {}
  }

  @Test("write(text:) updates pasteboard and polling does not echo it back")
  func writeDoesNotEchoBack() async throws {
    let pasteboard = FakePasteboard(changeCount: 1, text: "initial")
    let sessionID = UUID()
    let queue = DispatchQueue(label: "test.clipboard.echo")
    let emitted = Mutex<[EmittedEvent]>([])

    let sync = ClipboardSync(
      queue: queue,
      pollInterval: .milliseconds(15),
      readChangeCount: { pasteboard.readChangeCount() },
      readString: { pasteboard.readString() },
      writeString: { pasteboard.writeString($0) },
      send: { response, recipient in
        emitted.withLock { $0.append(EmittedEvent(sessionID: recipient, response: response)) }
      }
    )

    sync.subscribe(session: sessionID)
    sync.write(text: "from-phone")
    queue.sync {}

    #expect(pasteboard.snapshot().writes == ["from-phone"])
    #expect(sync.currentText() == "from-phone")

    try await Task.sleep(for: .milliseconds(60))
    #expect(emitted.withLock { $0.isEmpty })

    sync.unsubscribe(session: sessionID)
    queue.sync {}
  }

  @Test("Oversized text is neither pushed nor returned by currentText()")
  func oversizedTextIsIgnored() async throws {
    let pasteboard = FakePasteboard(changeCount: 1, text: "ok")
    let sessionID = UUID()
    let queue = DispatchQueue(label: "test.clipboard.limit")
    let emitted = Mutex<[EmittedEvent]>([])
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)

    let sync = ClipboardSync(
      queue: queue,
      pollInterval: .milliseconds(15),
      readChangeCount: { pasteboard.readChangeCount() },
      readString: { pasteboard.readString() },
      writeString: { pasteboard.writeString($0) },
      send: { response, recipient in
        emitted.withLock { $0.append(EmittedEvent(sessionID: recipient, response: response)) }
        continuation.yield()
      }
    )

    #expect(sync.currentText() == "ok")

    let exactLimit = String(repeating: "a", count: 262_144)
    let overLimit = String(repeating: "a", count: 262_145)

    // write(text:) ignores payloads above 262,144 UTF-8 bytes.
    sync.write(text: overLimit)
    queue.sync {}
    #expect(pasteboard.snapshot().writes.isEmpty)

    // External pasteboard over limit returns nil from currentText() and is not pushed.
    sync.subscribe(session: sessionID)
    queue.sync {}
    pasteboard.setExternal(text: overLimit)
    #expect(sync.currentText() == nil)
    try await Task.sleep(for: .milliseconds(45))
    #expect(emitted.withLock { $0.isEmpty })

    // Exact 262,144-byte UTF-8 text is allowed in both currentText() and push.
    pasteboard.setExternal(text: exactLimit)
    #expect(sync.currentText() == exactLimit)
    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()
    #expect(emitted.withLock { $0 } == [EmittedEvent(sessionID: sessionID, response: .clipboard(text: exactLimit))])

    sync.unsubscribe(session: sessionID)
    queue.sync {}
  }

  @Test("Unsubscribed sessions stop receiving updates and polling stops when empty")
  func unsubscribeStopsUpdatesAndPolling() async throws {
    let pasteboard = FakePasteboard(changeCount: 1, text: "initial")
    let sessionA = UUID()
    let sessionB = UUID()
    let queue = DispatchQueue(label: "test.clipboard.unsub")
    let emitted = Mutex<[EmittedEvent]>([])
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)

    let sync = ClipboardSync(
      queue: queue,
      pollInterval: .milliseconds(15),
      readChangeCount: { pasteboard.readChangeCount() },
      readString: { pasteboard.readString() },
      writeString: { pasteboard.writeString($0) },
      send: { response, recipient in
        emitted.withLock { $0.append(EmittedEvent(sessionID: recipient, response: response)) }
        continuation.yield()
      }
    )

    sync.subscribe(session: sessionA)
    sync.subscribe(session: sessionB)
    queue.sync {}

    sync.unsubscribe(session: sessionA)
    queue.sync {}

    pasteboard.setExternal(text: "only-b")
    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()
    #expect(emitted.withLock { $0 } == [EmittedEvent(sessionID: sessionB, response: .clipboard(text: "only-b"))])

    sync.unsubscribe(session: sessionB)
    queue.sync {}

    let readsAfterUnsubscribe = pasteboard.snapshot().pollReads
    pasteboard.setExternal(text: "nobody-listening")
    try await Task.sleep(for: .milliseconds(60))
    #expect(emitted.withLock { $0.count } == 1)
    #expect(pasteboard.snapshot().pollReads == readsAfterUnsubscribe)
  }
}
