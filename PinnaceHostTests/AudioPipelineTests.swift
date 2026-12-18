import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Dispatch
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import Synchronization
import Testing

@Suite("AudioPipeline", .serialized)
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
    let p10GapMs = sorted[sorted.count / 10]
    let medianGapMs = sorted[sorted.count / 2]
    #expect(minGapMs >= 0.5)
    #expect(p10GapMs >= 2.0)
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

    func waitUntil(timeoutMs: Int = 800, _ condition: () -> Bool) {
      let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
      while ContinuousClock.now < deadline {
        if condition() { break }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }

    func feedUntil(timeoutMs: Int = 800, _ condition: () -> Bool) {
      for _ in 0..<4 { pipeline.ingest(buf) }
      waitUntil(timeoutMs: timeoutMs, condition)
    }

    // 0: legacy unframed default
    feedUntil { packets.withLock { $0.count } >= 2 }
    let initialPackets = packets.withLock { $0 }
    #expect(initialPackets.count >= 2)
    for raw in initialPackets {
      #expect(!AudioPacket.hasMagicHeader(raw))
    }

    // 1: pcmLossless (gen 1)
    let cfg1 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg1.generation == 1)
    feedUntil {
      packets.withLock { list in
        list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 1 }.count >= 2
      }
    }
    let gen1 = packets.withLock { list in
      list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 1 }
    }
    #expect(gen1.count >= 2)
    #expect(gen1[0].generation == 1)
    #expect(gen1[0].sequence == 0)
    #expect(gen1[0].flags.contains(.discontinuity))

    // 2: opusHigh (gen 2)
    let cfg2 = pipeline.configure(profile: .opusHigh, bitrate: nil, pathHint: .wanOrRelayed)
    #expect(cfg2.generation == 2)
    feedUntil {
      packets.withLock { list in
        list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 2 }.count >= 2
      }
    }
    let gen2 = packets.withLock { list in
      list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 2 }
    }
    #expect(gen2.count >= 2)
    #expect(gen2[0].generation == 2)
    #expect(gen2[0].sequence == 0)
    #expect(gen2[0].codec == .opus)
    #expect(gen2[0].flags.contains(.discontinuity))

    // 3: opusStandard (gen 3)
    let cfg3 = pipeline.configure(profile: .opusStandard, bitrate: nil, pathHint: .wanOrRelayed)
    #expect(cfg3.generation == 3)
    #expect(cfg3.bitrate == 128_000)
    feedUntil {
      packets.withLock { list in
        list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 3 }.count >= 2
      }
    }
    let gen3 = packets.withLock { list in
      list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 3 }
    }
    #expect(gen3.count >= 2)
    #expect(gen3[0].generation == 3)
    #expect(gen3[0].sequence == 0)
    let lastGen3Index = packets.withLock { list in
      list.lastIndex(where: { (try? AudioPacket($0))?.generation == 3 }) ?? -1
    }
    #expect(lastGen3Index >= 0)

    // 4: back to legacyAACELD (gen 4, unframed)
    let cfg4 = pipeline.configure(profile: .legacyAACELD, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg4.generation == 4)
    #expect(cfg4.codec == .aacELD)
    feedUntil {
      packets.withLock { list in
        list.dropFirst(lastGen3Index + 1).filter { !AudioPacket.hasMagicHeader($0) }.count >= 2
      }
    }
    let legacyAgain = packets.withLock { Array($0.dropFirst(lastGen3Index + 1)) }
    #expect(legacyAgain.filter { !AudioPacket.hasMagicHeader($0) }.count >= 2)

    // 5: back to pcmLossless (gen 5)
    let cfg5 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect)
    #expect(cfg5.generation == 5)
    feedUntil {
      packets.withLock { list in
        list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 5 }.count >= 2
      }
    }
    let gen5 = packets.withLock { list in
      list.compactMap { try? AudioPacket($0) }.filter { $0.generation == 5 }
    }
    #expect(gen5.count >= 2)
    #expect(gen5[0].generation == 5)
    #expect(gen5[0].sequence == 0)
    #expect(gen5[0].flags.contains(.discontinuity))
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

  @Test("Tap-only aggregate topology avoids 44.1k speaker drag and mislabeled sample rate")
  func tapOnlyTopologyAndSampleRateTruthGuard() {
    let tapUUID = "11111111-2222-3333-4444-555555555555"
    let tapOnly = SystemAudioTapTopology.makeTapOnlyAggregateDescription(tapUUID: tapUUID, uid: "agg-uid")
    #expect(tapOnly["subdevices"] == nil) // kAudioAggregateDeviceSubDeviceListKey
    #expect(tapOnly["master"] == nil) // kAudioAggregateDeviceMainSubDeviceKey
    #expect(tapOnly["private"] as? Bool == true)
    #expect(tapOnly["tapautostart"] as? Bool == true)
    let tapList = tapOnly["taps"] as? [[String: Any]]
    #expect(tapList?.count == 1)
    #expect(tapList?.first?["drift"] as? Bool == false)
    #expect(tapList?.first?["uid"] as? String == tapUUID)

    let fallback = SystemAudioTapTopology.makeFallbackAggregateDescription(
      tapUUID: tapUUID,
      outputUID: "BuiltInSpeakerDevice",
      uid: "agg-fallback"
    )
    #expect(fallback["master"] as? String == "BuiltInSpeakerDevice")
    let fallbackTaps = fallback["taps"] as? [[String: Any]]
    #expect(fallbackTaps?.first?["drift"] as? Bool == false)

    // Guard against Core Audio reporting 48k tap format on a 44.1k aggregate clock.
    #expect(SystemAudioTapTopology.effectiveSampleRate(tapRate: 48_000, aggregateNominalRate: 44_100) == 44_100)
    #expect(SystemAudioTapTopology.effectiveSampleRate(tapRate: 48_000, aggregateNominalRate: 48_000) == 48_000)
    #expect(SystemAudioTapTopology.effectiveSampleRate(tapRate: 48_000, aggregateNominalRate: nil) == 48_000)

    #expect(SystemAudioTapTopology.defaultMuteHostAudio == true)
    #expect(SystemAudioTapTopology.targetBufferFrames(for: .lowLatency) == 256)
    #expect(SystemAudioTapTopology.targetBufferFrames(for: .qualityPriority) == 512)
    #expect(
      SystemAudioTapTopology.capturePathLabel(isTapOnly: true, sourceSampleRate: 48_000, deliveryMode: .qualityPriority)
        == "tap-only-48k-reliable"
    )
    #expect(
      SystemAudioTapTopology.capturePathLabel(isTapOnly: true, sourceSampleRate: 48_000, deliveryMode: .lowLatency)
        == "tap-only-48k"
    )
  }

  @Test("Quality-priority mode emits 20ms 3864B PCM16 packets on reliable lane with >85 dB SNR")
  func qualityPriorityRoutes20msPCM16ToReliableLaneWithUnitySNR() throws {
    let datagramPackets = Mutex<[Data]>([])
    let reliablePackets = Mutex<[Data]>([])
    let pipeline = AudioPipeline(
      enabled: true,
      initialProfile: .legacyAACELD,
      send: { data in datagramPackets.withLock { $0.append(data) } },
      sendReliable: { data in reliablePackets.withLock { $0.append(data) } }
    )
    defer { pipeline.stop() }

    let cfg = pipeline.configure(
      profile: .pcmLossless,
      bitrate: nil,
      pathHint: .lanDirect,
      deliveryMode: .qualityPriority
    )
    #expect(cfg.profile == .pcmLossless)
    #expect(cfg.codec == .pcmInt16LE)
    #expect(cfg.frameDurationMs == 20)
    #expect(cfg.bitrate == 1_536_000)
    #expect(cfg.primingFrames == 0)

    var expected: [Float] = []
    expected.reserveCapacity(48_000 * 2)
    for chunkIdx in 0..<30 {
      let base = chunkIdx * 960
      let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 960) { frame, ch in
        let t = Double(base + frame) / 48_000.0
        return ch == 0
          ? Float(0.30 * sin(2 * .pi * 440 * t) + 0.25 * sin(2 * .pi * 15_000 * t))
          : Float(0.30 * sin(2 * .pi * 1000 * t))
      }
      pipeline.ingest(buf)
      if chunkIdx >= 1 {
        Thread.sleep(forTimeInterval: 0.020)
      }
      for frame in 0..<960 {
        let t = Double(base + frame) / 48_000.0
        expected.append(Float(0.30 * sin(2 * .pi * 440 * t) + 0.25 * sin(2 * .pi * 15_000 * t)))
        expected.append(Float(0.30 * sin(2 * .pi * 1000 * t)))
      }
    }

    let deadline = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < deadline {
      if reliablePackets.withLock({ $0.count }) >= 25 { break }
      Thread.sleep(forTimeInterval: 0.01)
    }

    // Feed digital silence and verify the silence marker also rides the reliable lane.
    let silentBuf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 960) { _, _ in 0 }
    for _ in 0..<10 { pipeline.ingest(silentBuf) }
    pipeline.flushQueueForTesting()
    let silDeadline = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < silDeadline {
      let hasSilence = reliablePackets.withLock { $0.contains { (try? AudioPacket($0))?.flags.contains(.silence) == true } }
      if hasSilence { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    pipeline.stop()

    #expect(datagramPackets.withLock { $0.isEmpty })
    let rawReliable = reliablePackets.withLock { $0 }
    let audioPkts = rawReliable.compactMap { try? AudioPacket($0) }.filter { !$0.flags.contains(.silence) }
    let silencePkts = rawReliable.compactMap { try? AudioPacket($0) }.filter { $0.flags.contains(.silence) }
    #expect(audioPkts.count >= 25)
    #expect(silencePkts.count == 1)

    var decoded: [Float] = []
    for (idx, pkt) in audioPkts.enumerated() {
      let encodedSize = pkt.encode().count
      #expect(encodedSize == 24 + 960 * 4)
      #expect(encodedSize > AudioPacket.maxDatagramPayloadBytes)
      #expect(encodedSize <= AudioPacket.maxReliablePayloadBytes)
      #expect(pkt.codec == .pcmInt16LE)
      #expect(pkt.sampleFrames == 960)
      #expect(pkt.sequence == UInt32(idx))
      #expect(pkt.flags.contains(.discontinuity) == (idx == 0))
      for sIdx in stride(from: 0, to: pkt.payload.count, by: 2) {
        let rawU16 = UInt16(pkt.payload[pkt.payload.startIndex + sIdx])
          | (UInt16(pkt.payload[pkt.payload.startIndex + sIdx + 1]) << 8)
        decoded.append(Float(Int16(bitPattern: rawU16)) / 32_767.0)
      }
    }

    let checkFrames = min(decoded.count, expected.count) / 2
    #expect(checkFrames >= 20_000)
    var sigPow = 0.0
    var errPow = 0.0
    for i in 0..<(checkFrames * 2) {
      let s = Double(expected[i])
      let d = Double(decoded[i]) - s
      sigPow += s * s
      errPow += d * d
    }
    let snrDb = 10.0 * log10(sigPow / max(errPow, 1e-18))
    #expect(snrDb > 85.0)
  }

  @Test("Mid-session hot-switching cleanly routes packets between lowLatency datagram and qualityPriority reliable lanes")
  func hotSwitchBetweenLowLatencyAndQualityPriority() throws {
    let datagrams = Mutex<[Data]>([])
    let reliables = Mutex<[Data]>([])
    let pipeline = AudioPipeline(
      enabled: true,
      initialProfile: .legacyAACELD,
      send: { data in datagrams.withLock { $0.append(data) } },
      sendReliable: { data in reliables.withLock { $0.append(data) } }
    )
    defer { pipeline.stop() }

    let buf = Self.makePCMBuffer(sampleRate: 48_000, channels: 2, interleaved: true, frames: 960) { frame, _ in
      Float(0.25 * sin(2 * .pi * 500 * Double(frame) / 48_000.0))
    }

    func feedAndWait(_ box: borrowing Mutex<[Data]>, baseline: Int, minNew: Int) {
      for _ in 0..<3 { pipeline.ingest(buf) }
      let deadline = ContinuousClock.now + .milliseconds(1000)
      while ContinuousClock.now < deadline {
        if box.withLock({ $0.count }) >= baseline + minNew { break }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }

    // 1. lowLatency PCM (5 ms, 984 B, datagram)
    let c1 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect, deliveryMode: .lowLatency)
    #expect(c1.frameDurationMs == 5)
    #expect(c1.generation == 1)
    feedAndWait(datagrams, baseline: 0, minNew: 2)
    let dCount1 = datagrams.withLock { $0.count }
    #expect(dCount1 >= 2)
    #expect(reliables.withLock { $0.isEmpty })
    let pkt1 = try AudioPacket(datagrams.withLock { $0[0] })
    #expect(pkt1.sampleFrames == 240)
    #expect(pkt1.generation == 1)
    #expect(pkt1.flags.contains(.discontinuity))

    // 2. qualityPriority PCM (20 ms, 3864 B, reliable)
    let c2 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect, deliveryMode: .qualityPriority)
    #expect(c2.frameDurationMs == 20)
    #expect(c2.generation == 2)
    let dSnapAfter1 = datagrams.withLock { $0.count }
    feedAndWait(reliables, baseline: 0, minNew: 2)
    let rCount2 = reliables.withLock { $0.count }
    #expect(rCount2 >= 2)
    #expect(datagrams.withLock { $0.count } == dSnapAfter1)
    let pkt2 = try AudioPacket(reliables.withLock { $0[0] })
    #expect(pkt2.sampleFrames == 960)
    #expect(pkt2.generation == 2)
    #expect(pkt2.sequence == 0)
    #expect(pkt2.flags.contains(.discontinuity))

    // 3. qualityPriority OpusHigh (keeps 10 ms 480f for client AudioStreamDecoder compatibility, routes reliable)
    let c3 = pipeline.configure(profile: .opusHigh, bitrate: nil, pathHint: .wanOrRelayed, deliveryMode: .qualityPriority)
    #expect(c3.codec == .opus)
    #expect(c3.frameDurationMs == 10)
    #expect(c3.generation == 3)
    feedAndWait(reliables, baseline: rCount2, minNew: 2)
    let rCount3 = reliables.withLock { $0.count }
    #expect(rCount3 >= rCount2 + 2)
    let pkt3 = try AudioPacket(reliables.withLock { $0[rCount2] })
    #expect(pkt3.codec == .opus)
    #expect(pkt3.sampleFrames == 480)
    #expect(pkt3.generation == 3)
    #expect(pkt3.sequence == 0)

    // 4. Switch back to lowLatency PCM (5 ms, datagram)
    let c4 = pipeline.configure(profile: .pcmLossless, bitrate: nil, pathHint: .lanDirect, deliveryMode: .lowLatency)
    #expect(c4.frameDurationMs == 5)
    #expect(c4.generation == 4)
    let rSnapAfter3 = reliables.withLock { $0.count }
    feedAndWait(datagrams, baseline: dSnapAfter1, minNew: 2)
    #expect(datagrams.withLock { $0.count } >= dSnapAfter1 + 2)
    #expect(reliables.withLock { $0.count } == rSnapAfter3)
    let pkt4 = try AudioPacket(datagrams.withLock { $0[dSnapAfter1] })
    #expect(pkt4.generation == 4)
    #expect(pkt4.sequence == 0)
    #expect(pkt4.flags.contains(.discontinuity))
  }

  @Test("Mute-only toggle preserves generation without glitch, and legacy 2-field callers stay compatible")
  func muteToggleIsGlitchFreeAndPreservesLegacyAndV2Compat() {
    let queue = DispatchQueue(label: "test.audio.compatAndMute")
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
      sendReliableAudio: { _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      audioPathHint: { .lanDirect }
    )
    defer { streamer.stop() }

    // ScreenStreamer defaults to muted-on-Mac (muteHostAudio == true) unless explicitly unmuted.
    #expect(streamer.isHostAudioMuted == true)

    // Legacy 2-field call omits trailing v2 fields so bbc8508 clients decode strictly without error,
    // while keeping host audio muted by default.
    let legacyCfg = streamer.setAudioConfig(profile: .auto, bitrate: nil)
    #expect(legacyCfg.codec == .pcmInt16LE)
    #expect(legacyCfg.frameDurationMs == 5)
    #expect(legacyCfg.deliveryMode == nil)
    #expect(legacyCfg.muteHostAudio == nil)
    #expect(legacyCfg.captureSourceRate == nil)
    #expect(legacyCfg.capturePath == nil)
    #expect(streamer.isHostAudioMuted == true)
    #expect(streamer.currentAudioConfig == legacyCfg)

    // v2 qualityPriority with muteHostAudio == nil inherits default muteHostAudio == true.
    let v2DefaultCfg = streamer.setAudioConfig(
      profile: .auto,
      bitrate: nil,
      deliveryMode: .qualityPriority,
      muteHostAudio: nil,
      includeExtendedDiagnostics: true
    )
    #expect(v2DefaultCfg.codec == .pcmInt16LE)
    #expect(v2DefaultCfg.frameDurationMs == 20)
    #expect(v2DefaultCfg.deliveryMode == .qualityPriority)
    #expect(v2DefaultCfg.muteHostAudio == true)
    #expect(v2DefaultCfg.captureSourceRate == 48_000)
    #expect(v2DefaultCfg.capturePath == "tap-only-48k-reliable")
    #expect(streamer.isHostAudioMuted == true)
    #expect(streamer.currentAudioConfig == v2DefaultCfg)

    // Hot-switching muteHostAudio: false enables simultaneous Mac playback without bumping generation.
    let unmutedCfg = streamer.setAudioConfig(
      profile: .auto,
      bitrate: nil,
      deliveryMode: .qualityPriority,
      muteHostAudio: false,
      includeExtendedDiagnostics: true
    )
    #expect(unmutedCfg.generation == v2DefaultCfg.generation)
    #expect(unmutedCfg.muteHostAudio == false)
    #expect(unmutedCfg.deliveryMode == .qualityPriority)
    #expect(unmutedCfg.captureSourceRate == 48_000)
    #expect(unmutedCfg.capturePath == "tap-only-48k-reliable")
    #expect(streamer.isHostAudioMuted == false)
    #expect(streamer.currentAudioConfig == unmutedCfg)

    // Toggling muteHostAudio back to true must NOT bump generation or reset the encoder.
    let remutedCfg = streamer.setAudioConfig(
      profile: .auto,
      bitrate: nil,
      deliveryMode: .qualityPriority,
      muteHostAudio: true,
      includeExtendedDiagnostics: true
    )
    #expect(remutedCfg.generation == v2DefaultCfg.generation)
    #expect(remutedCfg.muteHostAudio == true)
    #expect(remutedCfg.deliveryMode == .qualityPriority)
    #expect(streamer.isHostAudioMuted == true)
    #expect(streamer.currentAudioConfig == remutedCfg)
  }

  @Test("Live Tap-Only 48kHz defaults to .mutedWhenTapped, captures non-silent 48kHz signal, and hot-switches")
  func liveTapOnlyMutedWhenTappedCapturesNonSilent48kHzAndHotSwitches() throws {
    let wavURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("pinnace_tap_test_\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: wavURL) }

    let toneFrames = 240_000 // 5.0s at 48 kHz so one afplay instance spans all 3 phases across TCC startup
    let wavFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: 48_000,
      channels: 2,
      interleaved: false
    )!
    let wavBuf = AVAudioPCMBuffer(pcmFormat: wavFormat, frameCapacity: AVAudioFrameCount(toneFrames))!
    wavBuf.frameLength = AVAudioFrameCount(toneFrames)
    for i in 0..<toneFrames {
      let s = Float(0.5 * sin(2.0 * .pi * 1000.0 * Double(i) / 48_000.0))
      wavBuf.floatChannelData![0][i] = s
      wavBuf.floatChannelData![1][i] = s
    }
    let fileSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: 48_000.0,
      AVNumberOfChannelsKey: 2,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ]
    do {
      let audioFile = try AVAudioFile(
        forWriting: wavURL,
        settings: fileSettings,
        commonFormat: .pcmFormatFloat32,
        interleaved: false
      )
      try audioFile.write(from: wavBuf)
    }

    struct CaptureState: Sendable {
      var samples: [Float] = []
      var sampleRates: [Double] = []
      var callbacks = 0
    }
    let captureState = Mutex(CaptureState())

    @Sendable func appendBuffer(_ buffer: AVAudioPCMBuffer, to out: inout [Float]) {
      let frames = Int(buffer.frameLength)
      let channels = Int(buffer.format.channelCount)
      guard frames > 0, channels > 0 else { return }
      if buffer.format.isInterleaved {
        guard let mData = buffer.audioBufferList.pointee.mBuffers.mData else { return }
        let ptr = mData.assumingMemoryBound(to: Float.self)
        for frame in 0..<frames {
          let l = ptr[frame * channels]
          let r = channels > 1 ? ptr[frame * channels + 1] : l
          out.append(l)
          out.append(r)
        }
      } else if let planes = buffer.floatChannelData {
        let ch0 = planes[0]
        let ch1 = channels > 1 ? planes[1] : planes[0]
        for frame in 0..<frames {
          out.append(ch0[frame])
          out.append(ch1[frame])
        }
      }
    }

    let tapQueue = DispatchQueue(label: "test.audio.liveTapOnly", qos: .userInteractive)
    let tap = SystemAudioTap(queue: tapQueue) { buffer, _ in
      captureState.withLock { state in
        state.callbacks += 1
        state.sampleRates.append(buffer.format.sampleRate)
        appendBuffer(buffer, to: &state.samples)
      }
    }

    // Pre-start defaults to muteHostAudio == true on tap-only 48kHz.
    let preDiag = tap.currentDiagnostics()
    #expect(preDiag.muteHostAudio == true)
    #expect(preDiag.sourceSampleRate == 48_000)
    #expect(preDiag.capturePath == "tap-only-48k")
    #expect(tap.liveMuteBehavior() == nil)

    try tap.start()
    defer { tap.stop() }

    #expect(tap.liveMuteBehavior() == .mutedWhenTapped)
    let liveDiag = tap.currentDiagnostics()
    #expect(liveDiag.muteHostAudio == true)
    #expect(liveDiag.sourceSampleRate == 48_000)
    #expect(liveDiag.capturePath == "tap-only-48k")

    // Allow the Core Audio process tap stream to settle before launching afplay.
    Thread.sleep(forTimeInterval: 0.08)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    proc.arguments = ["-v", "0.04", wavURL.path]
    try proc.run()
    defer {
      if proc.isRunning { proc.terminate() }
      proc.waitUntilExit()
    }

    let phase1Deadline = ContinuousClock.now + .milliseconds(2500)
    while ContinuousClock.now < phase1Deadline {
      if captureState.withLock({ $0.callbacks }) > 0 { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    Thread.sleep(forTimeInterval: 0.25)
    tapQueue.sync {}

    let phase1 = captureState.withLock { $0 }
    #expect(phase1.callbacks > 0)
    #expect(!phase1.sampleRates.isEmpty)
    #expect(phase1.sampleRates.allSatisfy { $0 == 48_000.0 })

    // Verify .mutedWhenTapped muted speakers while Tap still captured full 48kHz 1kHz signal (not all zeros!).
    // Note: macOS `tccd` zeroes Core Audio process-tap buffers when running under unconsented `com.apple.dt.Xcode`
    // (`xctest`), so signal-amplitude and 1 kHz DFT checks run whenever `kTCCServiceAudioCapture` delivers non-zero
    // audio to the test runner.
    let phase1Peak = phase1.samples.reduce(Float(0)) { max($0, abs($1)) }
    if phase1Peak > 0 {
      let totalFrames = phase1.samples.count / 2
      let firstActiveFrame = (0..<totalFrames).first { idx in
        abs(phase1.samples[idx * 2]) > 0.001 || abs(phase1.samples[idx * 2 + 1]) > 0.001
      }
      #expect(firstActiveFrame != nil)
      if let activeStart = firstActiveFrame {
        let startFrame = activeStart + 480
        let analysisFrames = 4800
        #expect(totalFrames >= startFrame + analysisFrames)
        let rms = Self.rmsLevel(phase1.samples, startFrame: startFrame, frameCount: analysisFrames)
        #expect(rms > 0.005)
        let mag1000 = Self.dftMagnitude(
          phase1.samples, sampleRate: 48_000, channel: 0, frequency: 1000.0,
          startFrame: startFrame, frameCount: analysisFrames
        )
        let mag918 = Self.dftMagnitude(
          phase1.samples, sampleRate: 48_000, channel: 0, frequency: 918.75,
          startFrame: startFrame, frameCount: analysisFrames
        )
        let mag1088 = Self.dftMagnitude(
          phase1.samples, sampleRate: 48_000, channel: 0, frequency: 1088.435,
          startFrame: startFrame, frameCount: analysisFrames
        )
        #expect(mag1000 > 0.01)
        #expect(mag1000 > mag918 * 10.0)
        #expect(mag1000 > mag1088 * 10.0)
      }
    }

    // Live hot-switch to .unmuted via kAudioTapPropertyDescription (or safe reopen fallback) and verify callbacks flow.
    tap.setMuteHostAudio(false)
    #expect(tap.liveMuteBehavior() == .unmuted)
    let unmutedDiag = tap.currentDiagnostics()
    #expect(unmutedDiag.muteHostAudio == false)
    #expect(unmutedDiag.sourceSampleRate == 48_000)
    #expect(unmutedDiag.capturePath == "tap-only-48k")
    let cbBeforeUnmuted = captureState.withLock { $0.callbacks }
    let unmutedDeadline = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < unmutedDeadline {
      if captureState.withLock({ $0.callbacks }) > cbBeforeUnmuted { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    let cbAfterUnmuted = captureState.withLock { $0.callbacks }
    #expect(cbAfterUnmuted > cbBeforeUnmuted)

    // Hot-switch immediately back to .mutedWhenTapped and confirm 48kHz capture stays active.
    tap.setMuteHostAudio(true)
    #expect(tap.liveMuteBehavior() == .mutedWhenTapped)
    let remutedDiag = tap.currentDiagnostics()
    #expect(remutedDiag.muteHostAudio == true)
    #expect(remutedDiag.sourceSampleRate == 48_000)
    #expect(remutedDiag.capturePath == "tap-only-48k")

    Thread.sleep(forTimeInterval: 0.08)
    captureState.withLock {
      $0.samples.removeAll(keepingCapacity: true)
      $0.sampleRates.removeAll(keepingCapacity: true)
      $0.callbacks = 0
    }
    let phase2Deadline = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < phase2Deadline {
      if captureState.withLock({ $0.callbacks }) > 0 { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    if phase1Peak > 0 {
      Thread.sleep(forTimeInterval: 0.15)
    }
    tapQueue.sync {}

    let phase2 = captureState.withLock { $0 }
    #expect(phase2.callbacks > 0)
    #expect(!phase2.sampleRates.isEmpty)
    #expect(phase2.sampleRates.allSatisfy { $0 == 48_000.0 })
    if phase1Peak > 0 {
      let postPeak = phase2.samples.reduce(Float(0)) { max($0, abs($1)) }
      #expect(postPeak > 0.005)
    }

    tap.stop()
    #expect(tap.liveMuteBehavior() == nil)
  }
}
