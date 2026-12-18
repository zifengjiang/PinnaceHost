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

@Test func batchAStreamClipboardFileAndFeatureVectors() throws {
  // 33: setMaxFPS(fps: 1) -> A1 18 21 A1 00 01
  let setMaxFPSBytes = Data([0xA1, 0x18, 0x21, 0xA1, 0x00, 0x01])
  #expect(try CBOREncoder().encode(ControlRequest.setMaxFPS(fps: 1)) == setMaxFPSBytes)
  #expect(try ControlRequest.decode(setMaxFPSBytes) == .setMaxFPS(fps: 1))

  // 34: setScale(scale: 0.75) -> A1 18 22 A1 00 FA 3F 40 00 00
  let setScaleBytes = Data([0xA1, 0x18, 0x22, 0xA1, 0x00, 0xFA, 0x3F, 0x40, 0x00, 0x00])
  #expect(try CBOREncoder().encode(ControlRequest.setScale(scale: 0.75)) == setScaleBytes)
  #expect(try ControlRequest.decode(setScaleBytes) == .setScale(scale: 0.75))

  // 35, 36, 41, 43, 44 fieldless requests
  let fieldless: [(ControlRequest, UInt8)] = [
    (.subscribeClipboardImage, 0x23),
    (.fetchClipboardImage, 0x24),
    (.fetchHostFiles, 0x29),
    (.subscribeHostFiles, 0x2B),
    (.fetchHostFeatures, 0x2C),
  ]
  for (req, code) in fieldless {
    let bytes = Data([0xA1, 0x18, code, 0xA0])
    #expect(try CBOREncoder().encode(req) == bytes)
    #expect(try ControlRequest.decode(bytes) == req)
    #expect(req.phases == [.session])
  }

  // 37: setClipboardImage, 36 (response): clipboardImage
  let img = ClipboardImageInfo(id: "img_1", mime: "image/png", size: 4, width: 2, height: 2)
  let setImgReq = ControlRequest.setClipboardImage(image: img)
  #expect(try ControlRequest.decode(CBOREncoder().encode(setImgReq)) == setImgReq)
  #expect(try CBOREncoder().encode(ControlResponse.clipboardImage(image: nil)) == Data([0xA1, 0x18, 0x24, 0xA0]))
  #expect(try ControlResponse.decode(Data([0xA1, 0x18, 0x24, 0xA0])) == .clipboardImage(image: nil))

  // 38-40, 42 requests + 37-43 responses round-trip
  let file = FileTransferInfo(id: "f1", name: "a.txt", size: 10, mime: "text/plain", sha256: nil, chunkSize: 1024)
  let roundTripRequests: [ControlRequest] = [
    .setMaxFPS(fps: 2),
    .setScale(scale: 0.5),
    .setClipboardImage(image: img),
    .fileTransferStart(file: file),
    .fileTransferFinish(id: "f1", sha256: nil),
    .fileTransferFinish(id: "f1", sha256: String(repeating: "00", count: 32)),
    .fileTransferCancel(id: "f1"),
    .requestHostFile(id: "f1"),
  ]
  for req in roundTripRequests {
    #expect(req.phases == [.session])
    #expect(try ControlRequest.decode(CBOREncoder().encode(req)) == req)
  }

  let roundTripResponses: [ControlResponse] = [
    .clipboardImage(image: img),
    .clipboardImage(image: nil),
    .fileTransferAck(id: "f1", accepted: true, reason: nil),
    .fileTransferAck(id: "f1", accepted: false, reason: "denied"),
    .fileTransferProgress(id: "f1", bytesTransferred: 5),
    .fileTransferCompleted(id: "f1", savedPath: "/Users/test/Downloads/Veil/a.txt", sha256: "ab"),
    .fileTransferFailed(id: "f1", reason: "error"),
    .hostFiles(files: [file]),
    .fileTransferStart(file: file),
    .hostFeatures(features: [.launcher, .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard]),
  ]
  for resp in roundTripResponses {
    #expect(try ControlResponse.decode(CBOREncoder().encode(resp)) == resp)
  }

  // 43: hostFeatures exact wire shape
  let featBytes = Data([0xA1, 0x18, 0x2B, 0xA1, 0x00, 0x83, 0x07, 0x08, 0x09])
  #expect(try CBOREncoder().encode(ControlResponse.hostFeatures(features: [.dynamicStreamControl, .richClipboard, .fileTransfer])) == featBytes)
  #expect(try ControlResponse.decode(featBytes) == .hostFeatures(features: [.dynamicStreamControl, .richClipboard, .fileTransfer]))
}

@Test func officialV014HelloRejectsUnknownFeatureValuesAndAcceptsBaselineV1() throws {
  enum OfficialV014Feature: Int, Codable {
    case launcher, menuBar, touchBar, textInput, unlock, audio, camera
  }
  struct OfficialV014HostInfo: Codable, Equatable {
    var computerName: String
    var platform: HostPlatform
    var features: [OfficialV014Feature]
    var controller: String?
    var locked: MacUser?
    enum CodingKeys: Int, CodingKey { case computerName, platform, features, controller, locked }
  }
  enum OfficialV014Response: Codable, Equatable {
    case hello(host: OfficialV014HostInfo)
    private enum CodingKeys: Int, CodingKey { case hello }
    private enum HelloCodingKeys: Int, CodingKey { case host }
  }

  let baselinePayload = try CBOREncoder().encode(ControlResponse.hello(host: HostInfo(
    computerName: "Studio", platform: .macos, features: HostFeature.baselineV1, controller: nil, locked: nil
  )))
  let decodedByOfficial = try CBORDecoder().decode(OfficialV014Response.self, from: baselinePayload)
  #expect(decodedByOfficial == .hello(host: OfficialV014HostInfo(
    computerName: "Studio", platform: .macos,
    features: [.launcher, .menuBar, .touchBar, .textInput, .unlock, .audio, .camera],
    controller: nil, locked: nil
  )))

  // Confirm sending >= 7 inside hello would fail official 0.1.4 decoding.
  let extendedHello = try CBOREncoder().encode(ControlResponse.hello(host: HostInfo(
    computerName: "Studio", platform: .macos, features: HostFeature.baselineV1 + [.dynamicStreamControl], controller: nil, locked: nil
  )))
  #expect(throws: (any Error).self) {
    _ = try CBORDecoder().decode(OfficialV014Response.self, from: extendedHello)
  }

  // Bottle extension probe/reply round-trips and ignores unknown future tokens.
  let ext: [HostFeature] = [
    .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard,
    .stylusPressure, .authApproval, .processRecovery, .cursorShape, .fullDesktop, .highFidelityAudio,
  ]
  let bottle = HostFeature.encodeExtensionBottle(ext)
  #expect(bottle == "veil-ext/1:dynamicStreamControl,richClipboard,fileTransfer,windowSettled,clipboard,stylusPressure,authApproval,processRecovery,cursorShape,fullDesktop,highFidelityAudio")
  #expect(bottle.utf8.count <= 256)
  #expect(HostFeature.decodeExtensionBottle(bottle) == ext)
  #expect(HostFeature.decodeExtensionBottle("veil-ext/1:dynamicStreamControl,futureFeatureB") == [.dynamicStreamControl])
  #expect(HostFeature.decodeExtensionBottle(Relay.bottleText) == nil)
  #expect(!HostFeature.baselineV1.contains(.fullDesktop))
  #expect(!HostFeature.baselineV1.contains(.highFidelityAudio))
}

@Test func batchBAuthRecoveryAndCursorVectors() throws {
  // 45: subscribeAuthPrompts -> A1 18 2D A0
  let subAuthBytes = Data([0xA1, 0x18, 0x2D, 0xA0])
  #expect(try CBOREncoder().encode(ControlRequest.subscribeAuthPrompts) == subAuthBytes)
  #expect(try ControlRequest.decode(subAuthBytes) == .subscribeAuthPrompts)
  #expect(ControlRequest.subscribeAuthPrompts.phases == [.session])
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x2D, 0xA1, 0x00, 0xF5]))
  }

  // 46: authPromptRespond (with and without password)
  let respondNoPass = ControlRequest.authPromptRespond(id: "a1", approved: false, password: nil)
  let respondNoPassBytes = Data([0xA1, 0x18, 0x2E, 0xA2, 0x00, 0x62, 0x61, 0x31, 0x01, 0xF4])
  #expect(try CBOREncoder().encode(respondNoPass) == respondNoPassBytes)
  #expect(try ControlRequest.decode(respondNoPassBytes) == respondNoPass)
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x2E, 0xA3, 0x00, 0x62, 0x61, 0x31, 0x01, 0xF5, 0x02, 0xF6]))
  }

  // 47: restartManagedService -> A1 18 2F A1 00 00 / 01
  let restartOrcaBytes = Data([0xA1, 0x18, 0x2F, 0xA1, 0x00, 0x00])
  #expect(try CBOREncoder().encode(ControlRequest.restartManagedService(service: .orca)) == restartOrcaBytes)
  #expect(try ControlRequest.decode(restartOrcaBytes) == .restartManagedService(service: .orca))
  let restartSelfBytes = Data([0xA1, 0x18, 0x2F, 0xA1, 0x00, 0x01])
  #expect(try CBOREncoder().encode(ControlRequest.restartManagedService(service: .pinnaceHostSelf)) == restartSelfBytes)
  #expect(try ControlRequest.decode(restartSelfBytes) == .restartManagedService(service: .pinnaceHostSelf))

  // 48: subscribeCursorShape -> A1 18 30 A0
  let subCursorBytes = Data([0xA1, 0x18, 0x30, 0xA0])
  #expect(try CBOREncoder().encode(ControlRequest.subscribeCursorShape) == subCursorBytes)
  #expect(try ControlRequest.decode(subCursorBytes) == .subscribeCursorShape)
  #expect(ControlRequest.subscribeCursorShape.phases == [.session])

  // Responses 44..48 round-trip & exact wire checks
  let prompt = AuthPromptInfo(
    id: "auth_1", kind: .safariPasswords, appName: "Safari", bundleID: "com.apple.Safari", reason: nil
  )
  let detected = ControlResponse.authPromptDetected(prompt: prompt)
  #expect(try ControlResponse.decode(CBOREncoder().encode(detected)) == detected)

  let dismissedBytes = Data([0xA1, 0x18, 0x2D, 0xA1, 0x00, 0x62, 0x61, 0x31])
  #expect(try CBOREncoder().encode(ControlResponse.authPromptDismissed(id: "a1")) == dismissedBytes)
  #expect(try ControlResponse.decode(dismissedBytes) == .authPromptDismissed(id: "a1"))

  let resultOkBytes = Data([0xA1, 0x18, 0x2E, 0xA2, 0x00, 0x62, 0x61, 0x31, 0x01, 0xF5])
  #expect(try CBOREncoder().encode(ControlResponse.authPromptResult(id: "a1", ok: true, reason: nil)) == resultOkBytes)
  #expect(try ControlResponse.decode(resultOkBytes) == .authPromptResult(id: "a1", ok: true, reason: nil))

  let restartedBytes = Data([0xA1, 0x18, 0x2F, 0xA2, 0x00, 0x00, 0x01, 0xF5])
  #expect(try CBOREncoder().encode(ControlResponse.managedServiceRestarted(service: .orca, ok: true, message: nil)) == restartedBytes)
  #expect(try ControlResponse.decode(restartedBytes) == .managedServiceRestarted(service: .orca, ok: true, message: nil))

  for (idx, shape) in [
    CursorShape.arrow, .iBeam, .pointingHand, .openHand, .closedHand, .crosshair, .resizeLeftRight, .resizeUpDown,
  ].enumerated() {
    let bytes = Data([0xA1, 0x18, 0x30, 0xA1, 0x00, UInt8(idx)])
    #expect(try CBOREncoder().encode(ControlResponse.cursorShape(shape: shape)) == bytes)
    #expect(try ControlResponse.decode(bytes) == .cursorShape(shape: shape))
  }

  let featBytes = Data([0xA1, 0x18, 0x2B, 0xA1, 0x00, 0x84, 0x0C, 0x0D, 0x0E, 0x0F])
  #expect(try CBOREncoder().encode(ControlResponse.hostFeatures(features: [
    .stylusPressure, .authApproval, .processRecovery, .cursorShape,
  ])) == featBytes)
  #expect(try ControlResponse.decode(featBytes) == .hostFeatures(features: [
    .stylusPressure, .authApproval, .processRecovery, .cursorShape,
  ]))
}

@Test func fullDesktopModeVectors() throws {
  #expect(HostFeature.fullDesktop.rawValue == 16)

  // 49: setDesktopMode (without display)
  let enterDefaultBytes = Data([0xA1, 0x18, 0x31, 0xA1, 0x00, 0x01])
  let enterDefault = ControlRequest.setDesktopMode(mode: .fullDesktop, display: nil)
  #expect(try CBOREncoder().encode(enterDefault) == enterDefaultBytes)
  #expect(try ControlRequest.decode(enterDefaultBytes) == enterDefault)
  #expect(enterDefault.phases == [.session])

  let exitDefaultBytes = Data([0xA1, 0x18, 0x31, 0xA1, 0x00, 0x00])
  let exitDefault = ControlRequest.setDesktopMode(mode: .singleApp, display: nil)
  #expect(try CBOREncoder().encode(exitDefault) == exitDefaultBytes)
  #expect(try ControlRequest.decode(exitDefaultBytes) == exitDefault)
  #expect(exitDefault.phases == [.session])

  // Rejects explicit null for optional display field (1: null).
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x31, 0xA2, 0x00, 0x01, 0x01, 0xF6]))
  }

  // 49: setDesktopMode with explicit DisplaySize(2560, 1440)
  let enterSizedBytes = Data([
    0xA1, 0x18, 0x31, 0xA2,
    0x00, 0x01,
    0x01, 0xA2, 0x00, 0x19, 0x0A, 0x00, 0x01, 0x19, 0x05, 0xA0,
  ])
  let enterSized = ControlRequest.setDesktopMode(
    mode: .fullDesktop,
    display: DisplaySize(width: 2560, height: 1440)
  )
  #expect(try CBOREncoder().encode(enterSized) == enterSizedBytes)
  #expect(try ControlRequest.decode(enterSizedBytes) == enterSized)

  // 49: desktopMode response
  let respFullBytes = Data([
    0xA1, 0x18, 0x31, 0xA2,
    0x00, 0x01,
    0x01, 0xA2, 0x00, 0x19, 0x0A, 0x00, 0x01, 0x19, 0x05, 0xA0,
  ])
  let respFull = ControlResponse.desktopMode(
    mode: .fullDesktop,
    display: DisplaySize(width: 2560, height: 1440)
  )
  #expect(try CBOREncoder().encode(respFull) == respFullBytes)
  #expect(try ControlResponse.decode(respFullBytes) == respFull)

  let featBytes = Data([0xA1, 0x18, 0x2B, 0xA1, 0x00, 0x81, 0x10])
  #expect(try CBOREncoder().encode(ControlResponse.hostFeatures(features: [.fullDesktop])) == featBytes)
  #expect(try ControlResponse.decode(featBytes) == .hostFeatures(features: [.fullDesktop]))
}

@Test func highFidelityAudioExtensionAndReservedKeyGuards() throws {
  #expect(HostFeature.highFidelityAudio.rawValue == 17)
  let allExt: [HostFeature] = [
    .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard,
    .stylusPressure, .authApproval, .processRecovery, .cursorShape, .fullDesktop, .highFidelityAudio,
  ]
  let bottle = HostFeature.encodeExtensionBottle(allExt)
  #expect(bottle.utf8.count <= 256)
  #expect(HostFeature.decodeExtensionBottle(bottle) == allExt)

  // Key 52 (0x34): setAudioConfig & audioConfigApplied
  let reqAuto = ControlRequest.setAudioConfig(profile: .auto, bitrate: nil)
  let reqAutoBytes = Data([0xA1, 0x18, 0x34, 0xA1, 0x00, 0x04])
  #expect(try CBOREncoder().encode(reqAuto) == reqAutoBytes)
  #expect(try ControlRequest.decode(reqAutoBytes) == reqAuto)
  #expect(reqAuto.phases == [.session])

  let reqOpus = ControlRequest.setAudioConfig(profile: .opusHigh, bitrate: 192_000)
  let reqOpusBytes = Data([0xA1, 0x18, 0x34, 0xA2, 0x00, 0x02, 0x01, 0x1A, 0x00, 0x02, 0xEE, 0x00])
  #expect(try CBOREncoder().encode(reqOpus) == reqOpusBytes)
  #expect(try ControlRequest.decode(reqOpusBytes) == reqOpus)

  let applied = ControlResponse.audioConfigApplied(config: AudioStreamConfig(
    profile: .pcmLossless,
    codec: .pcmInt16LE,
    sampleRate: 48_000,
    channels: 2,
    frameDurationMs: 5,
    bitrate: 1_536_000,
    primingFrames: 0,
    generation: 1
  ))
  let appliedBytes = try CBOREncoder().encode(applied)
  #expect(appliedBytes.prefix(4) == Data([0xA1, 0x18, 0x34, 0xA1]))
  #expect(try ControlResponse.decode(appliedBytes) == applied)

  // Control keys 50–51 remain reserved and unmapped.
  for reservedKey: UInt8 in [50, 51] {
    #expect(throws: WireError.malformed(.control)) {
      try ControlRequest.decode(Data([0xA1, 0x18, reservedKey, 0xA0]))
    }
    #expect(throws: WireError.malformed(.control)) {
      try ControlResponse.decode(Data([0xA1, 0x18, reservedKey, 0xA0]))
    }
  }

  // Quality-priority & muteHostAudio trailing optional fields (keys 2..3 on request, 8..11 on config).
  let reqV2 = ControlRequest.setAudioConfig(
    profile: .auto,
    bitrate: nil,
    deliveryMode: .qualityPriority,
    muteHostAudio: false
  )
  let reqV2Bytes = Data([0xA1, 0x18, 0x34, 0xA3, 0x00, 0x04, 0x02, 0x01, 0x03, 0xF4])
  #expect(try CBOREncoder().encode(reqV2) == reqV2Bytes)
  #expect(try ControlRequest.decode(reqV2Bytes) == reqV2)
  #expect(try ControlRequest.decode(reqAutoBytes) == .setAudioConfig(
    profile: .auto, bitrate: nil, deliveryMode: nil, muteHostAudio: nil
  ))

  // Reject CBOR null (0xF6) on optional trailing fields.
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x34, 0xA2, 0x00, 0x04, 0x02, 0xF6]))
  }
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(Data([0xA1, 0x18, 0x34, 0xA2, 0x00, 0x04, 0x03, 0xF6]))
  }

  let appliedV2 = ControlResponse.audioConfigApplied(config: AudioStreamConfig(
    profile: .pcmLossless,
    codec: .pcmInt16LE,
    sampleRate: 48_000,
    channels: 2,
    frameDurationMs: 20,
    bitrate: 1_536_000,
    primingFrames: 0,
    generation: 3,
    deliveryMode: .qualityPriority,
    muteHostAudio: false,
    captureSourceRate: 48_000,
    capturePath: "tap-only-48k-reliable"
  ))
  let appliedV2Bytes = try CBOREncoder().encode(appliedV2)
  #expect(try ControlResponse.decode(appliedV2Bytes) == appliedV2)

  // Verify an older 8-field bbc8508 client strictly decodes AudioStreamConfig when optional trailing fields are nil,
  // and rejects unknown trailing fields when populated.
  struct Legacy8FieldAudioConfig: Codable, Equatable {
    var profile: AudioProfile
    var codec: AudioWireCodec
    var sampleRate: Int
    var channels: Int
    var frameDurationMs: Int
    var bitrate: Int
    var primingFrames: Int
    var generation: UInt8
    enum CodingKeys: Int, CodingKey {
      case profile, codec, sampleRate, channels, frameDurationMs, bitrate, primingFrames, generation
    }
  }
  enum Legacy8FieldResponse: Codable, Equatable {
    case audioConfigApplied(config: Legacy8FieldAudioConfig)
    enum CodingKeys: Int, CodingKey { case audioConfigApplied = 52 }
    enum AudioConfigAppliedCodingKeys: Int, CodingKey { case config }
  }
  let decodedLegacy = try CBORDecoder().decode(Legacy8FieldResponse.self, from: appliedBytes)
  #expect(decodedLegacy == .audioConfigApplied(config: Legacy8FieldAudioConfig(
    profile: .pcmLossless, codec: .pcmInt16LE, sampleRate: 48_000, channels: 2,
    frameDurationMs: 5, bitrate: 1_536_000, primingFrames: 0, generation: 1
  )))
  #expect(throws: (any Error).self) {
    _ = try CBORDecoder().decode(Legacy8FieldResponse.self, from: appliedV2Bytes)
  }
}
