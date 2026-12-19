@preconcurrency import AVFoundation
import CoreAudio
import Darwin
import Foundation
import Synchronization

/// Tracks real-time non-silent PCM audio observed from `SystemAudioTap` and coordinates post-pause silence confirmation.
///
/// Designed for safe invocation directly from capture/audio callbacks without heap allocations and independent of
/// `AudioPipeline.isEnabled` (so playback is still detected even when the phone muted its own playback stream).
public final class AudioActivityTracker: Sendable {
  /// -80 dBFS peak threshold: filters quantization noise and digital silence while catching quiet media playback.
  public static let defaultSilenceThreshold: Float = 1e-4
  /// Window within which observed non-silent audio counts as "currently playing" at disconnect time.
  public static let defaultRecentActivityWindowNs: UInt64 = 1_500_000_000
  /// Consecutive post-pause silence required before releasing the muted tap early.
  public static let defaultSilenceConfirmDurationNs: UInt64 = 100_000_000

  private struct State {
    var lastActiveUptimeNs: UInt64?
    var isMonitoringSilence = false
    var requiredSilentNs: UInt64 = AudioActivityTracker.defaultSilenceConfirmDurationNs
    var postPauseSilentNs: UInt64 = 0
    var silenceAlreadyReached = false
    var cancelled = false
    var silenceWaiter: CheckedContinuation<Bool, Never>?
  }

  private let silenceThreshold: Float
  private let clockNs: @Sendable () -> UInt64
  private let state = Mutex<State>(State())

  public init(
    silenceThreshold: Float = AudioActivityTracker.defaultSilenceThreshold,
    clockNs: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
  ) {
    self.silenceThreshold = max(0, silenceThreshold)
    self.clockNs = clockNs
  }

  /// Inspects a captured `AVAudioPCMBuffer` (interleaved or planar) for non-silent sample activity and updates
  /// post-pause silence accumulation when monitoring is armed.
  public func observe(_ buffer: AVAudioPCMBuffer) {
    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0 else { return }

    let sampleRate = max(buffer.format.sampleRate, 1.0)
    let durationNs = UInt64((Double(frameCount) / sampleRate) * 1_000_000_000.0)
    let isSilent = Self.bufferIsSilent(buffer, frameCount: frameCount, threshold: silenceThreshold)
    observeChunk(isSilent: isSilent, durationNs: durationNs)
  }

  /// Records a classified audio chunk directly (also used by deterministic unit tests).
  public func observeChunk(isSilent: Bool, durationNs: UInt64, nowNs: UInt64? = nil) {
    let timestamp = isSilent ? 0 : (nowNs ?? clockNs())
    let waiterToResume: CheckedContinuation<Bool, Never>? = state.withLock { s in
      if !isSilent {
        s.lastActiveUptimeNs = timestamp
        s.postPauseSilentNs = 0
        return nil
      }
      guard s.isMonitoringSilence, !s.silenceAlreadyReached, !s.cancelled else {
        return nil
      }
      s.postPauseSilentNs &+= durationNs
      guard s.postPauseSilentNs >= s.requiredSilentNs else {
        return nil
      }
      s.silenceAlreadyReached = true
      let waiter = s.silenceWaiter
      s.silenceWaiter = nil
      return waiter
    }
    waiterToResume?.resume(returning: true)
  }

  /// Returns `true` if non-silent audio was observed within `windowNs` of `nowNs` (defaults to current uptime).
  public func wasRecentlyActive(
    within windowNs: UInt64 = AudioActivityTracker.defaultRecentActivityWindowNs,
    nowNs: UInt64? = nil
  ) -> Bool {
    let current = nowNs ?? clockNs()
    return state.withLock { s in
      guard let last = s.lastActiveUptimeNs else { return false }
      guard current >= last else { return true }
      return (current - last) <= windowNs
    }
  }

  /// Arms fresh post-pause silence confirmation. Clears any pre-pause accumulated silence so only silence observed
  /// after dispatching the pause command can release the mute-hold early.
  public func beginPostPauseSilenceMonitoring(
    requiredSilentNs: UInt64 = AudioActivityTracker.defaultSilenceConfirmDurationNs
  ) {
    let staleWaiter: CheckedContinuation<Bool, Never>? = state.withLock { s in
      s.isMonitoringSilence = true
      s.requiredSilentNs = requiredSilentNs
      s.postPauseSilentNs = 0
      s.silenceAlreadyReached = (requiredSilentNs == 0)
      s.cancelled = false
      if s.silenceAlreadyReached {
        let waiter = s.silenceWaiter
        s.silenceWaiter = nil
        return waiter
      }
      return nil
    }
    staleWaiter?.resume(returning: true)
  }

  /// Suspends until `requiredSilentNs` of consecutive post-pause silence is observed (`true`), or until cancelled
  /// via `cancelSilenceWait()` or task cancellation (`false`). Guaranteed to resume its continuation exactly once.
  public func waitForPostPauseSilence() async -> Bool {
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let (immediateResult, previousWaiter): (Bool?, CheckedContinuation<Bool, Never>?) = state.withLock { s in
          if s.cancelled || Task.isCancelled {
            return (false, nil)
          }
          if s.silenceAlreadyReached {
            return (true, nil)
          }
          let previous = s.silenceWaiter
          s.silenceWaiter = continuation
          return (nil, previous)
        }
        previousWaiter?.resume(returning: false)
        if let immediateResult {
          continuation.resume(returning: immediateResult)
        }
      }
    } onCancel: {
      cancelSilenceWait()
    }
  }

  /// Cancels any pending `waitForPostPauseSilence()` waiter immediately.
  public func cancelSilenceWait() {
    let waiterToResume: CheckedContinuation<Bool, Never>? = state.withLock { s in
      s.cancelled = true
      let waiter = s.silenceWaiter
      s.silenceWaiter = nil
      return waiter
    }
    waiterToResume?.resume(returning: false)
  }

  private static func bufferIsSilent(
    _ buffer: AVAudioPCMBuffer,
    frameCount: Int,
    threshold: Float
  ) -> Bool {
    let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    let commonFormat = buffer.format.commonFormat

    for audioBuffer in abl {
      guard let raw = audioBuffer.mData else { continue }
      let byteCount = Int(audioBuffer.mDataByteSize)
      guard byteCount > 0 else { continue }

      switch commonFormat {
      case .pcmFormatFloat32:
        let sampleCount = min(byteCount / MemoryLayout<Float>.size, frameCount * Int(max(1, audioBuffer.mNumberChannels)))
        let samples = raw.assumingMemoryBound(to: Float.self)
        for i in 0..<sampleCount {
          if abs(samples[i]) > threshold { return false }
        }
      case .pcmFormatFloat64:
        let thresholdD = Double(threshold)
        let sampleCount = min(byteCount / MemoryLayout<Double>.size, frameCount * Int(max(1, audioBuffer.mNumberChannels)))
        let samples = raw.assumingMemoryBound(to: Double.self)
        for i in 0..<sampleCount {
          if abs(samples[i]) > thresholdD { return false }
        }
      case .pcmFormatInt16:
        let thresholdScaled = Float(Int16.max) * threshold
        let sampleCount = min(byteCount / MemoryLayout<Int16>.size, frameCount * Int(max(1, audioBuffer.mNumberChannels)))
        let samples = raw.assumingMemoryBound(to: Int16.self)
        for i in 0..<sampleCount {
          if abs(Float(samples[i])) > thresholdScaled { return false }
        }
      case .pcmFormatInt32:
        let thresholdScaled = Double(Int32.max) * Double(threshold)
        let sampleCount = min(byteCount / MemoryLayout<Int32>.size, frameCount * Int(max(1, audioBuffer.mNumberChannels)))
        let samples = raw.assumingMemoryBound(to: Int32.self)
        for i in 0..<sampleCount {
          if abs(Double(samples[i])) > thresholdScaled { return false }
        }
      default:
        let floatCount = byteCount / MemoryLayout<Float>.size
        if floatCount > 0 {
          let samples = raw.assumingMemoryBound(to: Float.self)
          for i in 0..<floatCount {
            if abs(samples[i]) > threshold { return false }
          }
        }
      }
    }
    return true
  }
}

/// Transfers ownership of a still-muted `SystemAudioTapping` handle from `ScreenStreamer` to
/// `DisconnectMediaPauseController` so local speakers remain silenced until media pauses or the hold expires.
///
/// Idempotent and RAII-safe: dropping a handoff without calling `stop()` automatically releases the tap once.
public final class MutedAudioHandoff: Sendable {
  public let activity: AudioActivityTracker
  private let tapBox: Mutex<(any SystemAudioTapping)?>

  public init(tap: any SystemAudioTapping, activity: AudioActivityTracker) {
    self.tapBox = Mutex(tap)
    self.activity = activity
  }

  deinit {
    stop()
  }

  public var isActive: Bool {
    tapBox.withLock { $0 != nil }
  }

  /// Cancels silence waiting and stops the underlying audio tap at most once.
  public func stop() {
    activity.cancelSilenceWait()
    let tap: (any SystemAudioTapping)? = tapBox.withLock { current in
      let taken = current
      current = nil
      return taken
    }
    tap?.stop()
  }
}
