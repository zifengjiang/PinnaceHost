import AppKit
import CoreGraphics
import CryptoKit
import Dispatch
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let log = Logger.host("CursorShapeMonitor")

/// Observes the macOS system cursor shape (`NSCursor.currentSystem`) for subscribed sessions and emits
/// `ControlResponse.cursorShape(shape:)` strictly when the shape changes.
nonisolated final class CursorShapeMonitor: @unchecked Sendable {
  struct CursorSample: Equatable, Sendable {
    var seed: Int32?
    var shape: CursorShape
  }

  static let defaultPollInterval: Duration = .milliseconds(100)
  static let defaultMinInputSampleInterval: Duration = .milliseconds(16)

  private let queue: DispatchQueue
  private let pollInterval: Duration
  private let minInputSampleInterval: Duration
  private let now: @Sendable () -> ContinuousClock.Instant
  private let readSeed: @Sendable () -> Int32?
  private let sampleCursor: @Sendable () async -> CursorSample?
  private let send: @Sendable (ControlResponse, UUID) -> Void

  private var subscribers: Set<UUID> = []
  private var timer: DispatchSourceTimer?
  private var generation: UInt64 = 0
  private var isSampling = false
  private var lastSeed: Int32?
  private var lastEmittedShape: CursorShape?
  private var lastInputTriggeredAt: ContinuousClock.Instant?

  init(
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.cursorShapeMonitor", qos: .userInteractive),
    pollInterval: Duration = CursorShapeMonitor.defaultPollInterval,
    minInputSampleInterval: Duration = CursorShapeMonitor.defaultMinInputSampleInterval,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
    readSeed: @escaping @Sendable () -> Int32? = CursorShapeMonitor.defaultReadSeed,
    sampleCursor: @escaping @Sendable () async -> CursorSample? = CursorShapeMonitor.defaultSampleCursor,
    send: @escaping @Sendable (ControlResponse, UUID) -> Void
  ) {
    self.queue = queue
    self.pollInterval = pollInterval
    self.minInputSampleInterval = minInputSampleInterval
    self.now = now
    self.readSeed = readSeed
    self.sampleCursor = sampleCursor
    self.send = send
  }

  deinit {
    timer?.setEventHandler {}
    timer?.cancel()
  }

  /// Subscribes `sessionID` to `cursorShape` updates and immediately pushes the current cursor shape once.
  func subscribe(session sessionID: UUID) {
    queue.async { [self] in
      let inserted = subscribers.insert(sessionID).inserted
      startPollingIfNeeded()
      guard inserted else { return }
      if let lastEmittedShape {
        send(.cursorShape(shape: lastEmittedShape), sessionID)
      } else {
        triggerSample(forceSeedCheck: false, newlySubscribed: sessionID)
      }
    }
  }

  /// Unsubscribes `sessionID` and stops polling once no subscribers remain.
  func unsubscribe(session sessionID: UUID) {
    queue.async { [self] in
      subscribers.remove(sessionID)
      if subscribers.isEmpty {
        stopPolling()
        lastSeed = nil
        lastEmittedShape = nil
        lastInputTriggeredAt = nil
      }
    }
  }

  /// Hints that pointer/stylus input moved; triggers a throttled sample only when at least one session subscribed.
  func pointerDidMove() {
    queue.async { [self] in
      guard !subscribers.isEmpty else { return }
      let current = now()
      if let lastInputTriggeredAt, lastInputTriggeredAt.duration(to: current) < minInputSampleInterval {
        return
      }
      lastInputTriggeredAt = current
      triggerSample(forceSeedCheck: true, newlySubscribed: nil)
    }
  }

  // MARK: - Polling & Deduplication

  private func startPollingIfNeeded() {
    guard timer == nil, !subscribers.isEmpty else { return }
    generation &+= 1
    let currentGeneration = generation
    let source = DispatchSource.makeTimerSource(queue: queue)
    let interval = Self.dispatchInterval(from: pollInterval)
    source.schedule(deadline: .now() + interval, repeating: interval)
    source.setEventHandler { [weak self] in
      guard let self, self.generation == currentGeneration else { return }
      self.triggerSample(forceSeedCheck: true, newlySubscribed: nil)
    }
    timer = source
    source.resume()
  }

  private static func dispatchInterval(from duration: Duration) -> DispatchTimeInterval {
    let (seconds, attoseconds) = duration.components
    let nanoseconds = seconds &* 1_000_000_000 &+ attoseconds / 1_000_000_000
    return .nanoseconds(Int(max(1, nanoseconds)))
  }

  private func stopPolling() {
    generation &+= 1
    timer?.setEventHandler {}
    timer?.cancel()
    timer = nil
  }

  private func triggerSample(forceSeedCheck: Bool, newlySubscribed: UUID?) {
    guard !subscribers.isEmpty, !isSampling else { return }
    if forceSeedCheck, let currentSeed = readSeed(), let lastSeed, currentSeed == lastSeed {
      return
    }
    isSampling = true
    let currentGeneration = generation
    Task { [weak self] in
      guard let self else { return }
      let sampled = await sampleCursor()
      self.queue.async { [self] in
        defer { self.isSampling = false }
        guard self.generation == currentGeneration, !self.subscribers.isEmpty, let sampled else { return }
        if let seed = sampled.seed {
          self.lastSeed = seed
        }
        if let existing = self.lastEmittedShape {
          if sampled.shape != existing {
            self.lastEmittedShape = sampled.shape
            for subscriber in self.subscribers {
              self.send(.cursorShape(shape: sampled.shape), subscriber)
            }
          } else if let newlySubscribed, self.subscribers.contains(newlySubscribed) {
            self.send(.cursorShape(shape: existing), newlySubscribed)
          }
        } else {
          self.lastEmittedShape = sampled.shape
          for subscriber in self.subscribers {
            self.send(.cursorShape(shape: sampled.shape), subscriber)
          }
        }
      }
    }
  }
}

// MARK: - System Cursor Seed & Classification

nonisolated extension CursorShapeMonitor {
  private static let cursorSeedFn: (@convention(c) () -> Int32)? = {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
          let sym = dlsym(handle, "CGSCurrentCursorSeed")
    else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
  }()

  static let defaultReadSeed: @Sendable () -> Int32? = {
    cursorSeedFn?()
  }

  static let defaultSampleCursor: @Sendable () async -> CursorSample? = {
    let seed = defaultReadSeed()
    let shape = await MainActor.run {
      CursorShapeClassifier.shared.currentSystemShape()
    }
    return CursorSample(seed: seed, shape: shape)
  }
}

/// Classifies `NSCursor` instances into canonical `CursorShape` values by comparing image fingerprints
/// (`CGImage` pixel buffer / TIFF SHA-256) and unique `(size, hotSpot)` geometry.
@MainActor
final class CursorShapeClassifier {
  nonisolated struct MetricsKey: Hashable, Sendable {
    var widthTenths: Int
    var heightTenths: Int
    var hotX: Int
    var hotY: Int

    init(size: CGSize, hotSpot: CGPoint) {
      self.widthTenths = Int((size.width * 10).rounded())
      self.heightTenths = Int((size.height * 10).rounded())
      self.hotX = Int((hotSpot.x * 10).rounded())
      self.hotY = Int((hotSpot.y * 10).rounded())
    }
  }

  nonisolated struct ReferenceTable: Sendable {
    var byImageHash: [String: CursorShape]
    var byTiffHash: [String: CursorShape]
    var byMetrics: [MetricsKey: CursorShape]
    var arrowSize: CGSize
  }

  static let shared = CursorShapeClassifier()
  private var cachedTable: ReferenceTable?

  func currentSystemShape() -> CursorShape {
    guard let cursor = NSCursor.currentSystem else { return .arrow }
    return classify(cursor)
  }

  func classify(_ cursor: NSCursor) -> CursorShape {
    let table = referenceTable()
    let fingerprint = Self.fingerprint(cursor)
    return Self.classify(
      imageHashes: fingerprint.imageHashes,
      tiffHash: fingerprint.tiffHash,
      size: fingerprint.size,
      hotSpot: fingerprint.hotSpot,
      references: table
    )
  }

  /// Pure classification helper for deterministic unit testing.
  nonisolated static func classify(
    imageHashes: [String],
    tiffHash: String?,
    size: CGSize,
    hotSpot: CGPoint,
    references: ReferenceTable
  ) -> CursorShape {
    for hash in imageHashes {
      if let matched = references.byImageHash[hash] {
        return matched
      }
    }
    if let tiffHash, let matched = references.byTiffHash[tiffHash] {
      return matched
    }
    let key = MetricsKey(size: size, hotSpot: hotSpot)
    if let matched = references.byMetrics[key] {
      return matched
    }
    return .arrow
  }

  private func referenceTable() -> ReferenceTable {
    let currentArrowSize = NSCursor.arrow.image.size
    if let cachedTable, cachedTable.arrowSize == currentArrowSize {
      return cachedTable
    }
    let candidates: [(NSCursor, CursorShape)] = [
      (.arrow, .arrow),
      (.iBeam, .iBeam),
      (.iBeamCursorForVerticalLayout, .iBeam),
      (.pointingHand, .pointingHand),
      (.openHand, .openHand),
      (.closedHand, .closedHand),
      (.crosshair, .crosshair),
      (.resizeLeftRight, .resizeLeftRight),
      (.resizeLeft, .resizeLeftRight),
      (.resizeRight, .resizeLeftRight),
      (.columnResize, .resizeLeftRight),
      (.resizeUpDown, .resizeUpDown),
      (.resizeUp, .resizeUpDown),
      (.resizeDown, .resizeUpDown),
      (.rowResize, .resizeUpDown),
    ]

    var byImageHash: [String: CursorShape] = [:]
    var byTiffHash: [String: CursorShape] = [:]
    var metricBuckets: [MetricsKey: Set<CursorShape>] = [:]

    for (cursor, shape) in candidates {
      let fp = Self.fingerprint(cursor)
      for hash in fp.imageHashes where byImageHash[hash] == nil {
        byImageHash[hash] = shape
      }
      if let tiffHash = fp.tiffHash, byTiffHash[tiffHash] == nil {
        byTiffHash[tiffHash] = shape
      }
      if fp.size.width > 0, fp.size.height > 0 {
        let key = MetricsKey(size: fp.size, hotSpot: fp.hotSpot)
        metricBuckets[key, default: []].insert(shape)
      }
    }

    var byMetrics: [MetricsKey: CursorShape] = [:]
    for (key, shapes) in metricBuckets where shapes.count == 1 {
      if let only = shapes.first {
        byMetrics[key] = only
      }
    }

    let built = ReferenceTable(
      byImageHash: byImageHash,
      byTiffHash: byTiffHash,
      byMetrics: byMetrics,
      arrowSize: currentArrowSize
    )
    cachedTable = built
    return built
  }

  private static func fingerprint(_ cursor: NSCursor) -> (imageHashes: [String], tiffHash: String?, size: CGSize, hotSpot: CGPoint) {
    let image = cursor.image
    var imageHashes: [String] = []
    if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
       let data = cg.dataProvider?.data as Data? {
      imageHashes.append("\(cg.width)x\(cg.height):\(sha256Hex(data))")
    }
    for rep in image.representations {
      if let cg = rep.cgImage(forProposedRect: nil, context: nil, hints: nil),
         let data = cg.dataProvider?.data as Data? {
        let tag = "\(cg.width)x\(cg.height):\(sha256Hex(data))"
        if !imageHashes.contains(tag) {
          imageHashes.append(tag)
        }
      }
    }
    let tiffHash = image.tiffRepresentation.map(sha256Hex)
    return (imageHashes, tiffHash, image.size, cursor.hotSpot)
  }

  private nonisolated static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
