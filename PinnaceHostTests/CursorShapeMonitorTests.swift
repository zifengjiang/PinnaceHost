import CoreGraphics
import Dispatch
import Foundation
import PinnaceProtocol
import Synchronization
import Testing

@Suite("CursorShapeMonitor")
nonisolated struct CursorShapeMonitorTests {
  private struct Emitted: Equatable, Sendable {
    var sessionID: UUID
    var response: ControlResponse
  }

  @Test("Subscribe pushes initial shape, deduplicates unchanged seed/shape, and emits only on change")
  func optInDedupAndTransitions() async throws {
    let queue = DispatchQueue(label: "test.cursorShape.dedup")
    let seed = Mutex<Int32>(1)
    let currentShape = Mutex<CursorShape>(.arrow)
    let sampleCount = Mutex(0)
    let emitted = Mutex<[Emitted]>([])
    let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    let sessionA = UUID()
    let sessionB = UUID()

    let monitor = CursorShapeMonitor(
      queue: queue,
      pollInterval: .milliseconds(15),
      minInputSampleInterval: .milliseconds(5),
      readSeed: { seed.withLock { $0 } },
      sampleCursor: {
        sampleCount.withLock { $0 += 1 }
        return CursorShapeMonitor.CursorSample(
          seed: seed.withLock { $0 },
          shape: currentShape.withLock { $0 }
        )
      },
      send: { response, sessionID in
        emitted.withLock { $0.append(Emitted(sessionID: sessionID, response: response)) }
        continuation.yield()
      }
    )

    // Unsubscribed sessions never trigger sampling or receive cursorShape.
    monitor.pointerDidMove()
    try await Task.sleep(for: .milliseconds(35))
    #expect(sampleCount.withLock { $0 } == 0)
    #expect(emitted.withLock { $0.isEmpty })

    // Subscribe triggers initial cursorShape push.
    monitor.subscribe(session: sessionA)
    var iterator = stream.makeAsyncIterator()
    _ = await iterator.next()
    #expect(emitted.withLock { $0 } == [Emitted(sessionID: sessionA, response: .cursorShape(shape: .arrow))])

    // Unchanged seed avoids extra AppKit sampling and emits nothing.
    let countAfterInitial = sampleCount.withLock { $0 }
    try await Task.sleep(for: .milliseconds(45))
    #expect(sampleCount.withLock { $0 } == countAfterInitial)
    #expect(emitted.withLock { $0.count } == 1)

    // Seed changes without shape changing: samples, but emits zero redundant traffic.
    seed.withLock { $0 = 2 }
    try await Task.sleep(for: .milliseconds(35))
    #expect(sampleCount.withLock { $0 } > countAfterInitial)
    #expect(emitted.withLock { $0.count } == 1)

    // Shape changes across all remaining CursorShape values -> emitted once per transition.
    let transitions: [CursorShape] = [
      .iBeam, .pointingHand, .openHand, .closedHand, .crosshair, .resizeLeftRight, .resizeUpDown,
    ]
    for (idx, nextShape) in transitions.enumerated() {
      currentShape.withLock { $0 = nextShape }
      seed.withLock { $0 = Int32(10 + idx) }
      try await Task.sleep(for: .milliseconds(8))
      monitor.pointerDidMove()
      _ = await iterator.next()
    }

    let expected = ([CursorShape.arrow] + transitions).map {
      Emitted(sessionID: sessionA, response: .cursorShape(shape: $0))
    }
    #expect(emitted.withLock { $0 } == expected)
    #expect(emitted.withLock { $0.allSatisfy { $0.sessionID != sessionB } })

    monitor.unsubscribe(session: sessionA)
    queue.sync {}
    let countAtEnd = sampleCount.withLock { $0 }
    try await Task.sleep(for: .milliseconds(35))
    #expect(sampleCount.withLock { $0 } == countAtEnd)
  }

  @Test("Classifier matches image hashes, TIFF hashes, unique metrics, and falls back to arrow")
  func classifierMatchesAllSignals() {
    let keyIBeam = CursorShapeClassifier.MetricsKey(size: CGSize(width: 23, height: 22), hotSpot: CGPoint(x: 12, y: 11))
    let table = CursorShapeClassifier.ReferenceTable(
      byImageHash: ["46x44:ibeam": .iBeam, "64x64:hand": .pointingHand],
      byTiffHash: ["tiff-crosshair": .crosshair],
      byMetrics: [keyIBeam: .iBeam],
      arrowSize: CGSize(width: 28, height: 40)
    )

    #expect(CursorShapeClassifier.classify(
      imageHashes: ["46x44:ibeam"], tiffHash: nil, size: .zero, hotSpot: .zero, references: table
    ) == .iBeam)

    #expect(CursorShapeClassifier.classify(
      imageHashes: [], tiffHash: "tiff-crosshair", size: .zero, hotSpot: .zero, references: table
    ) == .crosshair)

    #expect(CursorShapeClassifier.classify(
      imageHashes: [], tiffHash: nil, size: CGSize(width: 23, height: 22), hotSpot: CGPoint(x: 12, y: 11), references: table
    ) == .iBeam)

    #expect(CursorShapeClassifier.classify(
      imageHashes: ["unknown"], tiffHash: "unknown", size: CGSize(width: 99, height: 99), hotSpot: .zero, references: table
    ) == .arrow)
  }
}
