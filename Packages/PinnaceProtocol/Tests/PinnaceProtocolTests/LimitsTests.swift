import Foundation
@testable import PinnaceProtocol
import Testing

/// What a reader refuses once a frame's header is in (`Host/Protocol/v1.md`, section 4).
@Suite struct LimitsTests {
  private func header(_ channel: UInt8, length: Int) -> Data {
    var data = Relay.preamble + Data([channel])
    data.appendBigEndian(UInt32(length))
    return data
  }

  private func error(from peer: RelayPeer, _ bytes: Data, raising limit: Int? = nil) -> RelayFrameError? {
    var parser = RelayFrameParser(from: peer)
    if let limit { parser.controlLimit = limit }
    parser.append(bytes)
    do throws(RelayFrameError) {
      _ = try parser.next()
      return nil
    } catch {
      return error
    }
  }

  @Test func eachEndSendsOnlyOnItsChannels() {
    #expect(error(from: .client, header(RelayChannel.audio.rawValue, length: 1)) == .unknownChannel(RelayChannel.audio.rawValue))
    #expect(error(from: .host, header(RelayChannel.audio.rawValue, length: 1)) == nil)
    // Client blobs are refused before admission and accepted up to clientBlobLimit once admitted.
    #expect(error(from: .client, header(RelayChannel.blob.rawValue, length: 1)) == .unknownChannel(RelayChannel.blob.rawValue))
    #expect(error(from: .client, header(RelayChannel.blob.rawValue, length: Relay.clientBlobLimit), raising: Relay.clientControlLimit) == nil)
    #expect(error(from: .client, header(RelayChannel.blob.rawValue, length: Relay.clientBlobLimit + 1), raising: Relay.clientControlLimit) == .frameTooLarge(Relay.clientBlobLimit + 1))
    #expect(error(from: .host, header(RelayChannel.blob.rawValue, length: 1)) == nil)
    // Video goes both ways: the client's is its camera.
    for channel in [RelayChannel.video, .videoPart] {
      #expect(error(from: .client, header(channel.rawValue, length: 1)) == nil)
      #expect(error(from: .host, header(channel.rawValue, length: 1)) == nil)
    }
    for channel in [RelayChannel.input, .report] {
      #expect(error(from: .host, header(channel.rawValue, length: 1)) == .unknownChannel(channel.rawValue))
    }
  }

  @Test func onlyControlFramesAreDeflated() {
    let deflated = Deflate.compress(Data(count: 1000))!
    for channel in [RelayChannel.video, .audio, .blob, .ping, .bottle] {
      let raw = channel.rawValue | Relay.deflateFlag
      #expect(error(from: .host, header(raw, length: deflated.count) + deflated) == .unknownChannel(raw))
    }
  }

  @Test func lengthsAreRefusedBeforeThePayloadArrives() {
    #expect(error(from: .client, header(RelayChannel.input.rawValue, length: 23)) == nil)
    #expect(error(from: .client, header(RelayChannel.input.rawValue, length: 24)) == .frameTooLarge(24))
    #expect(error(from: .host, header(RelayChannel.audio.rawValue, length: (64 << 10) + 1)) == .frameTooLarge((64 << 10) + 1))
    #expect(error(from: .host, header(RelayChannel.bottle.rawValue, length: 257)) == .frameTooLarge(257))
    #expect(error(from: .host, header(RelayChannel.control.rawValue, length: (1 << 20) + 1)) == .frameTooLarge((1 << 20) + 1))
    #expect(error(from: .host, header(RelayChannel.video.rawValue, length: Relay.maxFrameSize)) == nil)
  }

  @Test func pingsPongsAndReportsHaveOneLength() {
    for length in [0, 7, 9] {
      #expect(error(from: .client, header(RelayChannel.ping.rawValue, length: length)) == (length > 8 ? .frameTooLarge(length) : .wrongLength(length)))
      #expect(error(from: .host, header(RelayChannel.pong.rawValue, length: length)) == (length > 8 ? .frameTooLarge(length) : .wrongLength(length)))
    }
    #expect(error(from: .client, header(RelayChannel.report.rawValue, length: 23)) == .wrongLength(23))
    #expect(error(from: .client, header(RelayChannel.report.rawValue, length: 24)) == nil)
  }

  @Test func aClientsControlPayloadsAreShortUntilItIsLetIn() {
    let long = header(RelayChannel.control.rawValue, length: Relay.admissionControlLimit + 1)
    #expect(error(from: .client, long) == .frameTooLarge(Relay.admissionControlLimit + 1))
    #expect(error(from: .client, long, raising: Relay.clientControlLimit) == nil)
    let longer = header(RelayChannel.control.rawValue, length: Relay.clientControlLimit + 1)
    #expect(error(from: .client, longer, raising: Relay.clientControlLimit) == .frameTooLarge(Relay.clientControlLimit + 1))
  }

  /// Sixteen megabytes of zeros deflate to sixteen kilobytes: the limit holds for what a payload inflates to.
  @Test func aDeflatedPayloadMayNotInflatePastItsLimit() {
    let deflated = Deflate.compress(Data(count: Relay.maxFrameSize))!
    #expect(deflated.count < Relay.clientControlLimit)
    let frame = header(RelayChannel.control.rawValue | Relay.deflateFlag, length: deflated.count) + deflated
    #expect(error(from: .client, frame, raising: Relay.clientControlLimit) == .frameTooLarge(Relay.clientControlLimit + 1))
    #expect(error(from: .host, frame) == .frameTooLarge((1 << 20) + 1))
  }

  /// An array that claims a million items but holds none is refused at once, without room set aside for them.
  @Test func arraysTakeNoRoomForItemsThatNeverCome() {
    let payload = Data([0xA1, 0x0C, 0xA1, 0x00, 0x9A, 0x00, 0x0F, 0x42, 0x40])
    #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(payload) }
    let zeros = Data([0xA1, 0x13, 0xA1, 0x00, 0x9A, 0x00, 0x03, 0xFF, 0xF0]) + Data(count: 0x3FFF0)
    #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(zeros) }
  }

  @Test func videoPacketsGoOutInPartsAndJoinAgain() throws {
    let packet = Data((0..<(Relay.videoPartSize * 2 + 100)).map { UInt8(truncatingIfNeeded: $0) })
    let frames = RelayFrame.video(packet)
    #expect(frames.count == 3)
    var parser = RelayFrameParser(from: .host)
    // Sound goes between the parts.
    let audio = RelayFrame(channel: .audio, payload: Data([1, 2, 3])).encode()
    parser.append(Relay.preamble + frames[0] + audio + frames[1] + frames[2])
    var joined = Data()
    var channels: [RelayChannel] = []
    while let frame = try parser.next() {
      channels.append(frame.channel)
      if frame.channel != .audio { joined.append(frame.payload) }
    }
    #expect(channels == [.videoPart, .audio, .videoPart, .video])
    #expect(joined == packet)

    let whole = RelayFrame.video(Data(count: Relay.videoPartSize))
    #expect(whole == [RelayFrame(channel: .video, payload: Data(count: Relay.videoPartSize)).encode()])
  }

  @Test func deviceNamesAreShortAndPlain() {
    #expect(Pairing.deviceName("时光的 iPhone") == "时光的 iPhone")
    #expect(Pairing.deviceName("iPad\n已验证\u{7}") == "iPad已验证")
    let long = Pairing.deviceName(String(repeating: "鸡", count: 40))
    #expect(long == String(repeating: "鸡", count: 16))
    #expect(Pairing.deviceName(String(repeating: "a", count: 100)).utf8.count == Pairing.maxDeviceNameBytes)
    // Shortened by whole characters, never through one.
    #expect(Pairing.deviceName(String(repeating: "a", count: 46) + "👨‍👩‍👧") == String(repeating: "a", count: 46))
  }

  @Test func commitmentsOpenOnlyAtTheirLengths() {
    let nonce = Data(repeating: 9, count: Passkey.nonceLength)
    let short = Data(repeating: 9, count: 8)
    let commitment = Passkey.commitment(role: .phone, ownKey: "a", peerKey: "b", round: 0, nonce: nonce, bit: 1)
    #expect(Passkey.opens(commitment, by: .phone, ownKey: "b", peerKey: "a", round: 0, nonce: nonce, bit: 1))
    let weak = Passkey.commitment(role: .phone, ownKey: "a", peerKey: "b", round: 0, nonce: short, bit: 1)
    #expect(!Passkey.opens(weak, by: .phone, ownKey: "b", peerKey: "a", round: 0, nonce: short, bit: 1))
    #expect(!Passkey.opens(commitment.prefix(31), by: .phone, ownKey: "b", peerKey: "a", round: 0, nonce: nonce, bit: 1))
  }
}
