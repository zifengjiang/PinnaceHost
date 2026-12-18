import AppKit
import ApplicationServices
import CryptoKit
import Dispatch
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol
import UniformTypeIdentifiers

private nonisolated let log = Logger.host("FileTransfer")

/// Streams bidirectional chunked file transfers over `RelayChannel.blob` (`Blob.fileChunk`) paired with control
/// handshakes, saving phone uploads safely into `~/Downloads/Veil/` and serving clipboard/Finder-selected Mac files.
nonisolated final class FileTransferManager: @unchecked Sendable {
  static let defaultMaxFileSize: UInt64 = Relay.maxFileTransferSize
  static let defaultMaxChunkSize: Int = Relay.maxFileChunkSize
  static let defaultChunkSize: Int = Relay.defaultFileChunkSize
  static let defaultMaxConcurrentPerSession = 4
  static let progressIntervalBytes: UInt64 = 1 << 20
  static let maxOfferedFiles = 20

  private struct TransferKey: Hashable, Sendable {
    var sessionID: UUID
    var id: String
  }

  private struct IncomingTransfer {
    var info: FileTransferInfo
    var sanitizedName: String
    var tempURL: URL
    var handle: FileHandle
    var nextChunkIndex: UInt32
    var receivedBytes: UInt64
    var lastProgressBytes: UInt64
    var expectedSHA256: String?
    var hasher: SHA256
  }

  private let queue: DispatchQueue
  private let fileManager: FileManager
  private let downloadsDirectory: URL
  private let maxFileSize: UInt64
  private let maxChunkSize: Int
  private let defaultChunkSize: Int
  private let maxConcurrentPerSession: Int
  private let readClipboardFileURLs: @Sendable () -> [URL]
  private let readSelectedFinderFileURLs: @Sendable () -> [URL]
  private let sendControl: @Sendable (ControlResponse, UUID) -> Void
  private let sendBlob: @Sendable (Blob, UUID) -> Void
  private let notifyReceived: @Sendable (URL, String) -> Void

  private var incoming: [TransferKey: IncomingTransfer] = [:]
  private var outgoing: [TransferKey: Task<Void, Never>] = [:]
  private var offeredFiles: [UUID: [String: URL]] = [:]
  private var offeredIDsByPath: [UUID: [String: String]] = [:]

  init(
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.fileTransfer", qos: .utility),
    fileManager: FileManager = .default,
    downloadsDirectory: URL = FileTransferManager.defaultDownloadsDirectory(),
    maxFileSize: UInt64 = FileTransferManager.defaultMaxFileSize,
    maxChunkSize: Int = FileTransferManager.defaultMaxChunkSize,
    defaultChunkSize: Int = FileTransferManager.defaultChunkSize,
    maxConcurrentPerSession: Int = FileTransferManager.defaultMaxConcurrentPerSession,
    readClipboardFileURLs: @escaping @Sendable () -> [URL] = ClipboardSync.defaultReadFileURLs,
    readSelectedFinderFileURLs: @escaping @Sendable () -> [URL] = FileTransferManager.defaultReadSelectedFinderFileURLs,
    sendControl: @escaping @Sendable (ControlResponse, UUID) -> Void,
    sendBlob: @escaping @Sendable (Blob, UUID) -> Void,
    notifyReceived: @escaping @Sendable (URL, String) -> Void = { _, _ in }
  ) {
    self.queue = queue
    self.fileManager = fileManager
    self.downloadsDirectory = downloadsDirectory.standardizedFileURL
    self.maxFileSize = maxFileSize
    self.maxChunkSize = maxChunkSize
    self.defaultChunkSize = min(max(1, defaultChunkSize), maxChunkSize)
    self.maxConcurrentPerSession = maxConcurrentPerSession
    self.readClipboardFileURLs = readClipboardFileURLs
    self.readSelectedFinderFileURLs = readSelectedFinderFileURLs
    self.sendControl = sendControl
    self.sendBlob = sendBlob
    self.notifyReceived = notifyReceived
  }

  static func defaultDownloadsDirectory() -> URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/Veil", isDirectory: true)
  }

  // MARK: - Phone -> Mac Upload

  func startUpload(_ file: FileTransferInfo, from sessionID: UUID) {
    queue.async { [self] in
      let key = TransferKey(sessionID: sessionID, id: file.id)
      guard TransferID.isValid(file.id) else {
        return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "invalid transfer id"), sessionID)
      }
      guard incoming[key] == nil else {
        return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "transfer already active"), sessionID)
      }
      let activeCount = incoming.keys.count(where: { $0.sessionID == sessionID })
      guard activeCount < maxConcurrentPerSession else {
        return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "too many concurrent transfers"), sessionID)
      }
      guard file.size <= maxFileSize else {
        return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "file exceeds size limit"), sessionID)
      }
      guard file.chunkSize >= 1, Int(file.chunkSize) <= maxChunkSize else {
        return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "invalid chunk size"), sessionID)
      }
      let normalizedSHA: String?
      if let rawSHA = file.sha256 {
        guard let valid = Self.normalizedSHA256(rawSHA) else {
          return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "invalid sha256"), sessionID)
        }
        normalizedSHA = valid
      } else {
        normalizedSHA = nil
      }

      let sanitized = Self.sanitizeFileName(file.name)
      do {
        try fileManager.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        let tempName = ".partial-\(sessionID.uuidString.prefix(8))-\(file.id).tmp"
        let tempURL = downloadsDirectory.appendingPathComponent(tempName, isDirectory: false)
        if fileManager.fileExists(atPath: tempURL.path) {
          try? fileManager.removeItem(at: tempURL)
        }
        guard fileManager.createFile(atPath: tempURL.path, contents: nil) else {
          return sendControl(.fileTransferAck(id: file.id, accepted: false, reason: "cannot create destination file"), sessionID)
        }
        let handle = try FileHandle(forWritingTo: tempURL)
        incoming[key] = IncomingTransfer(
          info: file,
          sanitizedName: sanitized,
          tempURL: tempURL,
          handle: handle,
          nextChunkIndex: 0,
          receivedBytes: 0,
          lastProgressBytes: 0,
          expectedSHA256: normalizedSHA,
          hasher: SHA256()
        )
        sendControl(.fileTransferAck(id: file.id, accepted: true, reason: nil), sessionID)
      } catch {
        log.error("Failed to start upload \(file.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        sendControl(.fileTransferAck(id: file.id, accepted: false, reason: error.localizedDescription), sessionID)
      }
    }
  }

  func receiveChunk(transferID: String, chunkIndex: UInt32, data: Data, from sessionID: UUID) {
    queue.async { [self] in
      let key = TransferKey(sessionID: sessionID, id: transferID)
      guard var transfer = incoming[key] else { return }
      guard chunkIndex == transfer.nextChunkIndex else {
        return failIncoming(key: key, transfer: transfer, reason: "unexpected chunk index")
      }
      guard data.count <= Int(transfer.info.chunkSize), data.count <= maxChunkSize else {
        return failIncoming(key: key, transfer: transfer, reason: "chunk exceeds limit")
      }
      if data.isEmpty && transfer.info.size > 0 {
        return failIncoming(key: key, transfer: transfer, reason: "empty chunk")
      }
      let nextBytes = transfer.receivedBytes + UInt64(data.count)
      guard nextBytes <= transfer.info.size else {
        return failIncoming(key: key, transfer: transfer, reason: "received bytes exceed declared size")
      }
      do {
        if !data.isEmpty {
          try transfer.handle.write(contentsOf: data)
          transfer.hasher.update(data: data)
        }
        transfer.nextChunkIndex &+= 1
        transfer.receivedBytes = nextBytes
        let shouldReportProgress =
          (transfer.receivedBytes - transfer.lastProgressBytes >= Self.progressIntervalBytes)
          || transfer.receivedBytes == transfer.info.size
        if shouldReportProgress {
          transfer.lastProgressBytes = transfer.receivedBytes
        }
        incoming[key] = transfer
        if shouldReportProgress {
          sendControl(.fileTransferProgress(id: transferID, bytesTransferred: transfer.receivedBytes), sessionID)
        }
      } catch {
        failIncoming(key: key, transfer: transfer, reason: error.localizedDescription)
      }
    }
  }

  func finishUpload(id: String, sha256: String?, from sessionID: UUID) {
    queue.async { [self] in
      let key = TransferKey(sessionID: sessionID, id: id)
      guard let transfer = incoming.removeValue(forKey: key) else {
        return sendControl(.fileTransferFailed(id: id, reason: "unknown transfer"), sessionID)
      }
      guard transfer.receivedBytes == transfer.info.size else {
        cleanupIncoming(transfer)
        return sendControl(.fileTransferFailed(id: id, reason: "incomplete transfer"), sessionID)
      }
      let hasher = transfer.hasher
      let computedHex = Self.hexDigest(hasher.finalize())
      if let expected = transfer.expectedSHA256, expected != computedHex {
        cleanupIncoming(transfer)
        return sendControl(.fileTransferFailed(id: id, reason: "checksum mismatch"), sessionID)
      }
      if let rawFinishSHA = sha256 {
        guard let finishSHA = Self.normalizedSHA256(rawFinishSHA), finishSHA == computedHex else {
          cleanupIncoming(transfer)
          return sendControl(.fileTransferFailed(id: id, reason: "checksum mismatch"), sessionID)
        }
      }
      do {
        try transfer.handle.close()
        let destination = Self.uniqueDestinationURL(
          for: transfer.sanitizedName,
          in: downloadsDirectory,
          fileManager: fileManager
        )
        try fileManager.moveItem(at: transfer.tempURL, to: destination)
        let savedName = destination.lastPathComponent
        log.notice("Saved uploaded file \(id, privacy: .public) to \(destination.path, privacy: .public)")
        notifyReceived(destination, savedName)
        sendControl(.fileTransferCompleted(id: id, savedPath: destination.path, sha256: computedHex), sessionID)
      } catch {
        try? fileManager.removeItem(at: transfer.tempURL)
        sendControl(.fileTransferFailed(id: id, reason: error.localizedDescription), sessionID)
      }
    }
  }

  func cancel(id: String, from sessionID: UUID) {
    queue.async { [self] in
      let key = TransferKey(sessionID: sessionID, id: id)
      if let transfer = incoming.removeValue(forKey: key) {
        cleanupIncoming(transfer)
        sendControl(.fileTransferFailed(id: id, reason: "cancelled"), sessionID)
        return
      }
      if let task = outgoing.removeValue(forKey: key) {
        task.cancel()
        sendControl(.fileTransferFailed(id: id, reason: "cancelled"), sessionID)
      }
    }
  }

  // MARK: - Mac -> Phone Download

  func fetchHostFiles(for sessionID: UUID) {
    queue.async { [self] in
      let clipboardURLs = readClipboardFileURLs()
      let sourceURLs = clipboardURLs.isEmpty ? readSelectedFinderFileURLs() : clipboardURLs
      let infos = registerOfferedFiles(from: sourceURLs, for: sessionID)
      sendControl(.hostFiles(files: infos), sessionID)
    }
  }

  func pushClipboardFiles(_ urls: [URL], to sessions: Set<UUID>) {
    guard !sessions.isEmpty else { return }
    queue.async { [self] in
      for sessionID in sessions {
        let infos = registerOfferedFiles(from: urls, for: sessionID)
        if !infos.isEmpty {
          sendControl(.hostFiles(files: infos), sessionID)
        }
      }
    }
  }

  func requestHostFile(id: String, for sessionID: UUID) {
    queue.async { [self] in
      guard TransferID.isValid(id), let url = offeredFiles[sessionID]?[id] else {
        return sendControl(.fileTransferFailed(id: id, reason: "file not available"), sessionID)
      }
      let key = TransferKey(sessionID: sessionID, id: id)
      guard outgoing[key] == nil else {
        return sendControl(.fileTransferFailed(id: id, reason: "transfer already active"), sessionID)
      }
      let activeOutgoing = outgoing.keys.count(where: { $0.sessionID == sessionID })
      guard activeOutgoing < maxConcurrentPerSession else {
        return sendControl(.fileTransferFailed(id: id, reason: "too many concurrent transfers"), sessionID)
      }
      guard let size = regularFileSize(at: url), size <= maxFileSize else {
        return sendControl(.fileTransferFailed(id: id, reason: "file unreadable or exceeds limit"), sessionID)
      }
      let handle: FileHandle
      do {
        handle = try FileHandle(forReadingFrom: url)
      } catch {
        return sendControl(.fileTransferFailed(id: id, reason: error.localizedDescription), sessionID)
      }

      let chunkSize = defaultChunkSize
      let info = FileTransferInfo(
        id: id,
        name: Self.sanitizeFileName(url.lastPathComponent),
        size: size,
        mime: Self.mimeType(for: url),
        sha256: nil,
        chunkSize: UInt32(chunkSize)
      )
      sendControl(.fileTransferStart(file: info), sessionID)

      let task = Task.detached(priority: .utility) { [weak self] in
        guard let self else {
          try? handle.close()
          return
        }
        await self.streamOutgoingFile(
          handle: handle,
          key: key,
          totalSize: size,
          chunkSize: chunkSize
        )
      }
      outgoing[key] = task
    }
  }

  func sessionEnded(sessionID: UUID) {
    queue.async { [self] in
      let incomingKeys = incoming.keys.filter { $0.sessionID == sessionID }
      for key in incomingKeys {
        if let transfer = incoming.removeValue(forKey: key) {
          cleanupIncoming(transfer)
        }
      }
      let outgoingKeys = outgoing.keys.filter { $0.sessionID == sessionID }
      for key in outgoingKeys {
        outgoing.removeValue(forKey: key)?.cancel()
      }
      offeredFiles.removeValue(forKey: sessionID)
      offeredIDsByPath.removeValue(forKey: sessionID)
    }
  }

  // MARK: - Helpers

  private func failIncoming(key: TransferKey, transfer: IncomingTransfer, reason: String) {
    incoming.removeValue(forKey: key)
    cleanupIncoming(transfer)
    sendControl(.fileTransferFailed(id: key.id, reason: reason), key.sessionID)
  }

  private func cleanupIncoming(_ transfer: IncomingTransfer) {
    try? transfer.handle.close()
    try? fileManager.removeItem(at: transfer.tempURL)
  }

  private func streamOutgoingFile(
    handle: FileHandle,
    key: TransferKey,
    totalSize: UInt64,
    chunkSize: Int
  ) async {
    defer { try? handle.close() }
    var hasher = SHA256()
    var chunkIndex: UInt32 = 0
    var bytesSent: UInt64 = 0
    var lastProgressBytes: UInt64 = 0

    do {
      while !Task.isCancelled {
        let chunk = try handle.read(upToCount: chunkSize) ?? Data()
        if chunk.isEmpty { break }
        if Task.isCancelled { return }
        hasher.update(data: chunk)
        sendBlob(.fileChunk(transferID: key.id, chunkIndex: chunkIndex, data: chunk), key.sessionID)
        chunkIndex &+= 1
        bytesSent += UInt64(chunk.count)
        if bytesSent - lastProgressBytes >= Self.progressIntervalBytes || bytesSent == totalSize {
          lastProgressBytes = bytesSent
          sendControl(.fileTransferProgress(id: key.id, bytesTransferred: bytesSent), key.sessionID)
        }
        await Task.yield()
      }
    } catch {
      queue.async { [self] in
        guard outgoing.removeValue(forKey: key) != nil else { return }
        sendControl(.fileTransferFailed(id: key.id, reason: error.localizedDescription), key.sessionID)
      }
      return
    }

    let digest = Self.hexDigest(hasher.finalize())
    queue.async { [self] in
      guard !Task.isCancelled, outgoing.removeValue(forKey: key) != nil else { return }
      sendControl(.fileTransferCompleted(id: key.id, savedPath: nil, sha256: digest), key.sessionID)
    }
  }

  private func registerOfferedFiles(from urls: [URL], for sessionID: UUID) -> [FileTransferInfo] {
    var seenPaths: Set<String> = []
    var mapping: [String: URL] = [:]
    var pathToID: [String: String] = [:]
    let previousIDs = offeredIDsByPath[sessionID] ?? [:]
    var infos: [FileTransferInfo] = []

    for rawURL in urls {
      guard rawURL.isFileURL else { continue }
      let standardized = rawURL.standardizedFileURL
      guard seenPaths.insert(standardized.path).inserted else { continue }
      guard let size = regularFileSize(at: standardized), size <= maxFileSize else { continue }
      let id = previousIDs[standardized.path]
        ?? "hf-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())"
      mapping[id] = standardized
      pathToID[standardized.path] = id
      infos.append(FileTransferInfo(
        id: id,
        name: Self.sanitizeFileName(standardized.lastPathComponent),
        size: size,
        mime: Self.mimeType(for: standardized),
        sha256: nil,
        chunkSize: UInt32(defaultChunkSize)
      ))
      if infos.count >= Self.maxOfferedFiles { break }
    }

    offeredFiles[sessionID] = mapping
    offeredIDsByPath[sessionID] = pathToID
    return infos
  }

  private func regularFileSize(at url: URL) -> UInt64? {
    guard url.isFileURL else { return nil }
    var isDir = ObjCBool(false)
    guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
    guard fileManager.isReadableFile(atPath: url.path) else { return nil }
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          values.isRegularFile == true,
          let size = values.fileSize,
          size >= 0
    else { return nil }
    return UInt64(size)
  }

  /// Strips directories, traversal components, control characters, leading dots, and caps byte length.
  static func sanitizeFileName(_ raw: String) -> String {
    let normalizedSlashes = raw.replacingOccurrences(of: "\\", with: "/")
    let lastComponent = normalizedSlashes
      .split(separator: "/", omittingEmptySubsequences: true)
      .last
      .map(String.init) ?? ""
    let strippedScalars = lastComponent.unicodeScalars.filter { scalar in
      scalar.value >= 0x20 && scalar.value != 0x7F
    }
    var cleaned = String(String.UnicodeScalarView(strippedScalars))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
      return "file"
    }
    if cleaned.hasPrefix(".") {
      cleaned = "_" + cleaned
    }
    return truncateUTF8(cleaned, maxBytes: 200)
  }

  /// Picks a non-colliding file path strictly inside `directory` (e.g. `photo.jpg` -> `photo (1).jpg`).
  static func uniqueDestinationURL(
    for sanitizedName: String,
    in directory: URL,
    fileManager: FileManager = .default
  ) -> URL {
    let baseDir = directory.standardizedFileURL
    let initial = baseDir.appendingPathComponent(sanitizedName, isDirectory: false)
    if !fileManager.fileExists(atPath: initial.path) {
      return initial
    }
    let nsName = sanitizedName as NSString
    let ext = nsName.pathExtension
    let stem = nsName.deletingPathExtension
    for index in 1...9_999 {
      let numbered = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
      let candidate = baseDir.appendingPathComponent(numbered, isDirectory: false)
      if !fileManager.fileExists(atPath: candidate.path) {
        return candidate
      }
    }
    let fallbackSuffix = UUID().uuidString.prefix(8).lowercased()
    let fallback = ext.isEmpty ? "\(stem)-\(fallbackSuffix)" : "\(stem)-\(fallbackSuffix).\(ext)"
    return baseDir.appendingPathComponent(fallback, isDirectory: false)
  }

  static func normalizedSHA256(_ value: String) -> String? {
    guard value.utf8.count == 64 else { return nil }
    let valid = value.utf8.allSatisfy { byte in
      (0x30...0x39).contains(byte)
        || (0x41...0x46).contains(byte)
        || (0x61...0x66).contains(byte)
    }
    return valid ? value.lowercased() : nil
  }

  private static func hexDigest(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
  }

  private static func mimeType(for url: URL) -> String? {
    let ext = url.pathExtension
    guard !ext.isEmpty else { return nil }
    return UTType(filenameExtension: ext)?.preferredMIMEType
  }

  private static func truncateUTF8(_ name: String, maxBytes: Int) -> String {
    guard name.utf8.count > maxBytes else { return name }
    let nsName = name as NSString
    let ext = nsName.pathExtension
    let dotExt = (!ext.isEmpty && ext.utf8.count <= 32) ? ".\(ext)" : ""
    let stem = dotExt.isEmpty ? name : nsName.deletingPathExtension
    let budget = max(1, maxBytes - dotExt.utf8.count)
    var prefix = ""
    for ch in stem {
      let next = String(ch)
      if prefix.utf8.count + next.utf8.count > budget { break }
      prefix.append(ch)
    }
    let result = prefix + dotExt
    return result.isEmpty ? "file" : result
  }

  /// Reads the currently selected file URLs from Finder via Accessibility without sending AppleEvents.
  static func defaultReadSelectedFinderFileURLs() -> [URL] {
    guard AXIsProcessTrusted(),
          let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
    else { return [] }
    let appElement = AXUIElementCreateApplication(finder.processIdentifier)
    if let focused = copyElementAttribute(kAXFocusedUIElementAttribute, on: appElement) {
      let direct = extractSelectedURLs(from: focused)
      if !direct.isEmpty { return direct }
    }
    guard let window = copyElementAttribute(kAXFocusedWindowAttribute, on: appElement)
      ?? copyElementAttribute(kAXMainWindowAttribute, on: appElement)
    else { return [] }
    return findSelectedURLs(root: window)
  }

  private static func copyElementAttribute(_ name: String, on element: AXUIElement) -> AXUIElement? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
          let value = raw,
          CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }

  private static func extractSelectedURLs(from element: AXUIElement) -> [URL] {
    var rawSelected: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXSelectedChildrenAttribute as CFString, &rawSelected) == .success,
          let children = rawSelected as? [AXUIElement]
    else { return [] }
    var urls: [URL] = []
    for child in children {
      var rawURL: CFTypeRef?
      guard AXUIElementCopyAttributeValue(child, kAXURLAttribute as CFString, &rawURL) == .success,
            let value = rawURL
      else { continue }
      if let url = value as? URL, url.isFileURL {
        urls.append(url)
      } else if let text = value as? String, let url = URL(string: text), url.isFileURL {
        urls.append(url)
      }
    }
    return urls
  }

  private static func findSelectedURLs(root: AXUIElement) -> [URL] {
    var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
    var visited = 0
    while !queue.isEmpty && visited < 150 {
      let (current, depth) = queue.removeFirst()
      visited += 1
      let selected = extractSelectedURLs(from: current)
      if !selected.isEmpty { return selected }
      guard depth < 6 else { continue }
      var rawChildren: CFTypeRef?
      if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &rawChildren) == .success,
         let children = rawChildren as? [AXUIElement] {
        for child in children.prefix(40) {
          queue.append((child, depth + 1))
        }
      }
    }
    return []
  }
}
