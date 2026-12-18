import AppKit
import CoreGraphics
import CryptoKit
import Dispatch
import Foundation
import ImageIO
import OSLog
import PinnaceHostKit
import PinnaceProtocol
import UniformTypeIdentifiers

private nonisolated let log = Logger.host("ClipboardSync")

/// Polls the Mac general pasteboard on a background queue while any session is subscribed, pushes text, image, and
/// file-URL updates to subscribed connections independently, and serves `fetch*` / `set*` without echoing writes back.
nonisolated final class ClipboardSync: @unchecked Sendable {
  struct ImagePayload: Equatable, Sendable {
    var mime: String
    var data: Data
    var width: UInt32?
    var height: UInt32?
    var sha256: String

    init(mime: String, data: Data, width: UInt32? = nil, height: UInt32? = nil, sha256: String? = nil) {
      self.mime = mime
      self.data = data
      self.width = width
      self.height = height
      self.sha256 = sha256 ?? ClipboardSync.sha256Hex(data)
    }
  }

  static let defaultPollInterval: Duration = .milliseconds(500)
  static let defaultMaxUTF8Bytes: Int = 262_144
  static let defaultMaxImageBytes: Int = Relay.clientBlobLimit

  private let queue: DispatchQueue
  private let pollInterval: Duration
  private let maxUTF8Bytes: Int
  private let maxImageBytes: Int
  private let readChangeCount: @Sendable () -> Int
  private let readString: @Sendable () -> String?
  private let writeString: @Sendable (String) -> Void
  private let readImage: @Sendable () -> ImagePayload?
  private let writeImage: @Sendable (Data, String) -> Bool
  private let readFileURLs: @Sendable () -> [URL]
  private let send: @Sendable (ControlResponse, UUID) -> Void
  private let sendBlob: @Sendable (Blob, UUID) -> Void
  private let onClipboardFilesChanged: @Sendable ([URL], Set<UUID>) -> Void

  /// Session connection IDs subscribed to text updates (`subscribeClipboard`).
  private var subscribers: Set<UUID> = []
  /// Session connection IDs subscribed to image updates (`subscribeClipboardImage`).
  private var imageSubscribers: Set<UUID> = []
  /// Session connection IDs subscribed to pasteboard file-URL updates (`subscribeHostFiles`).
  private var fileSubscribers: Set<UUID> = []
  /// Pending `setClipboardImage` metadata per session awaiting its matching `Blob.clipboardImage`.
  private var pendingImages: [UUID: ClipboardImageInfo] = [:]

  private var timer: DispatchSourceTimer?
  private var generation: UInt64 = 0
  private var lastChangeCount: Int?
  private var lastPushedText: String?
  private var lastPushedImageHash: String?
  private var lastPushedFileURLs: [URL]?

  init(
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.clipboardSync", qos: .utility),
    pollInterval: Duration = ClipboardSync.defaultPollInterval,
    maxUTF8Bytes: Int = ClipboardSync.defaultMaxUTF8Bytes,
    maxImageBytes: Int = ClipboardSync.defaultMaxImageBytes,
    readChangeCount: @escaping @Sendable () -> Int = { NSPasteboard.general.changeCount },
    readString: @escaping @Sendable () -> String? = { NSPasteboard.general.string(forType: .string) },
    writeString: @escaping @Sendable (String) -> Void = { text in
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      pasteboard.setString(text, forType: .string)
    },
    readImage: @escaping @Sendable () -> ImagePayload? = ClipboardSync.defaultReadImage,
    writeImage: @escaping @Sendable (Data, String) -> Bool = ClipboardSync.defaultWriteImage,
    readFileURLs: @escaping @Sendable () -> [URL] = ClipboardSync.defaultReadFileURLs,
    send: @escaping @Sendable (ControlResponse, UUID) -> Void,
    sendBlob: @escaping @Sendable (Blob, UUID) -> Void = { _, _ in },
    onClipboardFilesChanged: @escaping @Sendable ([URL], Set<UUID>) -> Void = { _, _ in }
  ) {
    self.queue = queue
    self.pollInterval = pollInterval
    self.maxUTF8Bytes = maxUTF8Bytes
    self.maxImageBytes = maxImageBytes
    self.readChangeCount = readChangeCount
    self.readString = readString
    self.writeString = writeString
    self.readImage = readImage
    self.writeImage = writeImage
    self.readFileURLs = readFileURLs
    self.send = send
    self.sendBlob = sendBlob
    self.onClipboardFilesChanged = onClipboardFilesChanged
  }

  deinit {
    timer?.setEventHandler {}
    timer?.cancel()
  }

  /// Subscribes `sessionID` to pasteboard text changes without pushing the current pasteboard immediately.
  func subscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.insert(sessionID)
      startPollingIfNeeded()
    }
  }

  /// Subscribes `sessionID` to pasteboard image changes without pushing the current pasteboard immediately.
  func subscribeImage(session sessionID: UUID) {
    queue.async { [self] in
      imageSubscribers.insert(sessionID)
      startPollingIfNeeded()
    }
  }

  /// Subscribes `sessionID` to pasteboard file-URL changes without pushing immediately.
  func subscribeFiles(session sessionID: UUID) {
    queue.async { [self] in
      fileSubscribers.insert(sessionID)
      startPollingIfNeeded()
    }
  }

  /// Removes `sessionID` from all clipboard subscriptions when its connection or session ends; stops polling once empty.
  func unsubscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.remove(sessionID)
      imageSubscribers.remove(sessionID)
      fileSubscribers.remove(sessionID)
      pendingImages.removeValue(forKey: sessionID)
      if !hasAnySubscribers {
        stopPolling()
        lastChangeCount = nil
        lastPushedText = nil
        lastPushedImageHash = nil
        lastPushedFileURLs = nil
      }
    }
  }

  /// Returns the current pasteboard text for `fetchClipboard`, or `nil` when absent, empty, or over the byte limit.
  func currentText() -> String? {
    queue.sync {
      guard let text = readString(), !text.isEmpty else { return nil }
      let utf8Count = text.utf8.count
      guard utf8Count <= maxUTF8Bytes else {
        log.notice(
          "Fetched pasteboard text exceeds \(self.maxUTF8Bytes, privacy: .public) UTF-8 bytes (\(utf8Count, privacy: .public)); returning nil"
        )
        return nil
      }
      return text
    }
  }

  /// Returns the current pasteboard image metadata and payload for `fetchClipboardImage`, or `nil` when absent or too large.
  func currentImage() -> (info: ClipboardImageInfo, data: Data)? {
    queue.sync {
      guard let image = readImage(), !image.data.isEmpty else { return nil }
      guard image.data.count <= maxImageBytes else {
        log.notice(
          "Fetched pasteboard image exceeds \(self.maxImageBytes, privacy: .public) bytes (\(image.data.count, privacy: .public)); returning nil"
        )
        return nil
      }
      return (makeImageInfo(from: image), image.data)
    }
  }

  /// Writes `text` from `setClipboard` to the pasteboard and records it so polling does not echo it back.
  func write(text: String) {
    let utf8Count = text.utf8.count
    guard utf8Count <= maxUTF8Bytes else {
      log.notice(
        "Ignoring setClipboard exceeding \(self.maxUTF8Bytes, privacy: .public) UTF-8 bytes (\(utf8Count, privacy: .public))"
      )
      return
    }
    queue.async { [self] in
      writeString(text)
      lastChangeCount = readChangeCount()
      lastPushedText = text
      lastPushedImageHash = nil
      lastPushedFileURLs = nil
      log.debug("Updated pasteboard (\(utf8Count, privacy: .public) UTF-8 bytes)")
    }
  }

  /// Records metadata from `setClipboardImage` before the matching `Blob.clipboardImage` arrives on the wire.
  func prepareIncomingImage(_ info: ClipboardImageInfo, from sessionID: UUID) {
    queue.async { [self] in
      guard TransferID.isValid(info.id),
            info.mime == "image/png" || info.mime == "image/jpeg",
            info.size > 0,
            Int(info.size) <= maxImageBytes
      else {
        pendingImages.removeValue(forKey: sessionID)
        log.notice("Ignoring invalid setClipboardImage metadata for \(info.id, privacy: .public)")
        return
      }
      pendingImages[sessionID] = info
    }
  }

  /// Validates and writes a `Blob.clipboardImage` payload matching an earlier `setClipboardImage` from `sessionID`.
  func receiveImageBlob(id: String, data: Data, from sessionID: UUID) {
    queue.async { [self] in
      guard let expected = pendingImages.removeValue(forKey: sessionID), expected.id == id else {
        log.notice("Ignoring unexpected clipboardImage blob \(id, privacy: .public)")
        return
      }
      guard data.count == Int(expected.size), data.count <= maxImageBytes else {
        log.notice("Ignoring clipboardImage blob \(id, privacy: .public) with mismatched size \(data.count)")
        return
      }
      guard Self.hasValidImageMagic(data, mime: expected.mime) else {
        log.notice("Ignoring clipboardImage blob \(id, privacy: .public) with invalid image magic for \(expected.mime, privacy: .public)")
        return
      }
      guard writeImage(data, expected.mime) else {
        log.notice("Failed to write clipboardImage blob \(id, privacy: .public) to pasteboard")
        return
      }
      lastChangeCount = readChangeCount()
      lastPushedImageHash = Self.sha256Hex(data)
      lastPushedText = nil
      lastPushedFileURLs = nil
      log.debug("Updated pasteboard image \(id, privacy: .public) (\(data.count, privacy: .public) bytes)")
    }
  }

  private var hasAnySubscribers: Bool {
    !subscribers.isEmpty || !imageSubscribers.isEmpty || !fileSubscribers.isEmpty
  }

  private func startPollingIfNeeded() {
    guard timer == nil, hasAnySubscribers else { return }
    lastChangeCount = readChangeCount()
    generation &+= 1
    let currentGeneration = generation
    let interval = Self.dispatchInterval(from: pollInterval)
    let source = DispatchSource.makeTimerSource(queue: queue)
    source.schedule(deadline: .now() + interval, repeating: interval)
    source.setEventHandler { [weak self] in
      self?.poll(generation: currentGeneration)
    }
    timer = source
    source.resume()
  }

  private func stopPolling() {
    generation &+= 1
    timer?.setEventHandler {}
    timer?.cancel()
    timer = nil
  }

  private func poll(generation expectedGeneration: UInt64) {
    guard timer != nil, generation == expectedGeneration, hasAnySubscribers else { return }
    let currentChangeCount = readChangeCount()
    guard currentChangeCount != lastChangeCount else { return }
    lastChangeCount = currentChangeCount

    if !subscribers.isEmpty {
      pollText()
    }
    if !imageSubscribers.isEmpty {
      pollImage()
    }
    if !fileSubscribers.isEmpty {
      pollFiles()
    }
  }

  private func pollText() {
    guard let text = readString(), !text.isEmpty else {
      log.debug("Pasteboard changed without non-empty string content; skipping text push")
      return
    }
    let utf8Count = text.utf8.count
    guard utf8Count <= maxUTF8Bytes else {
      log.notice(
        "Pasteboard text exceeds \(self.maxUTF8Bytes, privacy: .public) UTF-8 bytes (\(utf8Count, privacy: .public)); skipping push"
      )
      return
    }
    guard text != lastPushedText else { return }

    lastPushedText = text
    let response = ControlResponse.clipboard(text: text)
    log.debug(
      "Pushing clipboard update (\(utf8Count, privacy: .public) UTF-8 bytes) to \(self.subscribers.count, privacy: .public) subscriber(s)"
    )
    for sessionID in subscribers {
      send(response, sessionID)
    }
  }

  private func pollImage() {
    guard let image = readImage(), !image.data.isEmpty else { return }
    guard image.data.count <= maxImageBytes else {
      log.notice(
        "Pasteboard image exceeds \(self.maxImageBytes, privacy: .public) bytes (\(image.data.count, privacy: .public)); skipping push"
      )
      return
    }
    guard image.sha256 != lastPushedImageHash else { return }

    lastPushedImageHash = image.sha256
    let info = makeImageInfo(from: image)
    let response = ControlResponse.clipboardImage(image: info)
    let blob = Blob.clipboardImage(id: info.id, data: image.data)
    log.debug(
      "Pushing clipboard image \(info.id, privacy: .public) (\(image.data.count, privacy: .public) bytes) to \(self.imageSubscribers.count, privacy: .public) subscriber(s)"
    )
    for sessionID in imageSubscribers {
      send(response, sessionID)
      sendBlob(blob, sessionID)
    }
  }

  private func pollFiles() {
    let urls = readFileURLs()
    guard urls != lastPushedFileURLs else { return }
    lastPushedFileURLs = urls
    guard !urls.isEmpty else { return }
    onClipboardFilesChanged(urls, fileSubscribers)
  }

  private func makeImageInfo(from image: ImagePayload) -> ClipboardImageInfo {
    ClipboardImageInfo(
      id: "img-\(image.sha256.prefix(16))",
      mime: image.mime,
      size: UInt32(clamping: image.data.count),
      width: image.width,
      height: image.height
    )
  }

  private static func dispatchInterval(from duration: Duration) -> DispatchTimeInterval {
    let (seconds, attoseconds) = duration.components
    let nanoseconds = seconds &* 1_000_000_000 &+ attoseconds / 1_000_000_000
    return .nanoseconds(Int(max(1, nanoseconds)))
  }

  static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func hasValidImageMagic(_ data: Data, mime: String) -> Bool {
    let bytes = [UInt8](data.prefix(8))
    switch mime {
    case "image/png":
      return bytes == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    case "image/jpeg":
      return bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
    default:
      return false
    }
  }

  /// Reads an image from `NSPasteboard.general`, skipping Finder file-URL drags/copies whose `.tiff` is only a file icon.
  static func defaultReadImage() -> ImagePayload? {
    let pasteboard = NSPasteboard.general
    if pasteboard.types?.contains(.fileURL) == true {
      return nil
    }
    if let png = pasteboard.data(forType: .png),
       !png.isEmpty,
       png.count <= defaultMaxImageBytes,
       let dimensions = decodedDimensions(from: png) {
      return ImagePayload(mime: "image/png", data: png, width: dimensions.width, height: dimensions.height)
    }
    if let tiff = pasteboard.data(forType: .tiff),
       !tiff.isEmpty,
       let source = CGImageSourceCreateWithData(tiff as CFData, nil),
       let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
      let width = UInt32(cgImage.width)
      let height = UInt32(cgImage.height)
      if let png = cgImage.encoded(as: .png), png.count <= defaultMaxImageBytes {
        return ImagePayload(mime: "image/png", data: png, width: width, height: height)
      }
      if let jpeg = cgImage.encoded(as: .jpeg, quality: 0.85), jpeg.count <= defaultMaxImageBytes {
        return ImagePayload(mime: "image/jpeg", data: jpeg, width: width, height: height)
      }
    }
    return nil
  }

  /// Writes validated PNG/JPEG bytes to `NSPasteboard.general` as both `.png` and `.tiff` for maximum macOS app compatibility.
  static func defaultWriteImage(_ data: Data, mime: String) -> Bool {
    guard hasValidImageMagic(data, mime: mime),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return false }

    let pngData = mime == "image/png" ? data : cgImage.encoded(as: .png)
    let tiffData = cgImage.encoded(as: .tiff)
    guard pngData != nil || tiffData != nil else { return false }

    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    var wroteAny = false
    if let pngData {
      wroteAny = pasteboard.setData(pngData, forType: .png) || wroteAny
    }
    if let tiffData {
      wroteAny = pasteboard.setData(tiffData, forType: .tiff) || wroteAny
    }
    return wroteAny
  }

  static func defaultReadFileURLs() -> [URL] {
    let pasteboard = NSPasteboard.general
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    return (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
  }

  private static func decodedDimensions(from data: Data) -> (width: UInt32, height: UInt32)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    return (UInt32(cgImage.width), UInt32(cgImage.height))
  }
}
