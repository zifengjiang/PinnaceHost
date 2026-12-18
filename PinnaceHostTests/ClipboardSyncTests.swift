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

  @Test("Image subscription pushes only to image subscribers, deduplicates, and avoids echo")
  func imageSyncPushesDeduplicatesAndDoesNotEcho() async throws {
    final class FakeRichPasteboard: @unchecked Sendable {
      struct State {
        var changeCount = 1
        var text: String?
        var image: ClipboardSync.ImagePayload?
        var fileURLs: [URL] = []
        var imageWrites: [(Data, String)] = []
      }

      private let state = Mutex(State())

      func changeCount() -> Int { state.withLock { $0.changeCount } }
      func text() -> String? { state.withLock { $0.text } }
      func image() -> ClipboardSync.ImagePayload? { state.withLock { $0.image } }
      func fileURLs() -> [URL] { state.withLock { $0.fileURLs } }

      func writeImage(_ data: Data, _ mime: String) -> Bool {
        state.withLock {
          $0.changeCount += 1
          $0.image = ClipboardSync.ImagePayload(mime: mime, data: data, width: 2, height: 2)
          $0.imageWrites.append((data, mime))
          return true
        }
      }

      func setExternalImage(_ image: ClipboardSync.ImagePayload?) {
        state.withLock {
          $0.changeCount += 1
          $0.image = image
        }
      }

      func setExternalFiles(_ urls: [URL]) {
        state.withLock {
          $0.changeCount += 1
          $0.fileURLs = urls
        }
      }

      func writesCount() -> Int { state.withLock { $0.imageWrites.count } }
    }

    let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
    let jpegHeader = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
    #expect(ClipboardSync.hasValidImageMagic(pngHeader, mime: "image/png"))
    #expect(!ClipboardSync.hasValidImageMagic(jpegHeader, mime: "image/png"))
    #expect(ClipboardSync.hasValidImageMagic(jpegHeader, mime: "image/jpeg"))

    let pasteboard = FakeRichPasteboard()
    let textSession = UUID()
    let imageSession = UUID()
    let fileSession = UUID()
    let queue = DispatchQueue(label: "test.clipboard.rich")
    struct EmittedBlob: Equatable, Sendable {
      var sessionID: UUID
      var blob: Blob
    }
    let emittedControls = Mutex<[EmittedEvent]>([])
    let emittedBlobs = Mutex<[EmittedBlob]>([])
    let pushedFiles = Mutex<[([URL], Set<UUID>)]>([])
    let (events, continuation) = AsyncStream.makeStream(of: Void.self)

    let sync = ClipboardSync(
      queue: queue,
      pollInterval: .milliseconds(15),
      maxImageBytes: 64,
      readChangeCount: { pasteboard.changeCount() },
      readString: { pasteboard.text() },
      writeString: { _ in },
      readImage: { pasteboard.image() },
      writeImage: { pasteboard.writeImage($0, $1) },
      readFileURLs: { pasteboard.fileURLs() },
      send: { response, recipient in
        emittedControls.withLock { $0.append(EmittedEvent(sessionID: recipient, response: response)) }
      },
      sendBlob: { blob, recipient in
        emittedBlobs.withLock { $0.append(EmittedBlob(sessionID: recipient, blob: blob)) }
        continuation.yield()
      },
      onClipboardFilesChanged: { urls, recipients in
        pushedFiles.withLock { $0.append((urls, recipients)) }
        continuation.yield()
      }
    )

    sync.subscribe(session: textSession)
    sync.subscribeImage(session: imageSession)
    sync.subscribeFiles(session: fileSession)
    queue.sync {}

    // External image pushes only to imageSession.
    let img1 = ClipboardSync.ImagePayload(mime: "image/png", data: pngHeader, width: 10, height: 10)
    pasteboard.setExternalImage(img1)
    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()

    let controls = emittedControls.withLock { $0 }
    let blobs = emittedBlobs.withLock { $0 }
    #expect(controls.count == 1)
    #expect(controls[0].sessionID == imageSession)
    guard case .clipboardImage(let info?) = controls[0].response else {
      Issue.record("Expected clipboardImage response")
      return
    }
    #expect(info.mime == "image/png")
    #expect(info.size == UInt32(pngHeader.count))
    #expect(blobs == [EmittedBlob(sessionID: imageSession, blob: .clipboardImage(id: info.id, data: pngHeader))])

    // Identical image changeCount bump does not re-emit.
    pasteboard.setExternalImage(img1)
    try await Task.sleep(for: .milliseconds(40))
    #expect(emittedControls.withLock { $0.count } == 1)

    // Oversized image returns nil on currentImage() and is not pushed.
    let huge = ClipboardSync.ImagePayload(mime: "image/png", data: pngHeader + Data(repeating: 1, count: 64))
    pasteboard.setExternalImage(huge)
    #expect(sync.currentImage() == nil)
    try await Task.sleep(for: .milliseconds(40))
    #expect(emittedControls.withLock { $0.count } == 1)

    // Incoming invalid magic or mismatched size is ignored.
    sync.prepareIncomingImage(ClipboardImageInfo(id: "up1", mime: "image/png", size: UInt32(jpegHeader.count)), from: imageSession)
    sync.receiveImageBlob(id: "up1", data: jpegHeader, from: imageSession)
    queue.sync {}
    #expect(pasteboard.writesCount() == 0)

    // Valid incoming image writes to pasteboard and does not echo back.
    sync.prepareIncomingImage(ClipboardImageInfo(id: "up2", mime: "image/jpeg", size: UInt32(jpegHeader.count)), from: imageSession)
    sync.receiveImageBlob(id: "up2", data: jpegHeader, from: imageSession)
    queue.sync {}
    #expect(pasteboard.writesCount() == 1)
    #expect(sync.currentImage()?.data == jpegHeader)
    try await Task.sleep(for: .milliseconds(45))
    #expect(emittedControls.withLock { $0.count } == 1)

    // File URL pasteboard change triggers file subscriber callback only for fileSession.
    let sampleURL = URL(fileURLWithPath: "/tmp/example.txt")
    pasteboard.setExternalFiles([sampleURL])
    _ = await iterator.next()
    let files = pushedFiles.withLock { $0 }
    #expect(files.count == 1)
    #expect(files[0].0 == [sampleURL])
    #expect(files[0].1 == [fileSession])

    sync.unsubscribe(session: textSession)
    sync.unsubscribe(session: imageSession)
    sync.unsubscribe(session: fileSession)
    queue.sync {}
  }
}
