import CoreAudio
@preconcurrency import AVFoundation
import Darwin
import Foundation
import os

private let log = Logger.host("SystemAudioTap")

/// The Mac's sound as it plays, read by a Core Audio process tap. While the tap is up the Mac's own output is muted, so
/// the sound reaches the phone and not the speakers. Stopping the tap, or freeing it, sets the output back.
///
/// `onBuffer` gets each buffer on `queue`, in the order the Mac played it. The tap is read through the Mac's output, so
/// when another becomes the default, as when AirPods go, it starts again on that one.
final class SystemAudioTap: @unchecked Sendable {
  private let queue: DispatchQueue
  private let onBuffer: @Sendable (AVAudioPCMBuffer, UInt64) -> Void
  private var tap = AudioObjectID(kAudioObjectUnknown)
  private var aggregate = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  /// Follows the default output; nil once stopped, which a change already on `queue` then finds.
  private var listener: AudioObjectPropertyListenerBlock?
  private static let defaultOutput = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
  )

  init(queue: DispatchQueue, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void) {
    self.queue = queue
    self.onBuffer = onBuffer
  }

  /// Also covers a `start` that failed part way, which would otherwise leave the Mac muted.
  deinit { stop() }

  /// Creates the tap and starts reading the sound. Throws when the Mac refuses the tap.
  func start() throws {
    try open()
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      guard let self, self.listener != nil else { return }
      log.notice("The Mac's output changed; tapping its sound there")
      close()
      if (try? open()) == nil { log.error("The Mac refused the tap on its new output; its sound isn't streamed") }
    }
    var address = Self.defaultOutput
    guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr
    else { return log.error("Can't follow the Mac's output; its sound stops should it change") }
    self.listener = listener
  }

  func stop() {
    if let listener {
      var address = Self.defaultOutput
      AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
      self.listener = nil
    }
    close()
  }

  private func open() throws {
    let excluded = Self.ownProcess().map { [$0] } ?? []
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
    description.muteBehavior = .mutedWhenTapped
    description.isPrivate = true
    guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { throw StreamerError.audioTapUnavailable }
    guard var streamDescription = Self.get(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
          let format = AVAudioFormat(streamDescription: &streamDescription)
    else { throw StreamerError.audioTapUnavailable }
    guard let output = Self.get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown)),
          let outputUID = Self.uid(of: output)
    else { throw StreamerError.audioTapUnavailable }
    // The tap sits in a private aggregate device on the output, the only way to read a tap.
    let aggregateDescription: [String: Any] = [
      kAudioAggregateDeviceNameKey: "Pinnace System Audio",
      kAudioAggregateDeviceUIDKey: UUID().uuidString,
      kAudioAggregateDeviceMainSubDeviceKey: outputUID,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
      kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString],
      ],
    ]
    guard AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate) == noErr
    else { throw StreamerError.audioTapUnavailable }
    let bufferFrames = Self.configureBufferFrameSize(aggregate, targetFrames: 256)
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
    guard created == noErr, AudioDeviceStart(aggregate, procID) == noErr else { throw StreamerError.audioTapUnavailable }
    log.notice(
      "Tapping the Mac's sound (\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, interleaved=\(format.isInterleaved), bufferFrames=\(bufferFrames)); its output is muted while the tap is up"
    )
  }

  private func close() {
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
      log.notice("Released the Mac's sound; its output is back")
    }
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

  /// Requests a compact 256-frame hardware quantum on the private aggregate device (~5.3 ms at 48 kHz) so Core Audio
  /// delivers audio smoothly instead of large 512–2048 frame bursts. Returns the actual frame size after negotiation.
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
