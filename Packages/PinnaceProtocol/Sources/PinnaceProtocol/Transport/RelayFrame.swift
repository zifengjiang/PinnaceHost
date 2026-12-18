import Compression
import Foundation

/// The channels of a connection, numbered as `Host/Protocol/v1.md` section 4 has them.
public enum RelayChannel: UInt8, Sendable, Equatable {
  /// One CBOR `ControlRequest` or `ControlResponse`.
  case control = 0x01
  /// One `VideoPacket`: the Mac's screen from the host, the phone's camera from the client.
  case video = 0x02
  /// One audio packet.
  case audio = 0x03
  /// One `InputEvent`.
  case input = 0x04
  /// One `Blob`.
  case blob = 0x05
  /// Eight bytes the sender chooses; the other end answers with `pong` carrying the same bytes.
  case ping = 0x06
  case pong = 0x07
  /// One `ReceiverReport` from the phone, once the session is ready: how video arrived.
  case report = 0x08
  /// A part of a `VideoPacket` that isn't its last, which comes as `video`: see `RelayFrame.video(_:)`.
  case videoPart = 0x09
  /// Text one end may send at any time and the other never has to act on: see `Relay.bottleText`.
  case bottle = 0x42
}

/// Which end sent the bytes a `RelayFrameParser` reads: the channels it may use, and how long their payloads may
/// be, follow from it (`Host/Protocol/v1.md`, section 4).
public enum RelayPeer: Sendable {
  case client, host
}

extension RelayChannel {
  /// The longest payload `peer` sends on this channel, nil when it never sends on it. A client's control payloads are
  /// held to less until it is let in: see `RelayFrameParser.controlLimit`.
  func limit(from peer: RelayPeer) -> Int? {
    switch (self, peer) {
    case (.control, .host): 1 << 20
    case (.control, .client): Relay.clientControlLimit
    case (.video, _), (.blob, .host): Relay.maxFrameSize
    case (.blob, .client): Relay.clientBlobLimit
    case (.videoPart, _), (.audio, .host): 64 << 10
    // Stylus events are 23 bytes.
    case (.input, .client): 23
    case (.report, .client): 24
    case (.ping, _), (.pong, _): 8
    case (.bottle, _): 256
    case (.audio, .client), (.input, .host), (.report, .host): nil
    }
  }

  /// Whether every payload on this channel is exactly as long as its limit.
  var hasFixedLength: Bool {
    self == .ping || self == .pong || self == .report
  }
}

public enum RelayFrameError: Error, Equatable, CustomStringConvertible {
  case badPreamble
  case unsupportedVersion(UInt8)
  /// A channel the protocol doesn't have, or the peer never sends on, or one deflated that isn't `control`.
  case unknownChannel(UInt8)
  case frameTooLarge(Int)
  /// A ping, pong or report of another length than theirs.
  case wrongLength(Int)
  case malformedDeflate

  public var description: String {
    switch self {
    case .badPreamble: "无法与目标设备建立友好的连接"
    case .unsupportedVersion(let version): "协议版本不支持：\(version)"
    case .unknownChannel(let raw): "未知中继通道：\(raw)"
    case .frameTooLarge(let size): "中继帧过大（\(size) 字节）"
    case .wrongLength(let size): "中继帧长度不对（\(size) 字节）"
    case .malformedDeflate: "中继帧的压缩数据无效"
    }
  }
}

/// Wire format: `[channel: u8][length: u32 BE][payload: length bytes]`.
public struct RelayFrame: Sendable, Equatable {
  public var channel: RelayChannel
  public var payload: Data

  public init(channel: RelayChannel, payload: Data) {
    self.channel = channel
    self.payload = payload
  }

  public func encode() -> Data {
    var data = Data()
    data.reserveCapacity(Relay.headerSize + payload.count)
    Self.append(channel: channel, payload: payload, to: &data)
    return data
  }

  /// Control payloads of `Relay.deflateThreshold` bytes or more go out deflated when that is smaller.
  public static func append(channel: RelayChannel, payload: some DataProtocol, to buffer: inout Data) {
    if channel == .control, payload.count >= Relay.deflateThreshold, let deflated = Deflate.compress(payload), deflated.count < payload.count {
      appendHeader(channel.rawValue | Relay.deflateFlag, length: deflated.count, to: &buffer)
      buffer.append(contentsOf: deflated)
      return
    }
    appendHeader(channel.rawValue, length: payload.count, to: &buffer)
    buffer.append(contentsOf: payload)
  }

  private static func appendHeader(_ channel: UInt8, length: Int, to buffer: inout Data) {
    precondition(length <= Relay.maxFrameSize, "Relay frame payload exceeds maxFrameSize")
    buffer.append(channel)
    buffer.appendBigEndian(UInt32(length))
  }

  /// A control frame carrying `message` as CBOR.
  public static func control(_ message: some Encodable) throws -> Data {
    RelayFrame(channel: .control, payload: try controlPayload(message)).encode()
  }

  /// `message` as the CBOR a control frame carries. The core frames it, deflating it when big.
  public static func controlPayload(_ message: some Encodable) throws -> Data {
    try CBOREncoder().encode(message)
  }

  /// The frames an encoded `VideoPacket` goes out as on a stream: `videoPart` frames of `Relay.videoPartSize`, then a
  /// `video` frame with what is left, so sound and replies can go between them instead of waiting behind a keyframe.
  public static func video(_ packet: Data) -> [Data] {
    let starts = Array(stride(from: packet.startIndex, to: packet.endIndex, by: Relay.videoPartSize))
    return starts.map { start in
      RelayFrame(
        channel: start == starts.last ? .video : .videoPart,
        payload: packet[start..<min(start + Relay.videoPartSize, packet.endIndex)]
      ).encode()
    }
  }
}

/// Raw deflate (RFC 1951) for control payloads. Apple's `COMPRESSION_ZLIB` is raw deflate, without a zlib header.
enum Deflate {
  static func compress(_ payload: some DataProtocol) -> Data? {
    let source = Array(payload)
    let output = [UInt8](unsafeUninitializedCapacity: source.count) { buffer, count in
      guard let base = buffer.baseAddress else { return }
      count = compression_encode_buffer(base, buffer.count, source, source.count, nil, COMPRESSION_ZLIB)
    }
    return output.isEmpty ? nil : Data(output)
  }

  /// The output buffer holds one byte past `limit`, so a full buffer means the stream inflates past it.
  static func inflate(_ wire: Data, limit: Int) throws(RelayFrameError) -> Data {
    let source = Array(wire)
    let output = [UInt8](unsafeUninitializedCapacity: limit + 1) { buffer, count in
      guard let base = buffer.baseAddress else { return }
      count = compression_decode_buffer(base, buffer.count, source, source.count, nil, COMPRESSION_ZLIB)
    }
    if output.count > limit { throw .frameTooLarge(output.count) }
    if output.isEmpty { throw .malformedDeflate }
    return Data(output)
  }
}

/// Incrementally parses `RelayFrame`s from arbitrary stream chunks. The first `next()` checks the peer's preamble
/// (`Relay.preamble`), and nothing else is returned before it. A frame on a channel the peer never sends on, or longer
/// than its channel's payloads are, is refused once its header is in, before any of its payload is kept.
public struct RelayFrameParser: Sendable {
  private let peer: RelayPeer
  /// The longest control payload taken, on the wire and inflated. A host raises a client's to
  /// `Relay.clientControlLimit` once it lets the client in.
  public var controlLimit: Int
  private var buffer = Data()
  private var offset = 0
  private var greeted = false

  /// A parser for what `peer` sends.
  public init(from peer: RelayPeer) {
    self.peer = peer
    controlLimit = peer == .client ? Relay.admissionControlLimit : RelayChannel.control.limit(from: .host)!
  }

  public mutating func append(_ data: Data) {
    guard !data.isEmpty else { return }
    if offset >= buffer.count {
      buffer = data
      offset = 0
    } else {
      buffer.append(data)
    }
  }

  /// Bytes that have arrived but do not make a complete frame yet.
  public var pendingBytes: Int { buffer.count - offset }

  public mutating func next() throws(RelayFrameError) -> RelayFrame? {
    if !greeted {
      guard try readPreamble() else { return nil }
    }
    let available = buffer.count - offset
    guard available >= Relay.headerSize else { return nil }
    let base = buffer.startIndex + offset
    let rawChannel = buffer[base]
    let deflated = rawChannel & Relay.deflateFlag != 0
    // Only control payloads are ever deflated; the bit makes any other channel one the protocol doesn't have.
    guard let channel = RelayChannel(rawValue: rawChannel & ~Relay.deflateFlag), !deflated || channel == .control,
          let channelLimit = channel.limit(from: peer)
    else { throw .unknownChannel(rawChannel) }
    // Client-to-host blobs are only accepted after the client has been admitted (`hello`).
    if peer == .client && channel == .blob && controlLimit <= Relay.admissionControlLimit {
      throw .unknownChannel(rawChannel)
    }
    let limit = channel == .control ? controlLimit : channelLimit
    let length = Int(
      UInt32(buffer[base + 1]) << 24
        | UInt32(buffer[base + 2]) << 16
        | UInt32(buffer[base + 3]) << 8
        | UInt32(buffer[base + 4])
    )
    guard length <= limit else { throw .frameTooLarge(length) }
    guard !channel.hasFixedLength || length == limit else { throw .wrongLength(length) }
    let frameSize = Relay.headerSize + length
    guard available >= frameSize else { return nil }
    let wire = Data(buffer[(base + Relay.headerSize)..<(base + frameSize)])
    let payload = try deflated ? Deflate.inflate(wire, limit: limit) : wire
    offset += frameSize
    compact()
    return RelayFrame(channel: channel, payload: payload)
  }

  /// Consumes the preamble once it has arrived. Returns false while it is incomplete.
  private mutating func readPreamble() throws(RelayFrameError) -> Bool {
    let size = Relay.preamble.count
    guard buffer.count - offset >= size else { return false }
    let base = buffer.startIndex + offset
    let head = [UInt8](buffer[base..<(base + size)])
    guard head[0] == Relay.preamble[0], head[1] == Relay.preamble[1], head[3] == Relay.preamble[3] else {
      throw .badPreamble
    }
    guard head[2] == Relay.protocolVersion else { throw .unsupportedVersion(head[2]) }
    offset += size
    greeted = true
    compact()
    return true
  }

  private mutating func compact() {
    if offset == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      offset = 0
    } else if offset >= 65_536 && offset * 2 >= buffer.count {
      buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
      offset = 0
    }
  }
}
