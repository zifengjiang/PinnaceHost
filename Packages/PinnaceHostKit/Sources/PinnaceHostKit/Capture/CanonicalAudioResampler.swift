import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Foundation

/// Converts any incoming Core Audio `AVAudioPCMBuffer` into canonical 48 kHz, 2-channel stereo, interleaved Float32
/// PCM at 0 dB unity gain.
///
/// When the source buffer already matches 48 kHz stereo Float32 (interleaved or planar), samples pass through without
/// resampling. Any other rate or layout (such as a 44.1 kHz Mac output device) uses Core Audio's Mastering-complexity
/// polyphase resampler with `kAudioConverterQuality_Max`.
public final class CanonicalAudioResampler {
  public static let canonicalSampleRate: Double = 48_000
  public static let canonicalChannels: Int = 2

  private static let noMoreDataStatus: OSStatus = 1

  private struct InputContext {
    let sourceABL: UnsafeMutablePointer<AudioBufferList>
    let sourceBufferCount: Int
    let totalFrames: Int
    let bytesPerFramePerBuffer: Int
    var offsetFrames: Int
  }

  private var converter: AudioConverterRef?
  private var inputASBD: AudioStreamBasicDescription?
  private var outputASBD: AudioStreamBasicDescription
  private var scratch: [Float] = []

  public init() {
    let canonical = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: Self.canonicalSampleRate,
      channels: AVAudioChannelCount(Self.canonicalChannels),
      interleaved: true
    )!
    self.outputASBD = canonical.streamDescription.pointee
  }

  deinit {
    if let converter {
      AudioConverterDispose(converter)
    }
  }

  public func reset() {
    if let converter {
      AudioConverterReset(converter)
    }
  }

  /// Appends canonical 48 kHz stereo interleaved Float32 samples converted from `pcm` onto `destination`.
  /// Returns the number of stereo sample frames appended.
  @discardableResult
  public func convert(_ pcm: AVAudioPCMBuffer, appendingTo destination: inout [Float]) -> Int {
    let frameCount = Int(pcm.frameLength)
    guard frameCount > 0 else { return 0 }

    let format = pcm.format
    if format.sampleRate == Self.canonicalSampleRate,
       Int(format.channelCount) == Self.canonicalChannels,
       format.commonFormat == .pcmFormatFloat32
    {
      return appendUnityPassthrough(pcm, frameCount: frameCount, to: &destination)
    }

    let incomingASBD = format.streamDescription.pointee
    guard ensureConverter(for: incomingASBD), let converter else { return 0 }

    let sourceABL = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
    let sourceBufferCount = sourceABL.count
    guard sourceBufferCount > 0, let firstDataSize = sourceABL.first?.mDataByteSize else { return 0 }
    let bytesPerFramePerBuffer = Int(firstDataSize) / frameCount
    guard bytesPerFramePerBuffer > 0 else { return 0 }

    let ratio = Self.canonicalSampleRate / max(format.sampleRate, 1.0)
    let chunkCapacityFrames = max(512, Int(ceil(Double(frameCount) * ratio)) + 256)
    if scratch.count < chunkCapacityFrames * Self.canonicalChannels {
      scratch = [Float](repeating: 0, count: chunkCapacityFrames * Self.canonicalChannels)
    }

    var context = InputContext(
      sourceABL: pcm.mutableAudioBufferList,
      sourceBufferCount: sourceBufferCount,
      totalFrames: frameCount,
      bytesPerFramePerBuffer: bytesPerFramePerBuffer,
      offsetFrames: 0
    )

    let scratchByteCapacity = UInt32(chunkCapacityFrames * Self.canonicalChannels * MemoryLayout<Float>.size)
    var totalProducedFrames = 0

    while true {
      var ioOutputFrames = UInt32(chunkCapacityFrames)
      let status: OSStatus = withUnsafeMutablePointer(to: &context) { contextPtr in
        scratch.withUnsafeMutableBytes { rawOut in
          var outABL = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
              mNumberChannels: UInt32(Self.canonicalChannels),
              mDataByteSize: scratchByteCapacity,
              mData: rawOut.baseAddress
            )
          )
          return AudioConverterFillComplexBuffer(
            converter,
            Self.inputCallback,
            UnsafeMutableRawPointer(contextPtr),
            &ioOutputFrames,
            &outABL,
            nil
          )
        }
      }

      let produced = Int(ioOutputFrames)
      if produced > 0 {
        destination.append(contentsOf: scratch[0..<(produced * Self.canonicalChannels)])
        totalProducedFrames += produced
      }

      if status == Self.noMoreDataStatus || status != noErr || produced == 0 {
        break
      }
    }

    return totalProducedFrames
  }

  private func appendUnityPassthrough(
    _ pcm: AVAudioPCMBuffer,
    frameCount: Int,
    to destination: inout [Float]
  ) -> Int {
    let abl = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
    if pcm.format.isInterleaved {
      guard let raw = abl.first?.mData else { return 0 }
      let samples = UnsafeBufferPointer(
        start: raw.assumingMemoryBound(to: Float.self),
        count: frameCount * Self.canonicalChannels
      )
      destination.append(contentsOf: samples)
      return frameCount
    }

    guard abl.count >= 2,
          let rawL = abl[0].mData,
          let rawR = abl[1].mData
    else { return 0 }
    let left = rawL.assumingMemoryBound(to: Float.self)
    let right = rawR.assumingMemoryBound(to: Float.self)
    let startIndex = destination.count
    destination.reserveCapacity(startIndex + frameCount * Self.canonicalChannels)
    for i in 0..<frameCount {
      destination.append(left[i])
      destination.append(right[i])
    }
    return frameCount
  }

  private func ensureConverter(for incoming: AudioStreamBasicDescription) -> Bool {
    if converter != nil, let existing = inputASBD, Self.asbdMatches(existing, incoming) {
      return true
    }
    if let converter {
      AudioConverterDispose(converter)
      self.converter = nil
      self.inputASBD = nil
    }

    var inDesc = incoming
    var outDesc = outputASBD
    var created: AudioConverterRef?
    let status = AudioConverterNew(&inDesc, &outDesc, &created)
    guard status == noErr, let created else { return false }

    var quality = kAudioConverterQuality_Max
    AudioConverterSetProperty(
      created,
      kAudioConverterSampleRateConverterQuality,
      UInt32(MemoryLayout<UInt32>.size),
      &quality
    )
    var complexity = kAudioConverterSampleRateConverterComplexity_Mastering
    AudioConverterSetProperty(
      created,
      kAudioConverterSampleRateConverterComplexity,
      UInt32(MemoryLayout<UInt32>.size),
      &complexity
    )
    if inDesc.mChannelsPerFrame == 1 {
      var channelMap: [Int32] = [0, 0]
      AudioConverterSetProperty(
        created,
        kAudioConverterChannelMap,
        UInt32(channelMap.count * MemoryLayout<Int32>.size),
        &channelMap
      )
    }

    self.converter = created
    self.inputASBD = incoming
    return true
  }

  private static func asbdMatches(_ lhs: AudioStreamBasicDescription, _ rhs: AudioStreamBasicDescription) -> Bool {
    lhs.mSampleRate == rhs.mSampleRate
      && lhs.mFormatID == rhs.mFormatID
      && lhs.mFormatFlags == rhs.mFormatFlags
      && lhs.mBytesPerPacket == rhs.mBytesPerPacket
      && lhs.mFramesPerPacket == rhs.mFramesPerPacket
      && lhs.mBytesPerFrame == rhs.mBytesPerFrame
      && lhs.mChannelsPerFrame == rhs.mChannelsPerFrame
      && lhs.mBitsPerChannel == rhs.mBitsPerChannel
  }

  private static let inputCallback: AudioConverterComplexInputDataProc = {
    _, ioNumberDataPackets, ioData, _, userData in
    guard let userData else {
      ioNumberDataPackets.pointee = 0
      return noMoreDataStatus
    }
    let context = userData.assumingMemoryBound(to: InputContext.self)
    let remaining = context.pointee.totalFrames - context.pointee.offsetFrames
    guard remaining > 0 else {
      ioNumberDataPackets.pointee = 0
      return noMoreDataStatus
    }

    let requested = max(1, Int(ioNumberDataPackets.pointee))
    let framesToProvide = min(remaining, requested)
    let byteOffset = context.pointee.offsetFrames * context.pointee.bytesPerFramePerBuffer
    let byteCount = UInt32(framesToProvide * context.pointee.bytesPerFramePerBuffer)

    let sourceBuffers = UnsafeMutableAudioBufferListPointer(context.pointee.sourceABL)
    let destBuffers = UnsafeMutableAudioBufferListPointer(ioData)
    let copyCount = min(destBuffers.count, context.pointee.sourceBufferCount)

    for idx in 0..<copyCount {
      destBuffers[idx].mNumberChannels = sourceBuffers[idx].mNumberChannels
      destBuffers[idx].mDataByteSize = byteCount
      destBuffers[idx].mData = sourceBuffers[idx].mData?.advanced(by: byteOffset)
    }

    context.pointee.offsetFrames += framesToProvide
    ioNumberDataPackets.pointee = UInt32(framesToProvide)
    return noErr
  }
}
