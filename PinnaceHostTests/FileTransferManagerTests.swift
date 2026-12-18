import CryptoKit
import Dispatch
import Foundation
import PinnaceProtocol
import Synchronization
import Testing

@Suite("FileTransferManager")
nonisolated struct FileTransferManagerTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PinnaceFileTransferTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  @Test("Sanitizes path traversal, hidden files, control characters, and long names")
  func sanitizesFileNames() {
    #expect(FileTransferManager.sanitizeFileName("../../etc/passwd") == "passwd")
    #expect(FileTransferManager.sanitizeFileName("folder\\sub\\report.pdf") == "report.pdf")
    #expect(FileTransferManager.sanitizeFileName("a/b/") == "b")
    #expect(FileTransferManager.sanitizeFileName("") == "file")
    #expect(FileTransferManager.sanitizeFileName(".") == "file")
    #expect(FileTransferManager.sanitizeFileName("..") == "file")
    #expect(FileTransferManager.sanitizeFileName("a/b/../..") == "file")
    #expect(FileTransferManager.sanitizeFileName(".secret") == "_.secret")
    #expect(FileTransferManager.sanitizeFileName("hello\u{0000}\nworld.txt") == "helloworld.txt")

    let longName = String(repeating: "a", count: 250) + ".png"
    let sanitized = FileTransferManager.sanitizeFileName(longName)
    #expect(sanitized.utf8.count <= 200)
    #expect(sanitized.hasSuffix(".png"))
  }

  @Test("Generates non-colliding destination URLs inside downloads directory")
  func deduplicatesDestinationURLs() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let first = FileTransferManager.uniqueDestinationURL(for: "photo.jpg", in: dir)
    #expect(first.lastPathComponent == "photo.jpg")
    #expect(first.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)

    try Data("1".utf8).write(to: first)
    let second = FileTransferManager.uniqueDestinationURL(for: "photo.jpg", in: dir)
    #expect(second.lastPathComponent == "photo (1).jpg")

    try Data("2".utf8).write(to: second)
    let third = FileTransferManager.uniqueDestinationURL(for: "photo.jpg", in: dir)
    #expect(third.lastPathComponent == "photo (2).jpg")
  }

  @Test("Streams multi-chunk upload to disk, verifies SHA-256, deduplicates, and notifies")
  func uploadStreamsChunksVerifiesHashAndNotifies() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Pre-create an existing file with the sanitized name to verify collision renaming.
    try Data("existing".utf8).write(to: dir.appendingPathComponent("note.txt"))

    let queue = DispatchQueue(label: "test.ft.upload")
    let sessionID = UUID()
    let responses = Mutex<[ControlResponse]>([])
    let notifications = Mutex<[(URL, String)]>([])

    let manager = FileTransferManager(
      queue: queue,
      downloadsDirectory: dir,
      maxFileSize: 1024 * 1024,
      maxChunkSize: 4096,
      defaultChunkSize: 1024,
      sendControl: { resp, _ in responses.withLock { $0.append(resp) } },
      sendBlob: { _, _ in },
      notifyReceived: { url, name in notifications.withLock { $0.append((url, name)) } }
    )

    let payload = Data((0..<2500).map { UInt8(truncatingIfNeeded: $0) })
    let digest = sha256Hex(payload)
    let info = FileTransferInfo(
      id: "up_1",
      name: "../../evil/note.txt",
      size: UInt64(payload.count),
      mime: "text/plain",
      sha256: digest,
      chunkSize: 1024
    )

    manager.startUpload(info, from: sessionID)
    manager.receiveChunk(transferID: "up_1", chunkIndex: 0, data: payload[0..<1024], from: sessionID)
    manager.receiveChunk(transferID: "up_1", chunkIndex: 1, data: payload[1024..<2048], from: sessionID)
    manager.receiveChunk(transferID: "up_1", chunkIndex: 2, data: payload[2048..<2500], from: sessionID)
    manager.finishUpload(id: "up_1", sha256: digest, from: sessionID)
    queue.sync {}

    let savedURL = dir.appendingPathComponent("note (1).txt")
    #expect(try Data(contentsOf: savedURL) == payload)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    #expect(remaining.sorted() == ["note (1).txt", "note.txt"])

    let notified = notifications.withLock { $0 }
    #expect(notified.count == 1)
    #expect(notified[0].0.standardizedFileURL == savedURL.standardizedFileURL)
    #expect(notified[0].1 == "note (1).txt")

    let sent = responses.withLock { $0 }
    #expect(sent.contains(.fileTransferAck(id: "up_1", accepted: true, reason: nil)))
    #expect(sent.contains(.fileTransferProgress(id: "up_1", bytesTransferred: 2500)))
    #expect(sent.contains(.fileTransferCompleted(id: "up_1", savedPath: savedURL.path, sha256: digest)))
  }

  @Test("Rejects oversized uploads, bad checksums, out-of-order chunks, and cleans temp files on cancel or end")
  func enforcesLimitsAndCleansTempFiles() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let queue = DispatchQueue(label: "test.ft.errors")
    let sessionID = UUID()
    let responses = Mutex<[ControlResponse]>([])

    let manager = FileTransferManager(
      queue: queue,
      downloadsDirectory: dir,
      maxFileSize: 100,
      maxChunkSize: 64,
      defaultChunkSize: 32,
      sendControl: { resp, _ in responses.withLock { $0.append(resp) } },
      sendBlob: { _, _ in }
    )

    // Oversized file refused at start.
    manager.startUpload(FileTransferInfo(id: "too_big", name: "big.bin", size: 101, chunkSize: 32), from: sessionID)
    queue.sync {}
    #expect(responses.withLock { $0.last } == .fileTransferAck(id: "too_big", accepted: false, reason: "file exceeds size limit"))

    // Out-of-order chunk fails and cleans temp file.
    manager.startUpload(FileTransferInfo(id: "ooo", name: "ooo.bin", size: 10, chunkSize: 32), from: sessionID)
    manager.receiveChunk(transferID: "ooo", chunkIndex: 1, data: Data(count: 10), from: sessionID)
    queue.sync {}
    #expect(responses.withLock { $0.last } == .fileTransferFailed(id: "ooo", reason: "unexpected chunk index"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

    // Bad SHA-256 deletes temp file and does not publish destination.
    manager.startUpload(FileTransferInfo(id: "bad_sha", name: "a.bin", size: 4, chunkSize: 32), from: sessionID)
    manager.receiveChunk(transferID: "bad_sha", chunkIndex: 0, data: Data([1, 2, 3, 4]), from: sessionID)
    manager.finishUpload(id: "bad_sha", sha256: String(repeating: "00", count: 32), from: sessionID)
    queue.sync {}
    #expect(responses.withLock { $0.last } == .fileTransferFailed(id: "bad_sha", reason: "checksum mismatch"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

    // Cancel removes in-progress temp file.
    manager.startUpload(FileTransferInfo(id: "cancel_me", name: "b.bin", size: 10, chunkSize: 32), from: sessionID)
    manager.receiveChunk(transferID: "cancel_me", chunkIndex: 0, data: Data([1, 2, 3]), from: sessionID)
    manager.cancel(id: "cancel_me", from: sessionID)
    queue.sync {}
    #expect(responses.withLock { $0.last } == .fileTransferFailed(id: "cancel_me", reason: "cancelled"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

    // sessionEnded removes all in-flight temp files.
    manager.startUpload(FileTransferInfo(id: "orphan", name: "c.bin", size: 10, chunkSize: 32), from: sessionID)
    manager.receiveChunk(transferID: "orphan", chunkIndex: 0, data: Data([1, 2, 3]), from: sessionID)
    manager.sessionEnded(sessionID: sessionID)
    queue.sync {}
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
  }

  @Test("Serves host files from clipboard or Finder fallback and streams chunks to client")
  func servesAndStreamsHostFiles() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let sampleURL = dir.appendingPathComponent("hello.bin")
    let payload = Data((0..<2600).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    try payload.write(to: sampleURL)
    let subdir = dir.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)

    let queue = DispatchQueue(label: "test.ft.download")
    let sessionID = UUID()
    let controls = Mutex<[ControlResponse]>([])
    let chunks = Mutex<[Blob]>([])
    let (doneStream, doneContinuation) = AsyncStream.makeStream(of: Void.self)

    let manager = FileTransferManager(
      queue: queue,
      downloadsDirectory: dir,
      maxFileSize: 1024 * 1024,
      maxChunkSize: 4096,
      defaultChunkSize: 1024,
      readClipboardFileURLs: { [] },
      readSelectedFinderFileURLs: { [subdir, sampleURL] },
      sendControl: { resp, _ in
        controls.withLock { $0.append(resp) }
        if case .fileTransferCompleted = resp { doneContinuation.yield() }
      },
      sendBlob: { blob, _ in chunks.withLock { $0.append(blob) } }
    )

    manager.fetchHostFiles(for: sessionID)
    queue.sync {}

    guard case .hostFiles(let offered)? = controls.withLock({ $0.first }) else {
      Issue.record("Expected hostFiles response")
      return
    }
    #expect(offered.count == 1)
    #expect(offered[0].name == "hello.bin")
    #expect(offered[0].size == UInt64(payload.count))
    let offeredID = offered[0].id

    manager.requestHostFile(id: offeredID, for: sessionID)
    var iterator = doneStream.makeAsyncIterator()
    _ = await iterator.next()

    let receivedControls = controls.withLock { $0 }
    #expect(receivedControls.contains(where: {
      if case .fileTransferStart(let file) = $0 { return file.id == offeredID && file.size == UInt64(payload.count) }
      return false
    }))
    let expectedSHA = sha256Hex(payload)
    #expect(receivedControls.contains(.fileTransferCompleted(id: offeredID, savedPath: nil, sha256: expectedSHA)))

    let sentBlobs = chunks.withLock { $0 }
    #expect(sentBlobs.count == 3)
    var reassembled = Data()
    for (idx, blob) in sentBlobs.enumerated() {
      guard case .fileChunk(let id, let chunkIndex, let data) = blob else {
        Issue.record("Expected fileChunk blob")
        return
      }
      #expect(id == offeredID)
      #expect(chunkIndex == UInt32(idx))
      reassembled.append(data)
    }
    #expect(reassembled == payload)
  }
}
