import CoreGraphics
import Foundation
@testable import PinnaceProtocol
import Testing

@Test func relayFrameRoundTripAndBatching() throws {
  var bytes = Relay.preamble
  RelayFrame.append(channel: .control, payload: Data([0xA1, 0x07, 0xA0]), to: &bytes)
  RelayFrame.append(channel: .video, payload: Data([0x80, 0x60, 0x00, 0x01]), to: &bytes)
  RelayFrame.append(channel: .ping, payload: Data(repeating: 1, count: 8), to: &bytes)

  var parser = RelayFrameParser(from: .host)
  parser.append(bytes)

  #expect(try parser.next() == RelayFrame(channel: .control, payload: Data([0xA1, 0x07, 0xA0])))
  #expect(try parser.next() == RelayFrame(channel: .video, payload: Data([0x80, 0x60, 0x00, 0x01])))
  #expect(try parser.next() == RelayFrame(channel: .ping, payload: Data(repeating: 1, count: 8)))
  #expect(try parser.next() == nil)
  #expect(parser.pendingBytes == 0)
}

@Test func relayFrameParserHandlesFragmentedInput() throws {
  let hello = ControlResponse.hello(host: HostInfo(
    computerName: "Mac", platform: .macos, features: [.launcher, .menuBar], controller: nil, locked: nil
  ))
  let encoded = try Relay.preamble
    + RelayFrame.control(hello)
    + RelayFrame(channel: .video, payload: Data(repeating: 0xAB, count: 1200)).encode()

  var parser = RelayFrameParser(from: .host)
  var frames: [RelayFrame] = []
  var index = encoded.startIndex
  while index < encoded.endIndex {
    let nextIndex = encoded.index(index, offsetBy: min(7, encoded.distance(from: index, to: encoded.endIndex)))
    parser.append(encoded[index..<nextIndex])
    while let frame = try parser.next() {
      frames.append(frame)
    }
    index = nextIndex
  }

  #expect(frames.count == 2)
  #expect(frames[0].channel == .control)
  #expect(try ControlResponse.decode(frames[0].payload) == hello)
  #expect(frames[1] == RelayFrame(channel: .video, payload: Data(repeating: 0xAB, count: 1200)))
}

@Test func relayParserWaitsForThePreambleAndChecksIt() throws {
  var partial = RelayFrameParser(from: .host)
  partial.append(Data([0x42, 0x4E]))
  #expect(try partial.next() == nil)

  var unsupported = RelayFrameParser(from: .host)
  unsupported.append(Data([0x42, 0x4E, 0x02, 0]))
  #expect(throws: RelayFrameError.unsupportedVersion(2)) {
    _ = try unsupported.next()
  }

  var flagged = RelayFrameParser(from: .host)
  flagged.append(Data([0x42, 0x4E, 0x01, 0x80]))
  #expect(throws: RelayFrameError.badPreamble) {
    _ = try flagged.next()
  }

  var notPinnace = RelayFrameParser(from: .host)
  notPinnace.append(Data("HTTP".utf8))
  #expect(throws: RelayFrameError.badPreamble) {
    _ = try notPinnace.next()
  }
}

@Test func relayFrameParserRejectsInvalidHeaders() {
  var unknown = RelayFrameParser(from: .host)
  unknown.append(Relay.preamble + Data([99, 0, 0, 0, 0]))
  #expect(throws: RelayFrameError.unknownChannel(99)) {
    _ = try unknown.next()
  }

  var oversized = RelayFrameParser(from: .host)
  let tooBig = UInt32(Relay.maxFrameSize + 1)
  var header = Relay.preamble + Data([RelayChannel.video.rawValue])
  withUnsafeBytes(of: tooBig.bigEndian) { header.append(contentsOf: $0) }
  oversized.append(header)
  #expect(throws: RelayFrameError.frameTooLarge(Relay.maxFrameSize + 1)) {
    _ = try oversized.next()
  }
}

@Test func controlMessageCodableRoundTrip() throws {
  let encoder = CBOREncoder()
  let decoder = CBORDecoder()

  let options = SessionOptions(
    display: DisplaySize(width: 1200, height: 2622), maxBitrate: 20_000_000,
    fullChroma: true, hdr: true, maxFPS: 30, fitsContent: true,
    videoCodecs: [.hevc, .h264], audioCodecs: [.aacELD, .opus], audio: true
  )
  let requests: [ControlRequest] = [
    .beginSession(options: options, role: .observe),
    .takeControl,
    .resizeDisplay(DisplaySize(width: 2622, height: 1200)),
    .requestKeyframe,
    .setMaxBitrate(bitrate: 3_000_000),
    .setFitsContent(fits: true),
    .text("你好"),
    .leaveTextInput,
    .fetchMenuBar,
    .fetchMenu(pid: 501, index: 2),
    .pressMenuItem(pid: 501, path: [2, 4, 0]),
    .fetchTouchBar,
    .pressTouchBarItem(pid: 501, path: [1, 0]),
    .setTouchBarValue(pid: 501, path: [1, 2], value: 0.5),
    .fetchLauncher(cachedIcons: ["/System/Applications/Notes.app"]),
    .openApp(path: "/System/Applications/Notes.app"),
    .showWindow(id: 4242, pid: 501),
    .closeWindow(id: 4242, pid: 501),
    .unlock(password: "pw"),
    .setAudio(on: true),
    .captureFailed(reason: .denied),
    .captureFailed(reason: .busy),
    .captureFailed(reason: .thermal),
    .captureFailed(reason: .off),
    .fetchDockMenu(path: "/Applications/Parallels Desktop.app"),
    .pressDockMenuItem(path: "/Applications/Parallels Desktop.app", item: [7, 0]),
    .subscribeWindowSettled,
    .subscribeClipboard,
    .fetchClipboard,
    .setClipboard(text: "hello"),
    .setMaxFPS(fps: 2),
    .setScale(scale: 0.75),
    .subscribeClipboardImage,
    .fetchClipboardImage,
    .setClipboardImage(image: ClipboardImageInfo(id: "img1", mime: "image/png", size: 4)),
    .fileTransferStart(file: FileTransferInfo(id: "xfer1", name: "a.txt", size: 4)),
    .fileTransferFinish(id: "xfer1", sha256: nil),
    .fileTransferCancel(id: "xfer1"),
    .fetchHostFiles,
    .requestHostFile(id: "host1"),
    .subscribeHostFiles,
    .fetchHostFeatures,
    .subscribeAuthPrompts,
    .authPromptRespond(id: "a1", approved: true, password: "pw"),
    .restartManagedService(service: .orca),
    .subscribeCursorShape,
    .setDesktopMode(mode: .fullDesktop, display: DisplaySize(width: 3840, height: 2160)),
    .setDesktopMode(mode: .singleApp, display: nil),
    .setAudioConfig(profile: .auto, bitrate: nil),
    .setAudioConfig(profile: .opusHigh, bitrate: 192_000),
    .setAudioConfig(profile: .auto, bitrate: nil, deliveryMode: .qualityPriority, muteHostAudio: false),
    .setAudioConfig(profile: .pcmLossless, bitrate: 192_000, deliveryMode: .lowLatency, muteHostAudio: true),
  ]
  for request in requests {
    #expect(try decoder.decode(ControlRequest.self, from: encoder.encode(request)) == request)
  }

  let items = [
    MenuItem(title: "新建窗口", shortcut: "⌘N"),
    MenuItem(title: "", isEnabled: false),
    MenuItem(title: "打开最近使用", submenu: [MenuItem(title: "清除菜单", isEnabled: false)]),
    MenuItem(title: "显示边栏", mark: "✓", shortcut: "⌃⌘S"),
  ]
  let responses: [ControlResponse] = [
    .hello(host: HostInfo(computerName: "Mac", platform: .macos, features: [.launcher], controller: nil, locked: nil)),
    .hello(host: HostInfo(
      computerName: "苹果盒子", platform: .windows, features: [.touchBar, .textInput, .unlock, .audio, .camera], controller: "Ann 的 iPhone",
      locked: MacUser(name: "Ann", picture: Data([0xFF, 0xD8]), computerName: "苹果盒子")
    )),
    .sessionReady(display: DisplaySize(width: 1200, height: 2622), videoCodec: .hevc, audioCodec: .aacELD),
    .controller(.you, showsWindow: true),
    .controller(.other(name: "Ann 的 iPhone"), showsWindow: false),
    .controller(.nobody, showsWindow: false),
    .sessionFailed(message: "需要录屏权限"),
    .display(DisplaySize(width: 2622, height: 1200)),
    .quality(StreamQuality(bitrate: 16_000_000, fps: 60, fullChroma: true, scale: 1, hdr: true)),
    .menuBar(MenuBar(pid: 501, appName: "访达", titles: ["Apple", "访达", "文件"])),
    .menu(pid: 501, index: 2, items: items),
    .menuFailed(message: "需要辅助功能权限"),
    .launcher(contents: LauncherContents(
      windows: [LauncherWindow(id: 4242, pid: 501, title: "下载", appName: "访达", appPath: "/System/Library/CoreServices/Finder.app", width: 920, height: 436)],
      dock: [DockApp(path: "/System/Applications/Mail.app", name: "邮件", isRunning: true, badge: "447")],
      apps: [LauncherApp(path: "/System/Applications/Notes.app", name: "备忘录", fileName: "Notes")],
      notice: "需要屏幕录制权限才能显示窗口"
    )),
    .launched,
    .launchFailed(message: "找不到 Pinnace 显示器"),
    .awaitingWindow(appName: "Safari"),
    .noWindowOpened,
    .windowClosed,
    .closeFailed(message: "App 没有关闭这个窗口"),
    .touchBar(pid: 501, items: [
      .buttons([TouchBarButton(path: [0, 1], title: "上一个", symbol: "backward.end.fill", isEnabled: false)]),
    ]),
    .touchBarFailed(message: "这个按钮已经消失"),
    .textInputFocus(state: TextInputState(frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: nil)),
    .textInputFocus(state: nil),
    .textInputMoved(state: TextInputState(frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: CGRect(x: 0.2, y: 0.55, width: 0, height: 0.04))),
    .screenLocked(user: MacUser(name: "Ann", picture: nil, computerName: "Studio")),
    .screenUnlocked,
    .unlockFailed(reason: .tooManyAttempts),
    .captureWanted(camera: CameraWant(size: DisplaySize(width: 1280, height: 720), fps: 30, codecs: [.hevc])),
    .captureWanted(camera: nil),
    .requestCameraKeyframe,
    .dockMenu(path: "/Applications/Parallels Desktop.app", items: items),
    .windowSettled(id: 4242, width: 1180, height: 2556),
    .clipboard(text: "hello"),
    .clipboard(text: nil),
    .clipboardImage(image: ClipboardImageInfo(id: "img1", mime: "image/png", size: 4)),
    .clipboardImage(image: nil),
    .fileTransferAck(id: "xfer1", accepted: true, reason: nil),
    .fileTransferProgress(id: "xfer1", bytesTransferred: 2),
    .fileTransferCompleted(id: "xfer1", savedPath: "/tmp/a.txt", sha256: nil),
    .fileTransferFailed(id: "xfer1", reason: "cancelled"),
    .hostFiles(files: [FileTransferInfo(id: "host1", name: "b.txt", size: 10)]),
    .fileTransferStart(file: FileTransferInfo(id: "host1", name: "b.txt", size: 10)),
    .hostFeatures(features: [.launcher, .dynamicStreamControl, .richClipboard, .fileTransfer, .windowSettled, .clipboard]),
    .hostFeatures(features: [.stylusPressure, .authApproval, .processRecovery, .cursorShape]),
    .hostFeatures(features: [.fullDesktop]),
    .hostFeatures(features: [.fullDesktop, .highFidelityAudio]),
    .authPromptDetected(prompt: AuthPromptInfo(id: "a1", kind: .sudo, appName: "Terminal", bundleID: nil, reason: "sudo")),
    .authPromptDismissed(id: "a1"),
    .authPromptResult(id: "a1", ok: true, reason: nil),
    .managedServiceRestarted(service: .pinnaceHostSelf, ok: true, message: "restarting"),
    .cursorShape(shape: .pointingHand),
    .desktopMode(mode: .fullDesktop, display: DisplaySize(width: 3840, height: 2160)),
    .desktopMode(mode: .singleApp, display: DisplaySize(width: 1200, height: 2622)),
    .audioConfigApplied(config: AudioStreamConfig(
      profile: .pcmLossless, codec: .pcmInt16LE, sampleRate: 48_000, channels: 2,
      frameDurationMs: 5, bitrate: 1_536_000, primingFrames: 0, generation: 1
    )),
    .audioConfigApplied(config: AudioStreamConfig(
      profile: .opusHigh, codec: .opus, sampleRate: 48_000, channels: 2,
      frameDurationMs: 10, bitrate: 192_000, primingFrames: 312, generation: 2
    )),
    .audioConfigApplied(config: AudioStreamConfig(
      profile: .pcmLossless, codec: .pcmInt16LE, sampleRate: 48_000, channels: 2,
      frameDurationMs: 20, bitrate: 1_536_000, primingFrames: 0, generation: 3,
      deliveryMode: .qualityPriority, muteHostAudio: false,
      captureSourceRate: 48_000, capturePath: "tap-only-48k-reliable"
    )),
  ]
  for response in responses {
    #expect(try decoder.decode(ControlResponse.self, from: encoder.encode(response)) == response)
  }
  #expect(items.map(\.isSeparator) == [false, true, false, false])
}

@Test func controlWireShapesFollowTheSpec() throws {
  func cbor(_ value: some Encodable) throws -> [UInt8] { Array(try CBOREncoder().encode(value)) }

  #expect(try cbor(ControlRequest.takeControl) == [0xA1, 0x07, 0xA0])
  #expect(try cbor(ControlResponse.screenUnlocked) == [0xA1, 0x18, 0x1D, 0xA0])
  #expect(try cbor(ControlResponse.controller(.nobody, showsWindow: false))
    == [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x02, 0xA0, 0x01, 0xF4])
  #expect(try cbor(ControlResponse.controller(.other(name: "iPad"), showsWindow: true))
    == [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x01, 0xA1, 0x00, 0x64, 0x69, 0x50, 0x61, 0x64, 0x01, 0xF5])
  #expect(try cbor(ControlResponse.textInputFocus(state: nil)) == [0xA1, 0x18, 0x1A, 0xA0])
  #expect(try cbor(ControlResponse.captureWanted(camera: nil)) == [0xA1, 0x18, 0x1F, 0xA0])
  #expect(try cbor(ControlResponse.requestCameraKeyframe) == [0xA1, 0x18, 0x20, 0xA0])
  #expect(try cbor(ControlRequest.captureFailed(reason: .thermal)) == [0xA1, 0x18, 0x19, 0xA1, 0x00, 0x03])
  #expect(try cbor(ControlRequest.pressDockMenuItem(path: "/", item: [1]))
    == [0xA1, 0x18, 0x1B, 0xA2, 0x00, 0x61, 0x2F, 0x01, 0x81, 0x01])
  #expect(try cbor(ControlResponse.dockMenu(path: "/", items: [])) == [0xA1, 0x18, 0x21, 0xA2, 0x00, 0x61, 0x2F, 0x01, 0x80])
  #expect(try cbor(ControlRequest.resizeDisplay(DisplaySize(width: 1180, height: 2556)))
    == [0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC])
  #expect(try cbor(ControlRequest.passkeyCommit(round: 1, commitment: Data([0xFB, 0xFF])))
    == [0xA1, 0x01, 0xA2, 0x00, 0x01, 0x01, 0x42, 0xFB, 0xFF])

  let capabilities = HostInfo(computerName: "Studio", platform: .macos, features: [.launcher, .menuBar], controller: nil, locked: nil)
  #expect(try cbor(ControlResponse.hello(host: capabilities))
    == [0xA1, 0x00, 0xA1, 0x00, 0xA3, 0x00, 0x66, 0x53, 0x74, 0x75, 0x64, 0x69, 0x6F, 0x01, 0x00, 0x02, 0x82, 0x00, 0x01])

  // Floats are single precision when that is exact, double otherwise.
  #expect(try cbor(ControlResponse.textInputMoved(state: TextInputState(
    frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: nil
  ))) == [
    0xA1, 0x18, 0x1B, 0xA1, 0x00, 0xA1, 0x00, 0xA4,
    0x00, 0xFA, 0x00, 0x00, 0x00, 0x00,
    0x01, 0xFA, 0x3F, 0x00, 0x00, 0x00,
    0x02, 0xFA, 0x3F, 0x80, 0x00, 0x00,
    0x03, 0xFB, 0x3F, 0xB9, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9A,
  ])

  // maxFPS (key 4) is absent; codecs are their indices.
  let options = SessionOptions(
    display: DisplaySize(width: 1, height: 2), maxBitrate: 3, fullChroma: false,
    hdr: false, maxFPS: nil, fitsContent: false, videoCodecs: [.h264], audioCodecs: [.opus], audio: false
  )
  #expect(try cbor(options) == [
    0xA8, 0x00, 0xA2, 0x00, 0x01, 0x01, 0x02, 0x01, 0x03, 0x02, 0xF4, 0x03, 0xF4, 0x05, 0xF4,
    0x06, 0x81, 0x01, 0x07, 0x81, 0x01, 0x08, 0xF4,
  ])
}

@Test func inputEventsRoundTripAndHaveTheirBytes() throws {
  let events: [InputEvent] = [
    .pointer(x: 0.25, y: 1, buttons: PointerButtons.left.rawValue),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.125, phase: .changed),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: 0.5, phase: .momentumBegan),
    .magnify(x: 0.5, y: 0.5, amount: -0.5, phase: .ended),
    .key(keysym: Keysym.commandLeft, down: true),
    .stylus(x: 0.25, y: 0.75, pressure: 0.5, tiltX: -0.25, tiltY: 0.25, buttons: PointerButtons.left.rawValue, phase: .move),
    .stylus(x: 0.25, y: 0.75, pressure: 0, tiltX: 0, tiltY: 0, buttons: 0, phase: .exit),
  ]
  for event in events {
    #expect(try InputEvent(event.encode()) == event)
  }

  #expect(InputEvent.key(keysym: Keysym.commandLeft, down: true).encode() == Data([4, 0, 0, 0xFF, 0xEB, 1]))
  #expect(InputEvent.pointer(x: 0, y: 0, buttons: 0).encode() == Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
  let stylusEncoded = InputEvent.stylus(
    x: 0.5, y: 0.25, pressure: 0.75, tiltX: -0.25, tiltY: 0.5, buttons: 1, phase: .down
  ).encode()
  #expect(stylusEncoded.count == 23)
  #expect(stylusEncoded[0] == 5)
  #expect(stylusEncoded[21] == 1)
  #expect(stylusEncoded[22] == StylusPhase.down.rawValue)
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([9]))
  }
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([4, 0, 0, 0xFF, 0xEB, 2]))
  }
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([2, 0, 0, 0, 0]))
  }
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0x08]))
  }
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([5, 0, 0, 0]))
  }
  #expect(throws: WireError.malformed(.input)) {
    var badButtons = stylusEncoded
    badButtons[21] = 0x08
    _ = try InputEvent(badButtons)
  }
  #expect(throws: WireError.malformed(.input)) {
    var badPhase = stylusEncoded
    badPhase[22] = 6
    _ = try InputEvent(badPhase)
  }
}

@Test func blobsRoundTripAndHaveTheirBytes() throws {
  let blobs: [Blob] = [
    .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50])),
    .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8])),
    .preview(jpeg: Data()),
    .touchBarPreview(title: "新标签页", jpeg: Data([0xFF])),
    .clipboardImage(id: "img_01", data: Data([0x89, 0x50, 0x4E, 0x47])),
    .fileChunk(transferID: "xfer-1", chunkIndex: 0, data: Data([0x01, 0x02, 0x03])),
  ]
  for blob in blobs {
    #expect(try Blob(blob.encode()) == blob)
  }

  #expect(Blob.preview(jpeg: Data([0xFF])).encode() == Data([3, 0, 0, 0xFF]))
  #expect(Blob.windowThumbnail(id: 7, jpeg: Data()).encode() == Data([2, 0, 1, 0x37]))
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([3, 0, 1, 0x41]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([9, 0, 0]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([1, 0, 9, 0x41]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([2, 0, 3, 0x30, 0x30, 0x37]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([2, 0, 2, 0x2B, 0x35]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([5, 0, 0]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([5, 0, 6]) + Data("../bad".utf8))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([6, 0, 7]) + Data("xfer:01".utf8))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([6, 0, 4]) + Data("xfer".utf8))
  }
}

@Test func receiverReportIsTwentyFourBytes() throws {
  let report = ReceiverReport(bytes: 120_000, milliseconds: 250, queueDelay: 4, capacity: 180_000_000)
  let payload = report.encode()
  #expect(payload.count == 24)
  #expect(try ReceiverReport(payload) == report)

  let noCapacity = ReceiverReport(bytes: 1, milliseconds: 2, queueDelay: 0, capacity: nil)
  #expect(try ReceiverReport(noCapacity.encode()) == noCapacity)
  #expect(noCapacity.encode().suffix(8) == Data(count: 8))

  #expect(throws: WireError.malformed(.report)) {
    _ = try ReceiverReport(Data(count: 23))
  }
  #expect(throws: WireError.malformed(.report)) {
    _ = try ReceiverReport(Data(count: 25))
  }
}

@Test func requestsAreAllowedOnlyInTheirPhases() {
  #expect(ControlRequest.passkeyCommit(round: 0, commitment: Data()).phases == [.admission])
  #expect(ControlRequest.authenticate(password: "pw", client: ClientInfo(name: "iPhone", kind: .iphone)).phases == [.admission])
  #expect(ControlRequest.requestPairing.phases == [.admission, .admitted])
  #expect(ControlRequest.beginSession(options: SessionOptions(
    display: DisplaySize(width: 1, height: 1), maxBitrate: 1, fullChroma: false,
    hdr: false, maxFPS: nil, fitsContent: false, videoCodecs: [.h264], audioCodecs: [.opus], audio: false
  ), role: .control).phases == [.admitted])
  #expect(ControlRequest.fetchPreview.phases == [.admitted, .session])
  #expect(ControlRequest.resizeDisplay(DisplaySize(width: 1, height: 1)).phases == [.session])
  #expect(ControlRequest.unlock(password: "pw").phases == [.session])
  #expect(ControlRequest.setAudio(on: true).phases == [.session])
  #expect(ControlRequest.captureFailed(reason: .denied).phases == [.session])
  #expect(ControlRequest.subscribeClipboard.phases == [.session])
  #expect(ControlRequest.fetchClipboard.phases == [.session])
  #expect(ControlRequest.setClipboard(text: "hello").phases == [.session])
  #expect(ControlRequest.setMaxFPS(fps: 1).phases == [.session])
  #expect(ControlRequest.setScale(scale: 0.75).phases == [.session])
  #expect(ControlRequest.subscribeClipboardImage.phases == [.session])
  #expect(ControlRequest.fetchClipboardImage.phases == [.session])
  #expect(ControlRequest.setClipboardImage(image: ClipboardImageInfo(id: "img1", mime: "image/png", size: 1)).phases == [.session])
  #expect(ControlRequest.fileTransferStart(file: FileTransferInfo(id: "f1", name: "a", size: 1)).phases == [.session])
  #expect(ControlRequest.fileTransferFinish(id: "f1", sha256: nil).phases == [.session])
  #expect(ControlRequest.fileTransferCancel(id: "f1").phases == [.session])
  #expect(ControlRequest.fetchHostFiles.phases == [.session])
  #expect(ControlRequest.requestHostFile(id: "f1").phases == [.session])
  #expect(ControlRequest.subscribeHostFiles.phases == [.session])
  #expect(ControlRequest.fetchHostFeatures.phases == [.session])
  #expect(ControlRequest.subscribeAuthPrompts.phases == [.session])
  #expect(ControlRequest.authPromptRespond(id: "a1", approved: true, password: nil).phases == [.session])
  #expect(ControlRequest.restartManagedService(service: .orca).phases == [.session])
  #expect(ControlRequest.subscribeCursorShape.phases == [.session])
  #expect(ControlRequest.setDesktopMode(mode: .fullDesktop, display: nil).phases == [.session])
  #expect(ControlRequest.setAudioConfig(profile: .auto, bitrate: nil).phases == [.session])
}

@Test func videoPacketRoundTrip() throws {
  let units = [Data([0x40, 0x01, 0x0C]), Data([0x42, 0x01, 0x01, 0x60]), Data([0x26, 0x01, 0xAF, 0x09])]
  let nalUnits = units.reduce(into: Data()) { data, unit in
    withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
    data.append(unit)
  }
  let packet = VideoPacket(keyframe: true, sequence: 0x0A0B_0C0D, sentAt: 0x0102_0304_0506_0708, nalUnits: nalUnits)
  let decoded = try VideoPacket(packet.encode())
  #expect(decoded == packet)
  #expect(decoded.units == units)
  #expect(packet.encode().prefix(13) == Data([1, 0x0A, 0x0B, 0x0C, 0x0D, 1, 2, 3, 4, 5, 6, 7, 8]))
  let header = Data([1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])
  #expect(throws: WireError.malformed(.video)) { try VideoPacket(Data([1, 2, 3])) }
  #expect(throws: WireError.malformed(.video)) { try VideoPacket(header) }
  #expect(throws: WireError.malformed(.video)) { try VideoPacket(header + Data([0, 0, 0, 0])) }
  #expect(throws: WireError.malformed(.video)) { try VideoPacket(header + Data([0, 0, 0, 5, 1, 2])) }
}

@Test func audioPacketRoundTripAndValidation() throws {
  let pcmPayload = Data(repeating: 0x3C, count: 960)
  let pcm = AudioPacket(
    flags: [.discontinuity],
    codec: .pcmInt16LE,
    generation: 3,
    channels: 2,
    sampleFrames: 240,
    sequence: 0x0102_0304,
    sentAtUs: 0x0011_2233_4455_6677,
    captureDelayUs: 4_500,
    payload: pcmPayload
  )
  let encodedPCM = pcm.encode()
  #expect(encodedPCM.count == 24 + 960)
  #expect(AudioPacket.hasMagicHeader(encodedPCM))
  #expect(!AudioPacket.hasMagicHeader(Data([0x01, 0x02])))
  #expect(try AudioPacket(encodedPCM) == pcm)

  let silence = AudioPacket(
    flags: [.silence],
    codec: .opus,
    generation: 4,
    channels: 2,
    sampleFrames: 0,
    sequence: 99,
    sentAtUs: 123_456,
    captureDelayUs: 0,
    payload: Data()
  )
  let encodedSilence = silence.encode()
  #expect(encodedSilence.count == 24)
  #expect(try AudioPacket(encodedSilence) == silence)

  // Malformed variants: short header, bad magic, unknown flags, non-empty silence, wrong PCM byte count.
  #expect(throws: WireError.malformed(.audio)) { _ = try AudioPacket(Data(count: 23)) }
  var badMagic = encodedPCM
  badMagic[0] = 0x00
  #expect(throws: WireError.malformed(.audio)) { _ = try AudioPacket(badMagic) }
  var badFlags = encodedPCM
  badFlags[2] = 0x04
  #expect(throws: WireError.malformed(.audio)) { _ = try AudioPacket(badFlags) }
  let badPCM = encodedPCM.dropLast(2)
  #expect(throws: WireError.malformed(.audio)) { _ = try AudioPacket(Data(badPCM)) }
  let badSilence = encodedSilence + Data([0x01])
  #expect(throws: WireError.malformed(.audio)) { _ = try AudioPacket(badSilence) }

  // 20 ms (960-frame) reliable PCM16 packet (24 + 3840 = 3864 bytes) fits well under maxReliablePayloadBytes.
  let pcm20msPayload = Data(repeating: 0x2A, count: 960 * 2 * 2)
  let pcm20ms = AudioPacket(
    flags: [],
    codec: .pcmInt16LE,
    generation: 5,
    channels: 2,
    sampleFrames: 960,
    sequence: 42,
    sentAtUs: 999_000,
    captureDelayUs: 2_100,
    payload: pcm20msPayload
  )
  let encoded20ms = pcm20ms.encode()
  #expect(encoded20ms.count == 24 + 3840)
  #expect(encoded20ms.count > AudioPacket.maxDatagramPayloadBytes)
  #expect(encoded20ms.count <= AudioPacket.maxReliablePayloadBytes)
  #expect(try AudioPacket(encoded20ms) == pcm20ms)
}
