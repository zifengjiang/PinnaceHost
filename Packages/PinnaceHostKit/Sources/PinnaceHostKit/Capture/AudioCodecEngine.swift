import AudioToolbox
import AVFoundation
import Foundation
import PinnaceProtocol

/// Encodes fixed-duration frames of canonical 48 kHz stereo interleaved Float32 audio into the configured wire format
/// (`pcmInt16LE`, `opus`, or legacy `aacELD`).
public final class AudioCodecEngine {
  public static let sampleRate: Int = 48_000
  public static let channels: Int = 2
  public static let defaultOpusHighBitrate: Int = 192_000
  public static let defaultOpusStandardBitrate: Int = 128_000
  public static let minOpusBitrate: Int = 64_000
  public static let maxOpusBitrate: Int = 256_000
  public static let legacyAACELDBitrate: Int = 128_000

  private static let noMoreDataStatus: OSStatus = 1

  private struct EncodeInputContext {
    let baseAddress: UnsafeRawPointer
    let totalFrames: Int
    var offsetFrames: Int
  }

  public let config: AudioStreamConfig
  public let frameSamples: Int
  public let isFramed: Bool
  public let deliveryMode: AudioDeliveryMode

  private var converter: AudioConverterRef?
  private var outputScratch: [UInt8] = []
  private var pcm16Scratch: [UInt8] = []

  public init?(
    profile: AudioProfile,
    requestedBitrate: Int?,
    generation: UInt8,
    deliveryMode: AudioDeliveryMode = .lowLatency
  ) {
    let resolvedProfile: AudioProfile = profile == .auto ? .pcmLossless : profile
    let effectiveDeliveryMode: AudioDeliveryMode = resolvedProfile == .legacyAACELD ? .lowLatency : deliveryMode
    let wireCodec: AudioWireCodec
    let frameSamples: Int
    let frameDurationMs: Int
    let targetBitrate: Int
    let isFramed: Bool

    switch resolvedProfile {
    case .legacyAACELD:
      wireCodec = .aacELD
      frameSamples = 480
      frameDurationMs = 10
      targetBitrate = Self.legacyAACELDBitrate
      isFramed = false
    case .pcmLossless, .auto:
      wireCodec = .pcmInt16LE
      if effectiveDeliveryMode == .qualityPriority {
        frameSamples = 960
        frameDurationMs = 20
      } else {
        frameSamples = 240
        frameDurationMs = 5
      }
      targetBitrate = Self.sampleRate * Self.channels * 16
      isFramed = true
    case .opusHigh:
      wireCodec = .opus
      frameSamples = 480
      frameDurationMs = 10
      targetBitrate = Self.clampedOpusBitrate(requestedBitrate ?? Self.defaultOpusHighBitrate)
      isFramed = true
    case .opusStandard:
      wireCodec = .opus
      frameSamples = 480
      frameDurationMs = 10
      targetBitrate = Self.clampedOpusBitrate(requestedBitrate ?? Self.defaultOpusStandardBitrate)
      isFramed = true
    }

    self.frameSamples = frameSamples
    self.isFramed = isFramed
    self.deliveryMode = effectiveDeliveryMode

    var primingFrames = 0
    var effectiveBitrate = targetBitrate

    if wireCodec != .pcmInt16LE {
      var inDesc = AudioStreamBasicDescription(
        mSampleRate: Float64(Self.sampleRate),
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: UInt32(Self.channels * MemoryLayout<Float>.size),
        mFramesPerPacket: 1,
        mBytesPerFrame: UInt32(Self.channels * MemoryLayout<Float>.size),
        mChannelsPerFrame: UInt32(Self.channels),
        mBitsPerChannel: 32,
        mReserved: 0
      )
      var outDesc = AudioStreamBasicDescription(
        mSampleRate: Float64(Self.sampleRate),
        mFormatID: wireCodec == .opus ? kAudioFormatOpus : kAudioFormatMPEG4AAC_ELD,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: UInt32(frameSamples),
        mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(Self.channels),
        mBitsPerChannel: 0,
        mReserved: 0
      )
      var created: AudioConverterRef?
      guard AudioConverterNew(&inDesc, &outDesc, &created) == noErr, let created else {
        return nil
      }

      if wireCodec == .opus {
        var mode = kAudioCodecBitRateControlMode_VariableConstrained
        AudioConverterSetProperty(
          created,
          kAudioCodecPropertyBitRateControlMode,
          UInt32(MemoryLayout<UInt32>.size),
          &mode
        )
      } else {
        var mode = kAudioCodecBitRateControlMode_LongTermAverage
        AudioConverterSetProperty(
          created,
          kAudioCodecPropertyBitRateControlMode,
          UInt32(MemoryLayout<UInt32>.size),
          &mode
        )
      }

      var br = UInt32(targetBitrate)
      AudioConverterSetProperty(created, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &br)

      var quality = kAudioConverterQuality_Max
      AudioConverterSetProperty(created, kAudioConverterCodecQuality, UInt32(MemoryLayout<UInt32>.size), &quality)

      var actualBr: UInt32 = 0
      var brSize = UInt32(MemoryLayout<UInt32>.size)
      if AudioConverterGetProperty(created, kAudioConverterEncodeBitRate, &brSize, &actualBr) == noErr, actualBr > 0 {
        effectiveBitrate = Int(actualBr)
      }

      var primeInfo = AudioConverterPrimeInfo(leadingFrames: 0, trailingFrames: 0)
      var primeSize = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
      if AudioConverterGetProperty(created, kAudioConverterPrimeInfo, &primeSize, &primeInfo) == noErr {
        primingFrames = Int(primeInfo.leadingFrames)
      } else if wireCodec == .opus {
        primingFrames = 312
      } else {
        primingFrames = 240
      }

      var maxPktSize: UInt32 = 0
      var maxPktSizeLen = UInt32(MemoryLayout<UInt32>.size)
      AudioConverterGetProperty(
        created,
        kAudioConverterPropertyMaximumOutputPacketSize,
        &maxPktSizeLen,
        &maxPktSize
      )

      self.converter = created
      self.outputScratch = [UInt8](repeating: 0, count: max(Int(maxPktSize), 2048))
    } else {
      self.pcm16Scratch = [UInt8](repeating: 0, count: frameSamples * Self.channels * MemoryLayout<Int16>.size)
    }

    self.config = AudioStreamConfig(
      profile: resolvedProfile,
      codec: wireCodec,
      sampleRate: Self.sampleRate,
      channels: Self.channels,
      frameDurationMs: frameDurationMs,
      bitrate: effectiveBitrate,
      primingFrames: primingFrames,
      generation: generation
    )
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

  /// Encodes `frameSamples` interleaved 48 kHz stereo Float32 frames into wire payload bytes.
  /// Returns `nil` while an encoded codec is still filling its initial priming window or on encode error.
  public func encode(interleavedStereo48k samples: UnsafeBufferPointer<Float>) -> Data? {
    guard samples.count == frameSamples * Self.channels, let baseAddress = samples.baseAddress else {
      return nil
    }

    if config.codec == .pcmInt16LE {
      return encodePCMInt16LE(samples)
    }

    guard let converter else { return nil }
    var context = EncodeInputContext(
      baseAddress: UnsafeRawPointer(baseAddress),
      totalFrames: frameSamples,
      offsetFrames: 0
    )

    var ioOutputPackets: UInt32 = 1
    var packetDescription = AudioStreamPacketDescription()
    let scratchCapacity = UInt32(outputScratch.count)

    let status: OSStatus = withUnsafeMutablePointer(to: &context) { contextPtr in
      outputScratch.withUnsafeMutableBytes { rawOut in
        var outABL = AudioBufferList(
          mNumberBuffers: 1,
          mBuffers: AudioBuffer(
            mNumberChannels: UInt32(Self.channels),
            mDataByteSize: scratchCapacity,
            mData: rawOut.baseAddress
          )
        )
        return AudioConverterFillComplexBuffer(
          converter,
          Self.inputCallback,
          UnsafeMutableRawPointer(contextPtr),
          &ioOutputPackets,
          &outABL,
          &packetDescription
        )
      }
    }

    guard status == noErr || status == Self.noMoreDataStatus,
          ioOutputPackets > 0,
          packetDescription.mDataByteSize > 0
    else {
      return nil
    }

    let encodedSize = Int(packetDescription.mDataByteSize)
    let packetCap = deliveryMode == .qualityPriority ? AudioPacket.maxReliablePayloadBytes : AudioPacket.maxDatagramPayloadBytes
    let maxPayload = packetCap - AudioPacket.headerSize
    guard !isFramed || encodedSize <= maxPayload else {
      return nil
    }
    return Data(outputScratch[0..<encodedSize])
  }

  private func encodePCMInt16LE(_ samples: UnsafeBufferPointer<Float>) -> Data {
    let totalSamples = frameSamples * Self.channels
    for i in 0..<totalSamples {
      let raw = samples[i]
      let clamped: Float = raw.isFinite ? min(1.0, max(-1.0, raw)) : 0.0
      let scaled = (clamped * 32_767.0).rounded()
      let quantized = Int16(max(Int(Int16.min), min(Int(Int16.max), Int(scaled))))
      let little = UInt16(bitPattern: quantized).littleEndian
      pcm16Scratch[i * 2] = UInt8(little & 0xFF)
      pcm16Scratch[i * 2 + 1] = UInt8((little >> 8) & 0xFF)
    }
    return Data(pcm16Scratch)
  }

  private static func clampedOpusBitrate(_ bitrate: Int) -> Int {
    min(maxOpusBitrate, max(minOpusBitrate, bitrate))
  }

  private static let inputCallback: AudioConverterComplexInputDataProc = {
    _, ioNumberDataPackets, ioData, _, userData in
    guard let userData else {
      ioNumberDataPackets.pointee = 0
      return noMoreDataStatus
    }
    let context = userData.assumingMemoryBound(to: EncodeInputContext.self)
    let remaining = context.pointee.totalFrames - context.pointee.offsetFrames
    guard remaining > 0 else {
      ioNumberDataPackets.pointee = 0
      return noMoreDataStatus
    }
    let framesToProvide = min(remaining, Int(ioNumberDataPackets.pointee))
    let bytesPerFrame = channels * MemoryLayout<Float>.size
    ioNumberDataPackets.pointee = UInt32(framesToProvide)
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = UInt32(channels)
    ioData.pointee.mBuffers.mDataByteSize = UInt32(framesToProvide * bytesPerFrame)
    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(
      mutating: context.pointee.baseAddress.advanced(by: context.pointee.offsetFrames * bytesPerFrame)
    )
    context.pointee.offsetFrames += framesToProvide
    return noErr
  }
}
