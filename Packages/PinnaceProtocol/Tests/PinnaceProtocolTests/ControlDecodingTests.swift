import Foundation
@testable import PinnaceProtocol
import Testing

/// "Studio" as a CBOR text string.
private let studio: [UInt8] = [0x66, 0x53, 0x74, 0x75, 0x64, 0x69, 0x6F]

@Test func knownRequestsDecode() throws {
  #expect(try ControlRequest.decode(Data([0xA1, 0x07, 0xA0])) == .takeControl)
  #expect(try ControlRequest.decode(Data([0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC]))
    == .resizeDisplay(DisplaySize(width: 1180, height: 2556)))
  let session = ControlRequest.beginSession(options: SessionOptions(
    display: DisplaySize(width: 1180, height: 2556), maxBitrate: 20_000_000,
    fullChroma: true, hdr: false, maxFPS: nil, fitsContent: true,
    videoCodecs: [.hevc], audioCodecs: [.aacELD], audio: true
  ), role: .control)
  #expect(try ControlRequest.decode(CBOREncoder().encode(session)) == session)
}

@Test func knownResponsesDecode() throws {
  #expect(try ControlResponse.decode(Data([0xA1, 0x00, 0xA1, 0x00, 0xA3, 0x00] + studio + [0x01, 0x00, 0x02, 0x81, 0x00]))
    == .hello(host: HostInfo(computerName: "Studio", platform: .macos, features: [.launcher], controller: nil, locked: nil)))
  #expect(try ControlResponse.decode(Data([0xA1, 0x18, 0x1A, 0xA0])) == .textInputFocus(state: nil))
}

@Test func unknownRequestIsRefused() {
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(Data([0xA1, 0x18, 0x18, 0xA0])) }
}

@Test func unknownFieldOfAFieldlessRequestIsRefused() {
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(Data([0xA1, 0x07, 0xA1, 0x00, 0xF5])) }
}

@Test func unknownFieldOfARequestIsRefused() {
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x08, 0xA2, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC, 0x01, 0x02]))
  }
}

@Test func unknownFieldInANestedModelIsRefused() {
  #expect(throws: WireError.malformed(.control)) {
    try ControlResponse.decode(Data([0xA1, 0x00, 0xA1, 0x00, 0xA4, 0x00] + studio + [0x01, 0x00, 0x02, 0x81, 0x00, 0x04, 0x02]))
  }
}

@Test func nullIsRefusedWhereverItStands() {
  #expect(throws: WireError.malformed(.control)) { try ControlResponse.decode(Data([0xA1, 0x18, 0x1A, 0xA1, 0x00, 0xF6])) }
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(Data([0xA1, 0x14, 0xA1, 0x00, 0xF6])) }
}

/// A byte order mark is part of the text, kept as it is rather than stripped, so the text has one form.
@Test func byteOrderMarkStaysInText() throws {
  let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
  #expect(try ControlRequest.decode(Data([0xA1, 0x00, 0xA1, 0x00, 0xA2, 0x00, 0x63] + bom + [0x01, 0x00]))
    == .requestCode(client: ClientInfo(name: "\u{FEFF}", kind: .iphone)))
}

/// `resizeDisplay {1180, 2556}` and `takeControl`, each with one integer or length written longer than it needs.
@Test func integersLongerThanTheyNeedAreRefused() throws {
  #expect(try ControlRequest.decode(Data([0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC]))
    == .resizeDisplay(DisplaySize(width: 1180, height: 2556)))
  let longer: [[UInt8]] = [
    [0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x1A, 0x00, 0x00, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC],
    [0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x18, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC],
    [0xA1, 0x18, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC],
    [0xB8, 0x01, 0x07, 0xA0],
    [0xA1, 0x07, 0xB8, 0x00],
    [0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x00, 0x17, 0x01, 0x19, 0x09, 0xFC],
  ]
  for bytes in longer {
    #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(Data(bytes)) }
  }
}

/// `quality` with its `scale`, field 3, in each form a float might take.
@Test func floatsHaveOneForm() throws {
  func quality(_ scale: [UInt8]) -> Data {
    Data([0xA1, 0x0D, 0xA1, 0x00, 0xA5, 0x00, 0x01, 0x01, 0x02, 0x02, 0xF5, 0x03] + scale + [0x04, 0xF4])
  }
  func scale(_ bytes: [UInt8]) throws -> Double {
    guard case .quality(let quality) = try ControlResponse.decode(quality(bytes)) else { return .nan }
    return quality.scale
  }
  #expect(try scale([0xFA, 0x3F, 0x40, 0x00, 0x00]) == 0.75)
  #expect(try scale([0xFB, 0x3F, 0xB9, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9A]) == 0.1)
  #expect(try scale([0xFA, 0x7F, 0xC0, 0x00, 0x00]).isNaN)
  let refused: [[UInt8]] = [
    // An integer, a half, a double that a single holds, and NaNs other than the one.
    [0x01],
    [0xF9, 0x3C, 0x00],
    [0xFB, 0x3F, 0xE8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
    [0xFB, 0x7F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
    [0xFA, 0x7F, 0xC0, 0x00, 0x01],
    [0xFA, 0xFF, 0xC0, 0x00, 0x00],
  ]
  for bytes in refused {
    #expect(throws: WireError.malformed(.control)) { try ControlResponse.decode(quality(bytes)) }
  }

  func encoded(_ scale: Double) throws -> Data {
    try CBOREncoder().encode(ControlResponse.quality(StreamQuality(
      bitrate: 1, fps: 2, fullChroma: true, scale: scale, hdr: false
    )))
  }
  #expect(try encoded(0.75) == quality([0xFA, 0x3F, 0x40, 0x00, 0x00]))
  #expect(try encoded(1) == quality([0xFA, 0x3F, 0x80, 0x00, 0x00]))
  #expect(try encoded(0.1) == quality([0xFB, 0x3F, 0xB9, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9A]))
  // Whichever NaN it is, it goes out as the one.
  #expect(try encoded(-Double.nan) == quality([0xFA, 0x7F, 0xC0, 0x00, 0x00]))
  #expect(try encoded(Double(bitPattern: 0x7FF8_0000_0000_0001)) == quality([0xFA, 0x7F, 0xC0, 0x00, 0x00]))
}

@Test func keysOutOfOrderAreRefused() {
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x01, 0x19, 0x09, 0xFC, 0x00, 0x19, 0x04, 0x9C]))
  }
}

@Test func aMessageIsExactlyOneEntry() {
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(Data([0xA2, 0x07, 0xA0, 0x09, 0xA0])) }
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(Data([0xA1, 0x07, 0xA0, 0x00])) }
}

@Test func windowSettledSubscriptionAndResponseVectors() throws {
  let subscribeBytes = Data([0xA1, 0x18, 0x1D, 0xA0])
  #expect(try CBOREncoder().encode(ControlRequest.subscribeWindowSettled) == subscribeBytes)
  #expect(try ControlRequest.decode(subscribeBytes) == .subscribeWindowSettled)
  #expect(ControlRequest.subscribeWindowSettled.phases == [.session])
  // Fieldless request rejects any unexpected field in its inner map.
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x1D, 0xA1, 0x00, 0xF5]))
  }

  let settled = ControlResponse.windowSettled(id: 4242, width: 1180, height: 2556)
  let settledBytes = Data([
    0xA1, 0x18, 0x22, 0xA3,
    0x00, 0x19, 0x10, 0x92,
    0x01, 0x19, 0x04, 0x9C,
    0x02, 0x19, 0x09, 0xFC,
  ])
  #expect(try CBOREncoder().encode(settled) == settledBytes)
  #expect(try ControlResponse.decode(settledBytes) == settled)
}

@Test func clipboardSyncRequestAndResponseVectors() throws {
  let subscribeBytes = Data([0xA1, 0x18, 0x1E, 0xA0])
  #expect(try CBOREncoder().encode(ControlRequest.subscribeClipboard) == subscribeBytes)
  #expect(try ControlRequest.decode(subscribeBytes) == .subscribeClipboard)
  #expect(ControlRequest.subscribeClipboard.phases == [.session])
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x1E, 0xA1, 0x00, 0xF5]))
  }

  let fetchBytes = Data([0xA1, 0x18, 0x1F, 0xA0])
  #expect(try CBOREncoder().encode(ControlRequest.fetchClipboard) == fetchBytes)
  #expect(try ControlRequest.decode(fetchBytes) == .fetchClipboard)
  #expect(ControlRequest.fetchClipboard.phases == [.session])
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x1F, 0xA1, 0x00, 0xF5]))
  }

  let setReq = ControlRequest.setClipboard(text: "hello")
  let setBytes = Data([0xA1, 0x18, 0x20, 0xA1, 0x00, 0x65, 0x68, 0x65, 0x6C, 0x6C, 0x6F])
  #expect(try CBOREncoder().encode(setReq) == setBytes)
  #expect(try ControlRequest.decode(setBytes) == setReq)
  #expect(setReq.phases == [.session])

  let clipboardText = ControlResponse.clipboard(text: "hello")
  let clipboardTextBytes = Data([0xA1, 0x18, 0x23, 0xA1, 0x00, 0x65, 0x68, 0x65, 0x6C, 0x6C, 0x6F])
  #expect(try CBOREncoder().encode(clipboardText) == clipboardTextBytes)
  #expect(try ControlResponse.decode(clipboardTextBytes) == clipboardText)

  let clipboardNil = ControlResponse.clipboard(text: nil)
  let clipboardNilBytes = Data([0xA1, 0x18, 0x23, 0xA0])
  #expect(try CBOREncoder().encode(clipboardNil) == clipboardNilBytes)
  #expect(try ControlResponse.decode(clipboardNilBytes) == clipboardNil)
  #expect(throws: WireError.malformed(.control)) {
    try ControlResponse.decode(Data([0xA1, 0x18, 0x23, 0xA1, 0x00, 0xF6]))
  }
}
