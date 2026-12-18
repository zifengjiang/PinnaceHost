import Foundation

/// Flags carried in byte 2 of a framed `AudioPacket`.
public struct AudioPacketFlags: OptionSet, Hashable, Sendable {
  public let rawValue: UInt8

  public init(rawValue: UInt8) {
    self.rawValue = rawValue
  }

  /// Host transitioned to digital silence; `sampleFrames` is 0 and `payload` is empty.
  public static let silence = AudioPacketFlags(rawValue: 1 << 0)
  /// First active packet after silence, backpressure drop, or profile hot-switch; client should reset decoder state cleanly.
  public static let discontinuity = AudioPacketFlags(rawValue: 1 << 1)

  static let knownMask: UInt8 = 0x03
}

/// Framed high-fidelity audio packet sent on `RelayChannel.audio` when `HostFeature.highFidelityAudio` is negotiated.
///
/// Big-endian 24-byte header followed by codec payload:
/// `[magic: u16 = 0x5041 ("PA")][flags: u8][codec: u8][generation: u8][channels: u8][sampleFrames: u16]`
/// `[sequence: u32][sentAtUs: u64][captureDelayUs: u32][payload...]`
public struct AudioPacket: Equatable, Hashable, Sendable {
  public static let magic: UInt16 = 0x5041
  public static let headerSize = 24
  /// Conservative payload cap fitting inside Quinn's initial 1200-byte QUIC datagram (1168 - 5B datagram header = 1163B).
  public static let maxDatagramPayloadBytes = 1150
  /// Maximum audio frame payload on the reliable ordered QUIC/stream lane (`Core/src/wire.rs` `MAX_AUDIO`).
  public static let maxReliablePayloadBytes = 64 << 10

  public var flags: AudioPacketFlags
  public var codec: AudioWireCodec
  public var generation: UInt8
  public var channels: UInt8
  public var sampleFrames: UInt16
  public var sequence: UInt32
  public var sentAtUs: UInt64
  public var captureDelayUs: UInt32
  public var payload: Data

  public init(
    flags: AudioPacketFlags,
    codec: AudioWireCodec,
    generation: UInt8,
    channels: UInt8,
    sampleFrames: UInt16,
    sequence: UInt32,
    sentAtUs: UInt64,
    captureDelayUs: UInt32,
    payload: Data
  ) {
    self.flags = flags
    self.codec = codec
    self.generation = generation
    self.channels = channels
    self.sampleFrames = sampleFrames
    self.sequence = sequence
    self.sentAtUs = sentAtUs
    self.captureDelayUs = captureDelayUs
    self.payload = payload
  }

  /// Fast header magic check distinguishing framed `AudioPacket` payloads from legacy raw AAC-ELD frames.
  public static func hasMagicHeader(_ data: Data) -> Bool {
    guard data.count >= 2 else { return false }
    let second = data.index(after: data.startIndex)
    return data[data.startIndex] == 0x50 && data[second] == 0x41
  }

  public init(_ raw: Data) throws(WireError) {
    guard raw.count >= Self.headerSize else { throw .malformed(.audio) }
    var reader = WireReader(raw, channel: .audio)
    let magic = try reader.unsigned(UInt16.self)
    guard magic == Self.magic else { throw .malformed(.audio) }
    let rawFlags = try reader.unsigned(UInt8.self)
    guard (rawFlags & ~AudioPacketFlags.knownMask) == 0 else { throw .malformed(.audio) }
    let rawCodec = try reader.unsigned(UInt8.self)
    guard let codec = AudioWireCodec(rawValue: Int(rawCodec)) else { throw .malformed(.audio) }
    let generation = try reader.unsigned(UInt8.self)
    let channels = try reader.unsigned(UInt8.self)
    guard channels >= 1, channels <= 2 else { throw .malformed(.audio) }
    let sampleFrames = try reader.unsigned(UInt16.self)
    let sequence = try reader.unsigned(UInt32.self)
    let sentAtUs = try reader.unsigned(UInt64.self)
    let captureDelayUs = try reader.unsigned(UInt32.self)
    let payload = Data(reader.rest())

    let flags = AudioPacketFlags(rawValue: rawFlags)
    if flags.contains(.silence) {
      guard sampleFrames == 0, payload.isEmpty else { throw .malformed(.audio) }
    } else {
      guard sampleFrames > 0, !payload.isEmpty else { throw .malformed(.audio) }
      if codec == .pcmInt16LE {
        let expectedBytes = Int(sampleFrames) * Int(channels) * MemoryLayout<Int16>.size
        guard payload.count == expectedBytes else { throw .malformed(.audio) }
      }
    }

    self.flags = flags
    self.codec = codec
    self.generation = generation
    self.channels = channels
    self.sampleFrames = sampleFrames
    self.sequence = sequence
    self.sentAtUs = sentAtUs
    self.captureDelayUs = captureDelayUs
    self.payload = payload
  }

  public func encode() -> Data {
    var data = Data()
    data.reserveCapacity(Self.headerSize + payload.count)
    data.appendBigEndian(Self.magic)
    data.append(flags.rawValue)
    data.append(UInt8(codec.rawValue))
    data.append(generation)
    data.append(channels)
    data.appendBigEndian(sampleFrames)
    data.appendBigEndian(sequence)
    data.appendBigEndian(sentAtUs)
    data.appendBigEndian(captureDelayUs)
    data.append(payload)
    return data
  }
}
