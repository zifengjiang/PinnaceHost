import AppKit
import Dispatch
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let log = Logger.host("ClipboardSync")

/// Polls the Mac general pasteboard on a background queue while any session is subscribed, pushes text updates to
/// subscribed connections, and serves `fetchClipboard` / `setClipboard` without echoing writes back.
nonisolated final class ClipboardSync: @unchecked Sendable {
  static let defaultPollInterval: Duration = .milliseconds(500)
  static let defaultMaxUTF8Bytes: Int = 262_144

  private let queue: DispatchQueue
  private let pollInterval: Duration
  private let maxUTF8Bytes: Int
  private let readChangeCount: @Sendable () -> Int
  private let readString: @Sendable () -> String?
  private let writeString: @Sendable (String) -> Void
  private let send: @Sendable (ControlResponse, UUID) -> Void

  /// Session connection IDs that sent `subscribeClipboard`. Unsubscribed connections never receive pushed `clipboard`.
  private var subscribers: Set<UUID> = []
  private var timer: DispatchSourceTimer?
  private var generation: UInt64 = 0
  private var lastChangeCount: Int?
  private var lastPushedText: String?

  init(
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.clipboardSync", qos: .utility),
    pollInterval: Duration = ClipboardSync.defaultPollInterval,
    maxUTF8Bytes: Int = ClipboardSync.defaultMaxUTF8Bytes,
    readChangeCount: @escaping @Sendable () -> Int = { NSPasteboard.general.changeCount },
    readString: @escaping @Sendable () -> String? = { NSPasteboard.general.string(forType: .string) },
    writeString: @escaping @Sendable (String) -> Void = { text in
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      pasteboard.setString(text, forType: .string)
    },
    send: @escaping @Sendable (ControlResponse, UUID) -> Void
  ) {
    self.queue = queue
    self.pollInterval = pollInterval
    self.maxUTF8Bytes = maxUTF8Bytes
    self.readChangeCount = readChangeCount
    self.readString = readString
    self.writeString = writeString
    self.send = send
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

  /// Removes `sessionID` when its connection or session ends; stops polling once no subscribers remain.
  func unsubscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.remove(sessionID)
      if subscribers.isEmpty {
        stopPolling()
        lastChangeCount = nil
        lastPushedText = nil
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
      log.debug("Updated pasteboard (\(utf8Count, privacy: .public) UTF-8 bytes)")
    }
  }

  private func startPollingIfNeeded() {
    guard timer == nil, !subscribers.isEmpty else { return }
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
    guard timer != nil, generation == expectedGeneration, !subscribers.isEmpty else { return }
    let currentChangeCount = readChangeCount()
    guard currentChangeCount != lastChangeCount else { return }
    lastChangeCount = currentChangeCount

    guard let text = readString(), !text.isEmpty else {
      log.debug("Pasteboard changed without non-empty string content; skipping push")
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

  private static func dispatchInterval(from duration: Duration) -> DispatchTimeInterval {
    let (seconds, attoseconds) = duration.components
    let nanoseconds = seconds &* 1_000_000_000 &+ attoseconds / 1_000_000_000
    return .nanoseconds(Int(max(1, nanoseconds)))
  }
}
