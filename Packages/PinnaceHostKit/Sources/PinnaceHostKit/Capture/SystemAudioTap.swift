import CoreAudio
@preconcurrency import AVFoundation
import Darwin
import Foundation
import os
import PinnaceProtocol
import Synchronization

private let log = Logger.host("SystemAudioTap")

/// Live capture diagnostics reported back in `AudioStreamConfig` for client telemetry.
public struct AudioCaptureDiagnostics: Equatable, Sendable {
  public var sourceSampleRate: Int
  public var capturePath: String
  public var bufferFrames: Int
  public var muteHostAudio: Bool

  public init(sourceSampleRate: Int, capturePath: String, bufferFrames: Int, muteHostAudio: Bool) {
    self.sourceSampleRate = sourceSampleRate
    self.capturePath = capturePath
    self.bufferFrames = bufferFrames
    self.muteHostAudio = muteHostAudio
  }
}

/// Pure topology & sample-rate helpers for `SystemAudioTap`, separated so unit tests can verify Core Audio setup
/// invariants without opening a live hardware tap.
public enum SystemAudioTapTopology {
  /// Default Mac speaker mute policy for tapped sessions (`CATapMutedWhenTapped`): mute local Mac speakers while
  /// streaming full-level audio to the client.
  public static let defaultMuteHostAudio: Bool = true

  /// Tap-only private aggregate device: attaches NO output sub-device and disables Core Audio's sub-tap drift SRC,
  /// so the tap runs natively at 48,000 Hz even when the Mac's built-in speakers are set to 44,100 Hz.
  public static func makeTapOnlyAggregateDescription(
    tapUUID: String,
    uid: String = UUID().uuidString
  ) -> [String: Any] {
    [
      kAudioAggregateDeviceNameKey: "Pinnace System Audio",
      kAudioAggregateDeviceUIDKey: uid,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapDriftCompensationKey: false, kAudioSubTapUIDKey: tapUUID],
      ],
    ]
  }

  /// Fallback aggregate device attaching the default output device (without drift compensation SRC) if a tap-only
  /// aggregate is ever refused on an older/unusual HAL configuration.
  public static func makeFallbackAggregateDescription(
    tapUUID: String,
    outputUID: String,
    uid: String = UUID().uuidString
  ) -> [String: Any] {
    [
      kAudioAggregateDeviceNameKey: "Pinnace System Audio",
      kAudioAggregateDeviceUIDKey: uid,
      kAudioAggregateDeviceMainSubDeviceKey: outputUID,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
      kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapDriftCompensationKey: false, kAudioSubTapUIDKey: tapUUID],
      ],
    ]
  }

  /// Uses the aggregate device's actual nominal rate when valid so buffers are never tagged with a mismatched tap
  /// rate (e.g., 44.1 kHz aggregate samples tagged as 48 kHz).
  public static func effectiveSampleRate(tapRate: Double, aggregateNominalRate: Double?) -> Double {
    if let aggregateNominalRate, aggregateNominalRate.isFinite, aggregateNominalRate > 0 {
      return aggregateNominalRate
    }
    return tapRate
  }

  /// Hardware IO quantum target on tap-only aggregates: 256 frames (5.33 ms) for low latency, 512 frames (10.67 ms)
  /// native quantum for quality-priority stability.
  public static func targetBufferFrames(for deliveryMode: AudioDeliveryMode) -> UInt32 {
    switch deliveryMode {
    case .lowLatency: 256
    case .qualityPriority: 512
    }
  }

  public static func capturePathLabel(
    isTapOnly: Bool,
    sourceSampleRate: Int,
    deliveryMode: AudioDeliveryMode
  ) -> String {
    let rateTag: String = switch sourceSampleRate {
    case 48_000: "48k"
    case 44_100: "44.1k"
    case 96_000: "96k"
    default: "\(sourceSampleRate)Hz"
    }
    let prefix = isTapOnly ? "tap-only-\(rateTag)" : "aggregate-\(rateTag)-src"
    if !isTapOnly && sourceSampleRate == 48_000 {
      return deliveryMode == .qualityPriority ? "aggregate-48k-reliable" : "aggregate-48k"
    }
    return deliveryMode == .qualityPriority ? "\(prefix)-reliable" : prefix
  }
}

/// Abstract audio-tap handle allowing `ScreenStreamer` startup/stop races to be unit-tested deterministically
/// without opening a real Core Audio process tap.
public protocol SystemAudioTapping: AnyObject, Sendable {
  func start() throws
  func stop()
  func setMuteHostAudio(_ mute: Bool)
  func setDeliveryMode(_ mode: AudioDeliveryMode)
  func currentDiagnostics(deliveryMode overrideMode: AudioDeliveryMode?) -> AudioCaptureDiagnostics
}

public extension SystemAudioTapping {
  func currentDiagnostics() -> AudioCaptureDiagnostics {
    currentDiagnostics(deliveryMode: nil)
  }
}

/// The Mac's sound as it plays, read by a Core Audio process tap inside a tap-only private aggregate device.
///
/// Defaults to muted-on-Mac (`CATapMutedWhenTapped`: local speakers are muted while the client receives full audio)
/// and supports live switching to unmuted loopback (`CATapUnmuted`, Mac speakers and client play simultaneously) via
/// `kAudioTapPropertyDescription` without dropping audio.
public final class SystemAudioTap: SystemAudioTapping, @unchecked Sendable {
  private let queue: DispatchQueue
  private let queueKey = DispatchSpecificKey<UInt8>()
  private let onBuffer: @Sendable (AVAudioPCMBuffer, UInt64) -> Void
  private let diagnosticsBox: Mutex<AudioCaptureDiagnostics>

  private var tap = AudioObjectID(kAudioObjectUnknown)
  private var aggregate = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  private var tapDescription: CATapDescription?
  private var isTapOnly = true
  private var muteHostAudio: Bool
  private var deliveryMode: AudioDeliveryMode
  private var activeSourceSampleRate: Int = 48_000
  private var activeBufferFrames: Int = 512

  /// Follows the default output when running on a fallback sub-device aggregate; nil once stopped.
  private var listener: AudioObjectPropertyListenerBlock?
  private static let defaultOutput = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
  )

  public init(
    queue: DispatchQueue,
    muteHostAudio: Bool = SystemAudioTapTopology.defaultMuteHostAudio,
    deliveryMode: AudioDeliveryMode = .lowLatency,
    onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void
  ) {
    self.queue = queue
    self.muteHostAudio = muteHostAudio
    self.deliveryMode = deliveryMode
    self.onBuffer = onBuffer
    self.diagnosticsBox = Mutex(AudioCaptureDiagnostics(
      sourceSampleRate: 48_000,
      capturePath: SystemAudioTapTopology.capturePathLabel(
        isTapOnly: true,
        sourceSampleRate: 48_000,
        deliveryMode: deliveryMode
      ),
      bufferFrames: Int(SystemAudioTapTopology.targetBufferFrames(for: deliveryMode)),
      muteHostAudio: muteHostAudio
    ))
    queue.setSpecific(key: queueKey, value: 1)
  }

  /// Also covers a `start` that failed part way, which would otherwise leave the Mac muted.
  deinit { stop() }

  public func currentDiagnostics(deliveryMode overrideMode: AudioDeliveryMode? = nil) -> AudioCaptureDiagnostics {
    diagnosticsBox.withLock { diag in
      var copy = diag
      if let overrideMode {
        copy.capturePath = SystemAudioTapTopology.capturePathLabel(
          isTapOnly: !diag.capturePath.hasPrefix("aggregate-"),
          sourceSampleRate: diag.sourceSampleRate,
          deliveryMode: overrideMode
        )
      }
      return copy
    }
  }

  /// Creates the tap and starts reading the sound. Throws when the Mac refuses the tap.
  public func start() throws {
    try executeOnQueue {
      try openOnQueue()
      if !isTapOnly && listener == nil {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
          guard let self, self.listener != nil else { return }
          log.notice("The Mac's output changed; tapping its sound there")
          closeOnQueue()
          if (try? openOnQueue()) == nil {
            log.error("The Mac refused the tap on its new output; its sound isn't streamed")
          }
        }
        var address = Self.defaultOutput
        if AudioObjectAddPropertyListenerBlock(
          AudioObjectID(kAudioObjectSystemObject), &address, queue, listener
        ) == noErr {
          self.listener = listener
        } else {
          log.error("Can't follow the Mac's output; its sound stops should it change")
        }
      }
    }
  }

  public func stop() {
    executeOnQueue {
      if let listener {
        var address = Self.defaultOutput
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        self.listener = nil
      }
      closeOnQueue()
    }
  }

  /// Updates Mac speaker mute behavior live via `kAudioTapPropertyDescription` (falling back to reopen if needed).
  public func setMuteHostAudio(_ mute: Bool) {
    executeOnQueue {
      guard mute != muteHostAudio else { return }
      muteHostAudio = mute
      if tap != AudioObjectID(kAudioObjectUnknown), let tapDescription {
        tapDescription.muteBehavior = mute ? .mutedWhenTapped : .unmuted
        var address = AudioObjectPropertyAddress(
          mSelector: kAudioTapPropertyDescription,
          mScope: kAudioObjectPropertyScopeGlobal,
          mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged = Unmanaged.passUnretained(tapDescription)
        let status = AudioObjectSetPropertyData(
          tap,
          &address,
          0,
          nil,
          UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size),
          &unmanaged
        )
        if status == noErr {
          log.notice("Updated Mac speaker mute behavior live (muteHostAudio=\(mute))")
        } else {
          log.warning("Live kAudioTapPropertyDescription update failed (\(status)); reopening tap")
          closeOnQueue()
          if (try? openOnQueue()) == nil {
            log.error("Failed to reopen audio tap after mute change")
          }
        }
      }
      publishDiagnosticsLocked()
    }
  }

  /// Updates the hardware buffer quantum target on tap-only aggregates when switching delivery modes.
  public func setDeliveryMode(_ mode: AudioDeliveryMode) {
    executeOnQueue {
      deliveryMode = mode
      if isTapOnly, aggregate != AudioObjectID(kAudioObjectUnknown) {
        let configured = Self.configureBufferFrameSize(
          aggregate,
          targetFrames: SystemAudioTapTopology.targetBufferFrames(for: mode)
        )
        if configured > 0 {
          activeBufferFrames = Int(configured)
        }
      }
      publishDiagnosticsLocked()
    }
  }

  /// Reads the active Core Audio process tap's live `CATapDescription.muteBehavior` directly from the HAL, or `nil`
  /// when the tap is not running.
  public func liveMuteBehavior() -> CATapMuteBehavior? {
    executeOnQueue {
      guard tap != AudioObjectID(kAudioObjectUnknown) else { return nil }
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyDescription,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
      )
      var copied: Unmanaged<CATapDescription>?
      var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
      guard AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &copied) == noErr,
            let description = copied?.takeRetainedValue()
      else {
        return nil
      }
      return description.muteBehavior
    }
  }

  private func openOnQueue() throws {
    let excluded = Self.ownProcess().map { [$0] } ?? []
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
    description.muteBehavior = muteHostAudio ? .mutedWhenTapped : .unmuted
    description.isPrivate = true
    guard AudioHardwareCreateProcessTap(description, &tap) == noErr else {
      closeOnQueue()
      throw StreamerError.audioTapUnavailable
    }
    self.tapDescription = description

    guard var streamDescription = Self.get(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()) else {
      closeOnQueue()
      throw StreamerError.audioTapUnavailable
    }

    let tapOnlyDesc = SystemAudioTapTopology.makeTapOnlyAggregateDescription(tapUUID: description.uuid.uuidString)
    var createdTapOnly = AudioHardwareCreateAggregateDevice(tapOnlyDesc as CFDictionary, &aggregate) == noErr
    if !createdTapOnly {
      guard let output = Self.get(
        AudioObjectID(kAudioObjectSystemObject),
        kAudioHardwarePropertyDefaultOutputDevice,
        AudioObjectID(kAudioObjectUnknown)
      ),
            let outputUID = Self.uid(of: output)
      else {
        closeOnQueue()
        throw StreamerError.audioTapUnavailable
      }
      let fallbackDesc = SystemAudioTapTopology.makeFallbackAggregateDescription(
        tapUUID: description.uuid.uuidString,
        outputUID: outputUID
      )
      guard AudioHardwareCreateAggregateDevice(fallbackDesc as CFDictionary, &aggregate) == noErr else {
        closeOnQueue()
        throw StreamerError.audioTapUnavailable
      }
      createdTapOnly = false
    }
    self.isTapOnly = createdTapOnly

    let aggNominalRate = Self.get(aggregate, kAudioDevicePropertyNominalSampleRate, Float64(0))
    let trueSampleRate = SystemAudioTapTopology.effectiveSampleRate(
      tapRate: streamDescription.mSampleRate,
      aggregateNominalRate: aggNominalRate
    )
    streamDescription.mSampleRate = trueSampleRate
    guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
      closeOnQueue()
      throw StreamerError.audioTapUnavailable
    }

    let bufferFrames: UInt32
    if createdTapOnly {
      bufferFrames = Self.configureBufferFrameSize(
        aggregate,
        targetFrames: SystemAudioTapTopology.targetBufferFrames(for: deliveryMode)
      )
    } else {
      bufferFrames = Self.get(aggregate, kAudioDevicePropertyBufferFrameSize, UInt32(0)) ?? 0
    }

    let queue = self.queue
    let onBuffer = self.onBuffer
    let sampleRate = max(format.sampleRate, 1.0)
    let created = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil) { _, input, _, _, _ in
      guard let copy = Self.copy(input, format) else { return }
      let nowUs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000
      let chunkUs = UInt64((Double(copy.frameLength) / sampleRate) * 1_000_000.0)
      let capturedAtUs = nowUs >= chunkUs ? (nowUs - chunkUs) : 0
      queue.async { onBuffer(copy, capturedAtUs) }
    }
    guard created == noErr, AudioDeviceStart(aggregate, procID) == noErr else {
      closeOnQueue()
      throw StreamerError.audioTapUnavailable
    }

    activeSourceSampleRate = Int(trueSampleRate.rounded())
    activeBufferFrames = Int(bufferFrames)
    publishDiagnosticsLocked()

    log.notice(
      "Tapping the Mac's sound (tapOnly=\(createdTapOnly), \(Int(format.sampleRate)) Hz, \(format.channelCount) ch, interleaved=\(format.isInterleaved), bufferFrames=\(bufferFrames), muteHostAudio=\(self.muteHostAudio))"
    )
  }

  private func closeOnQueue() {
    let wasMuted = muteHostAudio && tap != AudioObjectID(kAudioObjectUnknown)
    if let procID {
      AudioDeviceStop(aggregate, procID)
      AudioDeviceDestroyIOProcID(aggregate, procID)
      self.procID = nil
    }
    if aggregate != AudioObjectID(kAudioObjectUnknown) {
      AudioHardwareDestroyAggregateDevice(aggregate)
      aggregate = AudioObjectID(kAudioObjectUnknown)
    }
    if tap != AudioObjectID(kAudioObjectUnknown) {
      AudioHardwareDestroyProcessTap(tap)
      tap = AudioObjectID(kAudioObjectUnknown)
      tapDescription = nil
      if wasMuted {
        log.notice("Released the Mac's sound; its output is back")
      } else {
        log.notice("Released the Mac's audio tap")
      }
    }
  }

  private func publishDiagnosticsLocked() {
    let label = SystemAudioTapTopology.capturePathLabel(
      isTapOnly: isTapOnly,
      sourceSampleRate: activeSourceSampleRate,
      deliveryMode: deliveryMode
    )
    let updated = AudioCaptureDiagnostics(
      sourceSampleRate: activeSourceSampleRate,
      capturePath: label,
      bufferFrames: activeBufferFrames,
      muteHostAudio: muteHostAudio
    )
    diagnosticsBox.withLock { $0 = updated }
  }

  private func executeOnQueue<T>(_ body: () throws -> T) rethrows -> T {
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      return try body()
    }
    return try queue.sync(execute: body)
  }

  /// The Host's own process, which the tap leaves out so a sound the Host makes itself is not streamed.
  private static func ownProcess() -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )
    var pid = getpid()
    var process = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process
    )
    return status == noErr ? process : nil
  }

  private static func get<Value: BitwiseCopyable>(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: Value
  ) -> Value? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )
    var value = initial
    var size = UInt32(MemoryLayout<Value>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
    return value
  }

  private static func uid(of device: AudioObjectID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var copied: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &copied) == noErr, let uid = copied else {
      return nil
    }
    return uid.takeRetainedValue() as String
  }

  /// Requests a hardware quantum on the tap-only private aggregate device (never called on shared hardware devices).
  private static func configureBufferFrameSize(_ device: AudioObjectID, targetFrames: UInt32) -> UInt32 {
    if let range = get(device, kAudioDevicePropertyBufferFrameSizeRange, AudioValueRange()) {
      let clamped = min(max(Double(targetFrames), range.mMinimum), range.mMaximum)
      var desired = UInt32(clamped.rounded())
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
      )
      _ = AudioObjectSetPropertyData(
        device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &desired
      )
    }
    return get(device, kAudioDevicePropertyBufferFrameSize, UInt32(0)) ?? 0
  }

  /// A copy of what Core Audio read, which it reuses once the read returns. Works for interleaved and planar alike.
  private static func copy(_ input: UnsafePointer<AudioBufferList>, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
    let frames = Int(input.pointee.mBuffers.mDataByteSize) / Int(format.streamDescription.pointee.mBytesPerFrame)
    guard frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
    else { return nil }
    copy.frameLength = AVAudioFrameCount(frames)
    let sources = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    let targets = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    zip(sources, targets).forEach { source, target in
      guard let from = source.mData, let to = target.mData else { return }
      memcpy(to, from, Int(source.mDataByteSize))
    }
    return copy
  }
}
