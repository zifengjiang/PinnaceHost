@preconcurrency import AVFoundation
import Darwin
import Dispatch
import Foundation
import os
import PinnaceProtocol

private let audioLog = Logger.host("AudioPipeline")

/// Network path hint used by `.auto` audio profile selection.
public enum AudioPathHint: Equatable, Sendable {
  case lanDirect
  case wanOrRelayed
}

/// Complete Host-side audio capture -> Mastering SRC -> ring buffer -> strict metronomic pacer pipeline.
///
/// Design invariants:
/// - Runs on a dedicated `.userInteractive` serial queue (`queue`) decoupled from video encoding and Core Audio callbacks.
/// - Emits **at most one packet per strict pacer tick** (5 ms for 240-frame PCM16, 10 ms for 480-frame Opus/AAC-ELD),
///   eliminating burst transmission even when Core Audio delivers large hardware quanta (e.g. 512–2048 frames).
/// - Locks canonical intermediate audio to 48 kHz stereo Float32 at 0 dB unity gain with zero implicit AGC or limiting.
/// - Supports seamless mid-session profile hot-switching while keeping v0.1.4 legacy AAC-ELD as the unconfigured default.
public final class AudioPipeline: @unchecked Sendable {
  private static let channels = AudioCodecEngine.channels
  private static let sampleRate = AudioCodecEngine.sampleRate
  private static let silenceAfterFrames = 4_800 // 100 ms at 48 kHz
  private static let silenceThreshold: Float = 1e-6 // -120 dBFS
  private static let ringCapacityFrames = 16_384 // ~341.3 ms at 48 kHz
  private static let ringMask = ringCapacityFrames - 1
  private static let lowLatencyMaxBufferedFrames = 2_880 // 60 ms hard backpressure cap
  private static let lowLatencyDropTargetFrames = 960 // 20 ms after backpressure trim
  private static let qualityPriorityMaxBufferedFrames = 6_720 // 140 ms cap for 20 ms framing + 512f quanta
  private static let qualityPriorityDropTargetFrames = 1_920 // 40 ms after backpressure trim

  public let queue: DispatchQueue

  private let send: @Sendable (Data) -> Void
  private let sendReliable: (@Sendable (Data) -> Void)?
  private let resampler = CanonicalAudioResampler()
  private var engine: AudioCodecEngine

  private var isEnabled: Bool
  private var isStopped = false

  // Pre-allocated interleaved stereo Float32 ring buffer.
  private var ringStorage: [Float]
  private var ringReadFrame = 0
  private var ringWriteFrame = 0
  private var bufferedFrames = 0
  private var frameScratch: [Float]
  private var canonicalChunk: [Float] = []

  // Timing, pacing & framing state (queue-confined).
  private let queueSpecificKey = DispatchSpecificKey<UInt8>()
  private var headCapturedAtUs: UInt64 = 0
  private var observedQuantumFrames: Int = 512
  private var silentFrames = 0
  private var pendingSilenceDrain = false
  private var isInSilence = false
  private var pendingDiscontinuity = false
  private var generation: UInt8 = 0
  private var sequence: UInt32 = 0

  private var pacerTimer: DispatchSourceTimer?
  private var isPacerActive = false
  private var nextTickUptimeNs: UInt64 = 0

  public init(
    enabled: Bool = true,
    initialProfile: AudioProfile = .legacyAACELD,
    queue: DispatchQueue = DispatchQueue(label: "PinnaceHost.audio", qos: .userInteractive),
    send: @escaping @Sendable (Data) -> Void,
    sendReliable: (@Sendable (Data) -> Void)? = nil
  ) {
    let initialEngine = AudioCodecEngine(
      profile: initialProfile,
      requestedBitrate: nil,
      generation: 0,
      deliveryMode: .lowLatency
    ) ?? AudioCodecEngine(profile: .pcmLossless, requestedBitrate: nil, generation: 0, deliveryMode: .lowLatency)!
    self.queue = queue
    self.send = send
    self.sendReliable = sendReliable
    self.engine = initialEngine
    self.isEnabled = enabled
    self.ringStorage = [Float](repeating: 0, count: Self.ringCapacityFrames * Self.channels)
    self.frameScratch = [Float](repeating: 0, count: 960 * Self.channels)
    queue.setSpecific(key: queueSpecificKey, value: 1)
  }

  deinit {
    stop()
  }

  public var currentConfig: AudioStreamConfig {
    queue.sync { engine.config }
  }

  public var currentDeliveryMode: AudioDeliveryMode {
    queue.sync { engine.deliveryMode }
  }

  public func setEnabled(_ on: Bool) {
    queue.async { [self] in
      guard !isStopped, on != isEnabled else { return }
      isEnabled = on
      if !on {
        clearBufferingStateLocked(resetResampler: true)
      }
    }
  }

  /// Switches the active encoding/framing profile seamlessly mid-session and returns the applied concrete config.
  @discardableResult
  public func configure(
    profile: AudioProfile,
    bitrate: Int?,
    pathHint: AudioPathHint,
    deliveryMode: AudioDeliveryMode = .lowLatency,
    beforePacerResume: (@Sendable (AudioStreamConfig) -> Void)? = nil
  ) -> AudioStreamConfig {
    queue.sync {
      guard !isStopped else { return engine.config }
      let resolved: AudioProfile = switch profile {
      case .auto:
        pathHint == .lanDirect ? .pcmLossless : .opusHigh
      default:
        profile
      }
      let wrapped = generation &+ 1
      let nextGeneration: UInt8 = wrapped == 0 ? 1 : wrapped
      guard let nextEngine = AudioCodecEngine(
        profile: resolved,
        requestedBitrate: bitrate,
        generation: nextGeneration,
        deliveryMode: deliveryMode
      ) else {
        return engine.config
      }

      generation = nextGeneration
      sequence = 0
      pendingDiscontinuity = true
      isInSilence = false
      pendingSilenceDrain = false
      silentFrames = 0
      engine = nextEngine
      ensureFrameScratchCapacityLocked(frames: nextEngine.frameSamples)

      audioLog.notice(
        "Audio profile configured: profile=\(nextEngine.config.profile.rawValue) codec=\(nextEngine.config.codec.rawValue) mode=\(nextEngine.deliveryMode.rawValue) frameMs=\(nextEngine.config.frameDurationMs) bitrate=\(nextEngine.config.bitrate) gen=\(nextGeneration)"
      )

      beforePacerResume?(nextEngine.config)

      if isEnabled, bufferedFrames >= nextEngine.frameSamples, !isPacerActive {
        armPacerLocked(initialDelayNs: 0)
      }
      return nextEngine.config
    }
  }

  /// Ingests one captured PCM buffer from `SystemAudioTap` (or unit tests) and wakes the strict pacer.
  public func ingest(_ pcm: AVAudioPCMBuffer, capturedAtUs: UInt64 = AudioPipeline.uptimeMicros()) {
    queue.async { [self] in
      ingestOnQueue(pcm, capturedAtUs: capturedAtUs)
    }
  }

  /// Blocks until all previously enqueued `ingest`/`setEnabled` work has executed on `queue` (for deterministic tests).
  public func flushQueueForTesting() {
    queue.sync {}
  }

  public func stop() {
    let runStop = { [self] in
      guard !isStopped else { return }
      isStopped = true
      cancelPacerTimerLocked()
      ringReadFrame = 0
      ringWriteFrame = 0
      bufferedFrames = 0
      resampler.reset()
      engine.reset()
    }
    if DispatchQueue.getSpecific(key: queueSpecificKey) != nil {
      runStop()
    } else {
      queue.sync(execute: runStop)
    }
  }

  private func ingestOnQueue(_ pcm: AVAudioPCMBuffer, capturedAtUs: UInt64) {
    guard !isStopped, isEnabled else { return }

    canonicalChunk.removeAll(keepingCapacity: true)
    let convertedFrames = resampler.convert(pcm, appendingTo: &canonicalChunk)
    guard convertedFrames > 0 else { return }

    let chunkIsSilent = Self.isSilent(canonicalChunk, frameCount: convertedFrames)
    silentFrames = chunkIsSilent ? (silentFrames + convertedFrames) : 0

    if silentFrames >= Self.silenceAfterFrames {
      if !isInSilence {
        pendingSilenceDrain = true
        if bufferedFrames < engine.frameSamples {
          finishSilenceTransitionLocked()
        } else if !isPacerActive {
          armPacerLocked(initialDelayNs: 0)
        }
      }
      return
    }

    if isInSilence {
      isInSilence = false
      pendingDiscontinuity = true
    }
    pendingSilenceDrain = false

    let clampedQuantum = min(engine.frameSamples * 4, max(engine.frameSamples, convertedFrames))
    observedQuantumFrames = max(engine.frameSamples, (observedQuantumFrames * 3 + clampedQuantum) / 4)

    appendCanonicalFramesLocked(canonicalChunk, frameCount: convertedFrames, capturedAtUs: capturedAtUs)

    let startCushion = min(engine.frameSamples * 3, max(engine.frameSamples, observedQuantumFrames))
    if !isPacerActive, bufferedFrames >= startCushion {
      armPacerLocked(initialDelayNs: 0)
    }
  }

  private func appendCanonicalFramesLocked(_ samples: [Float], frameCount: Int, capturedAtUs: UInt64) {
    var sourceFrameOffset = 0
    var framesToWrite = frameCount
    if framesToWrite >= Self.ringCapacityFrames {
      let skip = framesToWrite - (Self.ringCapacityFrames - 1)
      sourceFrameOffset = skip
      framesToWrite = Self.ringCapacityFrames - 1
    }

    if bufferedFrames == 0 {
      let skippedUs = UInt64((Double(sourceFrameOffset) * 1_000_000.0) / Double(Self.sampleRate))
      headCapturedAtUs = capturedAtUs &+ skippedUs
    } else if bufferedFrames + framesToWrite > Self.ringCapacityFrames {
      let overflow = bufferedFrames + framesToWrite - Self.ringCapacityFrames
      advanceRingReadLocked(byFrames: overflow)
      pendingDiscontinuity = true
    }

    for i in 0..<framesToWrite {
      let srcIdx = (sourceFrameOffset + i) * Self.channels
      let dstIdx = ((ringWriteFrame + i) & Self.ringMask) * Self.channels
      ringStorage[dstIdx] = samples[srcIdx]
      ringStorage[dstIdx + 1] = samples[srcIdx + 1]
    }
    ringWriteFrame = (ringWriteFrame + framesToWrite) & Self.ringMask
    bufferedFrames += framesToWrite

    // Hard backpressure cap prevents stale audio buildup if Core Audio bursts or the pacer was delayed.
    let capFrames = engine.deliveryMode == .qualityPriority
      ? Self.qualityPriorityMaxBufferedFrames
      : Self.lowLatencyMaxBufferedFrames
    if bufferedFrames > capFrames {
      let target = engine.deliveryMode == .qualityPriority
        ? Self.qualityPriorityDropTargetFrames
        : Self.lowLatencyDropTargetFrames
      let drop = bufferedFrames - target
      advanceRingReadLocked(byFrames: drop)
      pendingDiscontinuity = true
    }
  }

  private func advanceRingReadLocked(byFrames count: Int) {
    let actual = min(bufferedFrames, max(0, count))
    guard actual > 0 else { return }
    ringReadFrame = (ringReadFrame + actual) & Self.ringMask
    bufferedFrames -= actual
    headCapturedAtUs &+= UInt64((Double(actual) * 1_000_000.0) / Double(Self.sampleRate))
  }

  private func pacerTickLocked() {
    guard !isStopped, isEnabled, isPacerActive else { return }

    let frameSamples = engine.frameSamples
    guard bufferedFrames >= frameSamples else {
      if pendingSilenceDrain {
        finishSilenceTransitionLocked()
      } else {
        pausePacerLocked()
      }
      return
    }

    ensureFrameScratchCapacityLocked(frames: frameSamples)
    for i in 0..<frameSamples {
      let srcIdx = ((ringReadFrame + i) & Self.ringMask) * Self.channels
      frameScratch[i * 2] = ringStorage[srcIdx]
      frameScratch[i * 2 + 1] = ringStorage[srcIdx + 1]
    }
    let chunkCapturedAtUs = headCapturedAtUs
    advanceRingReadLocked(byFrames: frameSamples)

    let sampleCount = frameSamples * Self.channels
    let encodedPayload: Data? = frameScratch.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return nil }
      return engine.encode(interleavedStereo48k: UnsafeBufferPointer(start: base, count: sampleCount))
    }

    if let encodedPayload, !encodedPayload.isEmpty {
      if engine.isFramed {
        let nowUs = Self.uptimeMicros()
        let captureDelayUs = UInt32(clamping: nowUs >= chunkCapturedAtUs ? (nowUs - chunkCapturedAtUs) : 0)
        var flags: AudioPacketFlags = []
        if pendingDiscontinuity {
          flags.insert(.discontinuity)
        }
        let packet = AudioPacket(
          flags: flags,
          codec: engine.config.codec,
          generation: engine.config.generation,
          channels: UInt8(Self.channels),
          sampleFrames: UInt16(frameSamples),
          sequence: sequence,
          sentAtUs: nowUs,
          captureDelayUs: captureDelayUs,
          payload: encodedPayload
        )
        sequence &+= 1
        pendingDiscontinuity = false
        emitPacketLocked(packet.encode())
      } else {
        pendingDiscontinuity = false
        emitPacketLocked(encodedPayload)
      }
    }

    guard bufferedFrames >= frameSamples else {
      if pendingSilenceDrain {
        finishSilenceTransitionLocked()
      } else {
        pausePacerLocked()
      }
      return
    }

    // Gentle drift trim: speed up interval by 10% (4.5 ms / 9.0 ms) when buffer runs slightly ahead,
    // never bursting two packets back-to-back in a single tick.
    let nominalNs = UInt64(frameSamples) * 1_000_000_000 / UInt64(Self.sampleRate)
    let targetBuffer = max(frameSamples, observedQuantumFrames)
    let stepNs = bufferedFrames > targetBuffer + frameSamples * 2 ? (nominalNs * 9 / 10) : nominalNs

    let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let planned = nextTickUptimeNs &+ stepNs
    nextTickUptimeNs = planned > nowNs ? planned : (nowNs &+ stepNs)
    scheduleNextTimerFireLocked(atUptimeNs: nextTickUptimeNs)
  }

  private func armPacerLocked(initialDelayNs: UInt64) {
    let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    nextTickUptimeNs = nowNs &+ initialDelayNs
    isPacerActive = true
    if pacerTimer == nil {
      let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
      timer.setEventHandler { [weak self] in
        self?.pacerTickLocked()
      }
      timer.resume()
      pacerTimer = timer
    }
    scheduleNextTimerFireLocked(atUptimeNs: nextTickUptimeNs)
  }

  private func scheduleNextTimerFireLocked(atUptimeNs targetNs: UInt64) {
    guard let pacerTimer else { return }
    pacerTimer.schedule(
      deadline: DispatchTime(uptimeNanoseconds: targetNs),
      repeating: .never,
      leeway: .microseconds(500)
    )
  }

  private func finishSilenceTransitionLocked() {
    isInSilence = true
    pendingSilenceDrain = false
    clearBufferingStateLocked(resetResampler: true)
    emitSilenceMarkerLocked()
  }

  private func pausePacerLocked() {
    isPacerActive = false
    pacerTimer?.schedule(deadline: .distantFuture, repeating: .never)
  }

  private func cancelPacerTimerLocked() {
    isPacerActive = false
    pacerTimer?.cancel()
    pacerTimer = nil
  }

  private func clearBufferingStateLocked(resetResampler: Bool) {
    pausePacerLocked()
    ringReadFrame = 0
    ringWriteFrame = 0
    bufferedFrames = 0
    headCapturedAtUs = 0
    pendingSilenceDrain = false
    if resetResampler {
      resampler.reset()
    }
    engine.reset()
  }

  private func emitSilenceMarkerLocked() {
    if engine.isFramed {
      let nowUs = Self.uptimeMicros()
      let packet = AudioPacket(
        flags: .silence,
        codec: engine.config.codec,
        generation: engine.config.generation,
        channels: UInt8(Self.channels),
        sampleFrames: 0,
        sequence: sequence,
        sentAtUs: nowUs,
        captureDelayUs: 0,
        payload: Data()
      )
      sequence &+= 1
      emitPacketLocked(packet.encode())
    } else if engine.config.profile == .legacyAACELD {
      // Legacy unframed empty Data() silence marker is strictly restricted to legacy AAC-ELD datagram mode.
      send(Data())
    }
  }

  private func emitPacketLocked(_ data: Data) {
    if engine.deliveryMode == .qualityPriority, let sendReliable {
      sendReliable(data)
    } else {
      send(data)
    }
  }

  private func ensureFrameScratchCapacityLocked(frames: Int) {
    let needed = frames * Self.channels
    if frameScratch.count != needed {
      frameScratch = [Float](repeating: 0, count: needed)
    }
  }

  private static func isSilent(_ samples: [Float], frameCount: Int) -> Bool {
    let total = min(samples.count, frameCount * channels)
    for i in 0..<total where abs(samples[i]) > silenceThreshold {
      return false
    }
    return true
  }

  public static func uptimeMicros() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000
  }
}
