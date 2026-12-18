import AudioToolbox
import AVFoundation
import Darwin
import Dispatch
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import Synchronization
import Testing

@Suite("AudioPipeline")
nonisolated struct AudioPipelineTests {
  private static func makePCMBuffer(
    sampleRate: Double,
    channels: Int,
    interleaved: Bool,
    frames: Int,
    sample: (Int, Int) -> Float
  ) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: sampleRate,
      channels: AVAudioChannelCount(channels),
      interleaved: interleaved
    )!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    if interleaved {
      let ptr = buffer.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
      for frame in 0..<frames {
        for ch in 0..<channels {
          ptr[frame * channels + ch] = sample(frame, ch)
        }
      }
    } else {
      let planes = buffer.floatChannelData!
      for ch in 0..<channels {
        for frame in 0..<frames {
          planes[ch][frame] = sample(frame, ch)
        }
      }
    }
    return buffer
  }

  private static func dftMagnitude(
    _ interleavedStereo: [Float],
    sampleRate: Double,
    channel: Int,
    frequency: Double,
    startFrame: Int,
    frameCount: Int
  ) -> Double {
    var real = 0.0
    var imag = 0.0
    let w = 2.0 * .pi * frequency / sampleRate
    for k in 0..<frameCount {
      let x = Double(interleavedStereo[(startFrame + k) * 2 + channel])
      let angle = w * Double(k)
      real += x * cos(angle)
      imag -= x * sin(angle)
    }
    return sqrt(real * real + imag * imag) * 2.0 / Double(frameCount)
  }

  private static func rmsLevel(_ interleavedStereo: [Float], startFrame: Int, frameCount: Int) -> Double {
    var sum = 0.0
    for k in startFrame..<(startFrame + frameCount) {
      let l = Double(interleavedStereo[k * 2])
      let r = Double(interleavedStereo[k * 2 + 1])
      sum += 0.5 * (l * l + r * r)
    }
    return sqrt(sum / Double(frameCount))
  }

  private static func decodeAudioToolboxPackets(
    formatID: AudioFormatID,
    framesPerPacket: UInt32,
    packets: [Data]
  ) throws -> [Float] {
    var inDesc = AudioStreamBasicDescription(
      mSampleRate: 48_000,
      mFormatID: formatID,
      mFormatFlags: 0,
      mBytesPerPacket: 0,
      mFramesPerPacket: framesPerPacket,
      mBytesPerFrame: 0,
      mChannelsPerFrame: 2,
      mBitsPerChannel: 0,
      mReserved: 0
    )
    var outDesc = AudioStreamBasicDescription(
      mSampleRate: 48_000,
      mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: 8,
      mFramesPerPacket: 1,
      mBytesPerFrame: 8,
      mChannelsPerFrame: 2,
      mBitsPerChannel: 32,
      mReserved: 0
    )
    var converter: AudioConverterRef?
    let status = AudioConverterNew(&inDesc, &outDesc, &converter)
    #expect(status == noErr)
    guard let converter else { return [] }
    defer { AudioConverterDispose(converter) }

    var decoded: [Float] = []
    var pcmScratch = [Float](repeating: 0, count: Int(framesPerPacket) * 2)
    let packetDesc = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    defer { packetDesc.deallocate() }

    struct DecodeCtx {
      let base: UnsafeRawPointer
      let byteCount: Int
      var consumed: Bool
      let desc: UnsafeMutablePointer<AudioStreamPacketDescription>
    }

    for packet in packets where !packet.isEmpty {
      packetDesc.pointee = AudioStreamPacketDescription(
        mStartOffset: 0,
        mVariableFramesInPacket: framesPerPacket,
        mDataByteSize: UInt32(packet.count)
      )
      var outFrames = framesPerPacket
      let byteCapacity = UInt32(pcmScratch.count * MemoryLayout<Float>.size)
      let decodeStatus: OSStatus = packet.withUnsafeBytes { rawPacket in
        var ctx = DecodeCtx(
          base: rawPacket.baseAddress!,
          byteCount: rawPacket.count,
          consumed: false,
          desc: packetDesc
        )
        return withUnsafeMutablePointer(to: &ctx) { ctxPtr in
          pcmScratch.withUnsafeMutableBytes { rawOut in
            var abl = AudioBufferList(
              mNumberBuffers: 1,
              mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: byteCapacity, mData: rawOut.baseAddress)
            )
            return AudioConverterFillComplexBuffer(
              converter,
              { _, ioPkts, ioData, ioDesc, userData in
                let ptr = userData!.assumingMemoryBound(to: DecodeCtx.self)
                guard !ptr.pointee.consumed else {
                  ioPkts.pointee = 0
                  return 1
                }
                ptr.pointee.consumed = true
                ioPkts.pointee = 1
                ioData.pointee.mNumberBuffers = 1
                ioData.pointee.mBuffers.mNumberChannels = 2
                ioData.pointee.mBuffers.mDataByteSize = UInt32(ptr.pointee.byteCount)
                ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: ptr.pointee.base)
                ioDesc?.pointee = ptr.pointee.desc
                return noErr
              },
              UnsafeMutableRawPointer(ctxPtr),
              &outFrames,
              &abl,
              nil
            )
          }
        }
      }
      #expect(decodeStatus == noErr || decodeStatus == 1)
      decoded.append(contentsOf: pcmScratch.prefix(Int(outFrames) * 2))
    }
    return decoded
  }

  @Test("Mastering resampler preserves unity 0 dB loudness, 15 kHz highs, and >60 dB stereo separation")
  func masteringResamplerPreservesUnityGainAndStereoSeparation() {
    // 1. 48 kHz planar & interleaved fast paths.
    for interleaved in [true, false] {
      let resampler = CanonicalAudioResampler()
      let buffer = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: interleaved, frames: 480) { frame, ch in
        let t = Double(frame) / 48_000.0
        return ch == 0 ? Float(0.5 * sin(2 * .pi * 1000 * t)) : Float(0.25 * sin(2 * .pi * 3000 * t))
      }
      var out: [Float] = []
      let count = resampler.convert(buffer, appendingTo: &out)
      #expect(count == 480)
      #expect(out.count == 960)
      let magL1k = Self.dftMagnitude(out, sampleRate: 48_000, channel: 0, frequency: 1000, startFrame: 0, frameCount: 480)
      let magR1k = Self.dftMagnitude(out, sampleRate: 48_000, channel: 1, frequency: 1000, startFrame: 0, frameCount: 480)
      #expect(abs(20 * log10(magL1k / 0.5)) < 0.05)
      #expect(magR1k < 1e-5)
    }

    // 2. 44.1 kHz planar -> 48 kHz stereo Mastering SRC.
    let resampler = CanonicalAudioResampler()
    var out48k: [Float] = []
    let chunkSize = 512
    var totalIn = 0
    for _ in 0..<100 {
      let base = totalIn
      let buf = Self.makePCMBuffer(sampleRate: 44_100, channels: 2, interleaved: false, frames: chunkSize) { frame, ch in
        let t = Double(base + frame) / 44_100.0
        if ch == 0 {
          return Float(0.35 * sin(2 * .pi * 1000 * t) + 0.35 * sin(2 * .pi * 15_000 * t))
        } else {
          return Float(0.35 * sin(2 * .pi * 3000 * t))
        }
      }
      totalIn += chunkSize
      resampler.convert(buf, appendingTo: &out48k)
    }

    let totalOutFrames = out48k.count / 2
    #expect(totalOutFrames > 40_000)
    let start = 12_000
    let len = 24_000
    let magL1k = Self.dftMagnitude(out48k, sampleRate: 48_000, channel: 0, frequency: 1000, startFrame: start, frameCount: len)
    let magL15k = Self.dftMagnitude(out48k, sampleRate: 48_000, channel: 0, frequency: 15_000, startFrame: start, frameCount: len)
    let magR1k = Self.dftMagnitude(out48k, sampleRate: 48_000, channel: 1, frequency: 1000, startFrame: start, frameCount: len)
    let magR3k = Self.dftMagnitude(out48k, sampleRate: 48_000, channel: 1, frequency: 3000, startFrame: start, frameCount: len)

    #expect(abs(20 * log10(magL1k / 0.35)) <= 0.1)
    #expect(abs(20 * log10(magL15k / 0.35)) <= 0.3)
    #expect(abs(20 * log10(magR3k / 0.35)) <= 0.1)
    let crosstalkDb = 20 * log10(max(magR1k, 1e-9) / max(magL1k, 1e-9))
    #expect(crosstalkDb < -60.0)
  }

  @Test("PCM16 5ms lossless pipeline meets 984B MTU ceiling and >85 dB SNR with 0 dB flat response")
  func pcmLosslessRoundTripAndMtuCeiling() throws {
    let emitted = Mutex<[Data]>([])
    let pipeline = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
      emitted.withLock { $0.append(data) }
    }
    defer { pipeline.stop() }

    let cfg = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg.codec == .pcmInt16LE)
    #expect(cfg.frameDurationMs == 5)
    #expect(cfg.bitrate == 1_536_000)
    #expect(cfg.primingFrames == 0)

    var expected: [Float] = []
    expected.reserveCapacity(48_000 * 2)
    for chunkIdx in 0..<50 {
      let base = chunkIdx * 480
      let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 480) { frame, ch in
        let t = Double(base + frame) / 48_000.0
        let l = Float(0.25 * sin(2 * .pi * 60 * t) + 0.30 * sin(2 * .pi * 1000 * t) + 0.25 * sin(2 * .pi * 18_000 * t))
        let r = Float(0.30 * sin(2 * .pi * 440 * t) + 0.25 * sin(2 * .pi * 16_000 * t))
        return ch == 0 ? l : r
      }
      pipeline.ingest(buf)
      if chunkIdx >= 1 {
        Thread.sleep(forTimeInterval: 0.010)
      }
      for frame in 0..<480 {
        let t = Double(base + frame) / 48_000.0
        expected.append(Float(0.25 * sin(2 * .pi * 60 * t) + 0.30 * sin(2 * .pi * 1000 * t) + 0.25 * sin(2 * .pi * 18_000 * t)))
        expected.append(Float(0.30 * sin(2 * .pi * 440 * t) + 0.25 * sin(2 * .pi * 16_000 * t)))
      }
    }

    // Wait up to 1.5s for strict 5 ms pacer to emit >= 90 packets (450 ms of 500 ms input).
    let deadline = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < deadline {
      if emitted.withLock({ $0.count }) >= 90 { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    pipeline.stop()

    let packets = emitted.withLock { $0 }
    #expect(packets.count >= 90)

    var decoded: [Float] = []
    for (idx, raw) in packets.enumerated() {
      #expect(raw.count == 984)
      #expect(raw.count <= AudioPacket.maxDatagramPayloadBytes)
      let pkt = try AudioPacket(raw)
      #expect(pkt.codec == .pcmInt16LE)
      #expect(pkt.sampleFrames == 240)
      #expect(pkt.channels == 2)
      #expect(pkt.sequence == UInt32(idx))
      #expect(pkt.flags.contains(.discontinuity) == (idx == 0))
      for sIdx in stride(from: 0, to: pkt.payload.count, by: 2) {
        let rawU16 = UInt16(pkt.payload[pkt.payload.startIndex + sIdx])
          | (UInt16(pkt.payload[pkt.payload.startIndex + sIdx + 1]) << 8)
        let sampleI16 = Int16(bitPattern: rawU16)
        decoded.append(Float(sampleI16) / 32_767.0)
      }
    }

    let checkFrames = min(decoded.count, expected.count) / 2
    #expect(checkFrames >= 20_000)
    var signalPower = 0.0
    var noisePower = 0.0
    for i in 0..<(checkFrames * 2) {
      let s = Double(expected[i])
      let d = Double(decoded[i]) - s
      signalPower += s * s
      noisePower += d * d
    }
    let snrDb = 10.0 * log10(signalPower / max(noisePower, 1e-18))
    #expect(snrDb > 85.0)

    let mag60 = Self.dftMagnitude(decoded, sampleRate: 48_000, channel: 0, frequency: 60, startFrame: 0, frameCount: checkFrames)
    let mag18k = Self.dftMagnitude(decoded, sampleRate: 48_000, channel: 0, frequency: 18_000, startFrame: 0, frameCount: checkFrames)
    #expect(abs(20 * log10(mag60 / 0.25)) <= 0.1)
    #expect(abs(20 * log10(mag18k / 0.25)) <= 0.1)
  }

  @Test("Opus 10ms 192k and 128k round-trip without magic cookie and stay well under MTU")
  func opusRoundTripWithoutMagicCookie() throws {
    for (profile, expectedBitrate) in [(AudioProfile.opusHigh, 192_000), (AudioProfile.opusStandard, 128_000)] {
      let emitted = Mutex<[Data]>([])
      let pipeline = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
        emitted.withLock { $0.append(data) }
      }
      defer { pipeline.stop() }

      let cfg = pipeline.configure(profile: profile, bitrate: nil, pathHint: .wanOrRelayed)
      #expect(cfg.codec == .opus)
      #expect(cfg.bitrate == expectedBitrate)
      #expect(cfg.frameDurationMs == 10)
      #expect(cfg.primingFrames > 0)

      for chunkIdx in 0..<80 {
        let base = chunkIdx * 480
        let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 480) { frame, ch in
          let t = Double(base + frame) / 48_000.0
          let baseSig = 0.25 * sin(2 * .pi * 440 * t) + 0.15 * sin(2 * .pi * 3500 * t)
            + 0.10 * sin(2 * .pi * 15_000 * t) + 0.08 * sin(2 * .pi * 17_500 * t)
          return Float(ch == 0 ? baseSig : baseSig * 0.9)
        }
        pipeline.ingest(buf)
        if chunkIdx >= 1 {
          Thread.sleep(forTimeInterval: 0.010)
        }
      }

      let deadline = ContinuousClock.now + .milliseconds(2000)
      while ContinuousClock.now < deadline {
        if emitted.withLock({ $0.count }) >= 70 { break }
        Thread.sleep(forTimeInterval: 0.01)
      }
      pipeline.stop()

      let rawPackets = emitted.withLock { $0 }
      #expect(rawPackets.count >= 70)

      var payloads: [Data] = []
      for raw in rawPackets {
        #expect(raw.count <= AudioPacket.maxDatagramPayloadBytes)
        let pkt = try AudioPacket(raw)
        #expect(pkt.codec == .opus)
        #expect(pkt.sampleFrames == 480)
        payloads.append(pkt.payload)
      }

      let decoded = try Self.decodeAudioToolboxPackets(
        formatID: kAudioFormatOpus,
        framesPerPacket: 480,
        packets: payloads
      )
      #expect(decoded.count >= 24_000 * 2)
      let rms = Self.rmsLevel(decoded, startFrame: 6_000, frameCount: 12_000)
      #expect(rms > 0.15)

      if profile == .opusHigh {
        let mag15k = Self.dftMagnitude(decoded, sampleRate: 48_000, channel: 0, frequency: 15_000, startFrame: 6_000, frameCount: 12_000)
        let mag17k5 = Self.dftMagnitude(decoded, sampleRate: 48_000, channel: 0, frequency: 17_500, startFrame: 6_000, frameCount: 12_000)
        #expect(20 * log10(mag15k / 0.10) >= -3.0)
        #expect(20 * log10(mag17k5 / 0.08) >= -3.0)
      }
    }
  }

  @Test("Strict pacer eliminates 0ms bursts even with 2048-frame Core Audio callbacks")
  func strictPacerPreventsBurstEmission() throws {
    let arrivals = Mutex<[(UInt64, Data)]>([])
    let pipeline = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
      let ts = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
      arrivals.withLock { $0.append((ts, data)) }
    }
    defer { pipeline.stop() }
    _ = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)

    // Simulate bursty 2048-frame (42.67 ms) Core Audio callbacks across ~340 ms.
    let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 2048) { frame, _ in
      Float(0.2 * sin(2 * .pi * 440 * Double(frame) / 48_000.0))
    }
    for _ in 0..<8 {
      pipeline.ingest(buf)
      Thread.sleep(forTimeInterval: 0.042)
    }

    let deadline = ContinuousClock.now + .milliseconds(400)
    while ContinuousClock.now < deadline {
      if arrivals.withLock({ $0.count }) >= 50 { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    pipeline.stop()

    let captured = arrivals.withLock { $0 }
    #expect(captured.count >= 45)

    var gapsMs: [Double] = []
    var prevSeq: UInt32?
    for i in 0..<captured.count {
      let pkt = try AudioPacket(captured[i].1)
      if let p = prevSeq {
        #expect(pkt.sequence == p &+ 1)
      }
      prevSeq = pkt.sequence
      #expect(pkt.captureDelayUs < 200_000)
      if i > 0 {
        let gapMs = Double(captured[i].0 - captured[i - 1].0) / 1_000_000.0
        gapsMs.append(gapMs)
      }
    }

    let minGapMs = gapsMs.min() ?? 0
    let sorted = gapsMs.sorted()
    let medianGapMs = sorted[sorted.count / 2]
    #expect(minGapMs >= 1.5)
    #expect(medianGapMs >= 3.5 && medianGapMs <= 7.0)
  }

  @Test("Mid-session hot-switching increments generation, resets sequence, and flags discontinuity")
  func seamlessMidSessionHotSwitching() throws {
    let packets = Mutex<[Data]>([])
    let pipeline = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
      packets.withLock { $0.append(data) }
    }
    defer { pipeline.stop() }

    let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 480) { frame, _ in
      Float(0.25 * sin(2 * .pi * 500 * Double(frame) / 48_000.0))
    }

    func feedAndWait(minNewPackets: Int, startCount: Int) {
      for _ in 0..<4 { pipeline.ingest(buf) }
      let deadline = ContinuousClock.now + .milliseconds(800)
      while ContinuousClock.now < deadline {
        if packets.withLock({ $0.count }) >= startCount + minNewPackets { break }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }

    // 0: legacy unframed default
    feedAndWait(minNewPackets: 2, startCount: 0)
    let legacyCount = packets.withLock { $0.count }
    #expect(legacyCount >= 2)
    for raw in packets.withLock({ $0 }) {
      #expect(!AudioPacket.hasMagicHeader(raw))
    }

    // 1: pcmLossless (gen 1)
    let cfg1 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg1.generation == 1)
    feedAndWait(minNewPackets: 2, startCount: legacyCount)
    let afterPCM1 = packets.withLock { Array($0.dropFirst(legacyCount)) }
    let firstPCM1 = try AudioPacket(afterPCM1[0])
    #expect(firstPCM1.generation == 1)
    #expect(firstPCM1.sequence == 0)
    #expect(firstPCM1.flags.contains(.discontinuity))

    // 2: opusHigh (gen 2)
    let base2 = packets.withLock { $0.count }
    let cfg2 = pipeline.configure(profile: .opusHigh, bitrate: nil, pathHint: .wanOrRelayed)
    #expect(cfg2.generation == 2)
    feedAndWait(minNewPackets: 2, startCount: base2)
    let afterOpusHigh = packets.withLock { Array($0.dropFirst(base2)) }
    let firstOpusHigh = try AudioPacket(afterOpusHigh[0])
    #expect(firstOpusHigh.generation == 2)
    #expect(firstOpusHigh.sequence == 0)
    #expect(firstOpusHigh.codec == .opus)
    #expect(firstOpusHigh.flags.contains(.discontinuity))

    // 3: opusStandard (gen 3)
    let base3 = packets.withLock { $0.count }
    let cfg3 = pipeline.configure(profile: .opusStandard, bitrate: nil, pathHint: .wanOrRelayed)
    #expect(cfg3.generation == 3)
    #expect(cfg3.bitrate == 128_000)
    feedAndWait(minNewPackets: 2, startCount: base3)
    let firstOpusStd = try AudioPacket(packets.withLock { $0[base3] })
    #expect(firstOpusStd.generation == 3)
    #expect(firstOpusStd.sequence == 0)

    // 4: back to legacyAACELD (gen 4, unframed)
    let base4 = packets.withLock { $0.count }
    let cfg4 = pipeline.configure(profile: .legacyAACELD, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg4.generation == 4)
    #expect(cfg4.codec == .aacELD)
    feedAndWait(minNewPackets: 2, startCount: base4)
    let legacyAgain = packets.withLock { Array($0.dropFirst(base4)) }
    #expect(legacyAgain.contains { !AudioPacket.hasMagicHeader($0) })

    // 5: back to pcmLossless (gen 5)
    let base5 = packets.withLock { $0.count }
    let cfg5 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg5.generation == 5)
    feedAndWait(minNewPackets: 2, startCount: base5)
    let firstPCM5 = try AudioPacket(packets.withLock { $0[base5] })
    #expect(firstPCM5.generation == 5)
    #expect(firstPCM5.sequence == 0)
    #expect(firstPCM5.flags.contains(.discontinuity))
  }

  @Test("Silence detection emits exactly one marker after drain and discontinuity on resume")
  func silenceDetectionAndResumeForBothRates() throws {
    // 1. Hi-Fi PCM mode with 44.1 kHz input -> silence -> resume.
    let hifiPackets = Mutex<[Data]>([])
    let hifi = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
      hifiPackets.withLock { $0.append(data) }
    }
    defer { hifi.stop() }
    _ = hifi.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)

    let active44 = Self.makePCMBuffer(sampleRate: 44_100, channels: 2, interleaved: true, frames: 512) { frame, _ in
      Float(0.2 * sin(2 * .pi * 440 * Double(frame) / 44_100.0))
    }
    let silent44 = Self.makePCMBuffer(sampleRate: 44_100, channels: 2, interleaved: true, frames: 512) { _, _ in 0 }
    for _ in 0..<8 { hifi.ingest(active44) }
    for _ in 0..<25 { hifi.ingest(silent44) }
    hifi.flushQueueForTesting()

    let deadline1 = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < deadline1 {
      let decoded = hifiPackets.withLock { $0.compactMap { try? AudioPacket($0) } }
      if decoded.contains(where: { $0.flags.contains(.silence) }) { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    Thread.sleep(forTimeInterval: 0.05)
    // Additional silence must emit ZERO extra packets.
    for _ in 0..<10 { hifi.ingest(silent44) }
    hifi.flushQueueForTesting()
    Thread.sleep(forTimeInterval: 0.03)

    let beforeResume = hifiPackets.withLock { $0.compactMap { try? AudioPacket($0) } }
    let silenceCount = beforeResume.filter { $0.flags.contains(.silence) }.count
    #expect(silenceCount == 1)

    // Resume active audio -> next packet carries .discontinuity.
    for _ in 0..<6 { hifi.ingest(active44) }
    let deadline2 = ContinuousClock.now + .milliseconds(1000)
    while ContinuousClock.now < deadline2 {
      if hifiPackets.withLock({ $0.count }) > beforeResume.count { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    let afterResume = hifiPackets.withLock { $0.compactMap { try? AudioPacket($0) } }
    #expect(afterResume.count > beforeResume.count)
    #expect(afterResume[beforeResume.count].flags.contains(.discontinuity))

    // 2. Legacy AAC-ELD mode -> single empty Data() silence marker.
    let legacyPackets = Mutex<[Data]>([])
    let legacy = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
      legacyPackets.withLock { $0.append(data) }
    }
    defer { legacy.stop() }
    let active48 = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 480) { frame, _ in
      Float(0.2 * sin(2 * .pi * 440 * Double(frame) / 48_000.0))
    }
    let silent48 = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 480) { _, _ in 0 }
    for _ in 0..<4 { legacy.ingest(active48) }
    for _ in 0..<15 { legacy.ingest(silent48) }
    legacy.flushQueueForTesting()
    let deadline3 = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < deadline3 {
      if legacyPackets.withLock({ $0.contains(where: \.isEmpty) }) { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    let emptyMarkers = legacyPackets.withLock { $0.filter(\.isEmpty) }.count
    #expect(emptyMarkers == 1)
  }

  @Test("v0.1.4 default AAC-ELD compatibility, .auto path resolution, and bitrate clamping")
  func v014CompatibilityAndAutoProfileResolution() throws {
    let queue = DispatchQueue(label: "test.audio.screenstreamer")
    let hintBox = Mutex<AudioPathHint>(.lanDirect)
    let streamer = ScreenStreamer(
      displayID: 0,
      menuBarHeight: 0,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      audioPathHint: { hintBox.withLock { $0 } }
    )
    defer { streamer.stop() }

    // Unconfigured default remains v0.1.4 legacy AAC-ELD.
    #expect(streamer.currentAudioConfig.profile == .legacyAACELD)
    #expect(streamer.currentAudioConfig.codec == .aacELD)

    // .auto on LAN -> pcmLossless (bitrate stays 1_536_000 even if bitrate argument passed).
    let lanConfig = streamer.setAudioConfig(profile: .auto, bitrate: 96_000)
    #expect(lanConfig.profile == .pcmLossless)
    #expect(lanConfig.codec == .pcmInt16LE)
    #expect(lanConfig.bitrate == 1_536_000)

    // .auto on WAN -> opusHigh.
    hintBox.withLock { $0 = .wanOrRelayed }
    let wanConfig = streamer.setAudioConfig(profile: .auto, bitrate: nil)
    #expect(wanConfig.profile == .opusHigh)
    #expect(wanConfig.codec == .opus)
    #expect(wanConfig.bitrate == 192_000)

    // Bitrate clamping on Opus (min 64k, max 256k).
    let lowClamp = streamer.setAudioConfig(profile: .opusStandard, bitrate: 16_000)
    #expect(lowClamp.bitrate == 64_000)
    let highClamp = streamer.setAudioConfig(profile: .opusHigh, bitrate: 512_000)
    #expect(highClamp.bitrate == 256_000)

    // Verify legacy pipeline produces valid unframed AAC-ELD decodable by CoreAudio without cookie.
    let legacyPackets = Mutex<[Data]>([])
    let legacyPipeline = AudioPipeline(enabled: true, initialProfile: .legacyAACELD) { data in
      legacyPackets.withLock { $0.append(data) }
    }
    defer { legacyPipeline.stop() }
    let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 480) { frame, _ in
      Float(0.3 * sin(2 * .pi * 1000 * Double(frame) / 48_000.0))
    }
    for chunkIdx in 0..<8 {
      legacyPipeline.ingest(buf)
      if chunkIdx >= 1 {
        Thread.sleep(forTimeInterval: 0.010)
      }
    }
    let deadline = ContinuousClock.now + .milliseconds(1000)
    while ContinuousClock.now < deadline {
      if legacyPackets.withLock({ $0.count }) >= 5 { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    legacyPipeline.stop()
    let rawELD = legacyPackets.withLock { $0 }
    #expect(rawELD.count >= 5)
    let decodedELD = try Self.decodeAudioToolboxPackets(
      formatID: kAudioFormatMPEG4AAC_ELD,
      framesPerPacket: 480,
      packets: rawELD
    )
    #expect(Self.rmsLevel(decodedELD, startFrame: 480, frameCount: min(1440, decodedELD.count / 2 - 480)) > 0.1)
  }
}
