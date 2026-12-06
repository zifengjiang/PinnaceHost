import CoreGraphics
import Foundation
@testable import PinnaceProtocol
import Testing

@Test func controlMessageCodableRoundTrip() throws {
  let options = SessionOptions(
    display: DisplaySize(width: 1200, height: 2622), maxBitrate: 20_000_000,
    fullChroma: true, hdr: true, maxFps: 30, fitsContent: true,
    videoCodecs: [.hevc, .h264], audioCodecs: [.aacEld, .opus], audio: true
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
    .showWindow(id: 4242),
    .closeWindow(id: 4242),
    .closeWindow(),
    .unlock(password: "pw"),
    .setAudio(on: true),
    .captureFailed(reason: .denied),
    .captureFailed(reason: .busy),
    .captureFailed(reason: .thermal),
    .captureFailed(reason: .off),
    .fetchDockMenu(path: "/Applications/Parallels Desktop.app"),
    .pressDockMenuItem(path: "/Applications/Parallels Desktop.app", item: [7, 0]),
  ]
  for request in requests {
    #expect(try ControlRequest.decode(request.encoded()) == request)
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
    .sessionReady(display: DisplaySize(width: 1200, height: 2622), videoCodec: .hevc, audioCodec: .aacEld),
    .controller(controller: .you, showsWindow: true),
    .controller(controller: .other(name: "Ann 的 iPhone"), showsWindow: false),
    .controller(controller: .nobody, showsWindow: false),
    .sessionFailed(failure: .screenRecording),
    .display(DisplaySize(width: 2622, height: 1200)),
    .quality(StreamQuality(bitrate: 16_000_000, fps: 60, fullChroma: true, scale: 1, hdr: true, size: DisplaySize(width: 1600, height: 1400))),
    .menuBar(MenuBar(pid: 501, appName: "访达", titles: ["Apple", "访达", "文件"])),
    .menu(pid: 501, index: 2, items: items),
    .menuFailed(failure: .accessibility),
    .launcher(contents: LauncherContents(
      windows: [LauncherWindow(id: 4242, pid: 501, title: "下载", appName: "访达", appPath: "/System/Library/CoreServices/Finder.app", width: 920, height: 436)],
      dock: [DockApp(path: "/System/Applications/Mail.app", name: "邮件", isRunning: true, badge: "447")],
      apps: [LauncherApp(path: "/System/Applications/Notes.app", name: "备忘录", fileName: "Notes")],
      notice: .screenRecording
    )),
    .launched,
    .launchFailed(failure: .openFailed(detail: "找不到应用程序")),
    .awaitingWindow(appName: "Safari"),
    .noWindowOpened,
    .windowClosed,
    .closeFailed(failure: .stillOpen),
    .touchBar(pid: 501, items: [
      .buttons([TouchBarButton(path: [0, 1], title: "上一个", symbol: "backward.end.fill", isEnabled: false)]),
    ]),
    .touchBarFailed(failure: .changed),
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
    .closeButton(rect: WireRect(CGRect(x: 0.025, y: 0.015, width: 0.09, height: 0.02))),
    .closeButton(rect: nil),
  ]
  for response in responses {
    #expect(try ControlResponse.decode(response.encoded()) == response)
  }
  #expect(items.map(\.isSeparator) == [false, true, false, false])
}

@Test func controlWireShapesFollowTheSpec() throws {
  #expect(cbor(ControlRequest.takeControl) == [0xA1, 0x07, 0xA0])
  #expect(cbor(ControlResponse.screenUnlocked) == [0xA1, 0x18, 0x1D, 0xA0])
  #expect(cbor(ControlResponse.controller(controller: .nobody, showsWindow: false))
    == [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x02, 0xA0, 0x01, 0xF4])
  #expect(cbor(ControlResponse.controller(controller: .other(name: "iPad"), showsWindow: true))
    == [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x01, 0xA1, 0x00, 0x64, 0x69, 0x50, 0x61, 0x64, 0x01, 0xF5])
  #expect(cbor(ControlResponse.textInputFocus(state: nil)) == [0xA1, 0x18, 0x1A, 0xA0])
  #expect(cbor(ControlResponse.captureWanted(camera: nil)) == [0xA1, 0x18, 0x1F, 0xA0])
  #expect(cbor(ControlResponse.requestCameraKeyframe) == [0xA1, 0x18, 0x20, 0xA0])
  #expect(cbor(ControlRequest.captureFailed(reason: .thermal)) == [0xA1, 0x18, 0x19, 0xA1, 0x00, 0x03])
  #expect(cbor(ControlRequest.pressDockMenuItem(path: "/", item: [1]))
    == [0xA1, 0x18, 0x1B, 0xA2, 0x00, 0x61, 0x2F, 0x01, 0x81, 0x01])
  #expect(cbor(ControlResponse.dockMenu(path: "/", items: [])) == [0xA1, 0x18, 0x21, 0xA2, 0x00, 0x61, 0x2F, 0x01, 0x80])
  #expect(cbor(ControlRequest.resizeDisplay(DisplaySize(width: 1180, height: 2556)))
    == [0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC])
  #expect(cbor(ControlRequest.passkeyCommit(round: 1, commitment: Data([0xFB, 0xFF])))
    == [0xA1, 0x01, 0xA2, 0x00, 0x01, 0x01, 0x42, 0xFB, 0xFF])
  // A failure is a case the client words, with the Mac's own text only in its fields; text in its place is malformed.
  #expect(cbor(ControlResponse.menuFailed(failure: .accessibility)) == [0xA1, 0x10, 0xA1, 0x00, 0xA1, 0x00, 0xA0])
  #expect(cbor(ControlResponse.menuFailed(failure: .other(detail: "x")))
    == [0xA1, 0x10, 0xA1, 0x00, 0xA1, 0x14, 0xA1, 0x00, 0x61, 0x78])
  #expect(throws: WireError.malformed(.control)) {
    try ControlResponse.decode(Data([0xA1, 0x10, 0xA1, 0x00, 0x61, 0x78]))
  }

  let capabilities = HostInfo(computerName: "Studio", platform: .macos, features: [.launcher, .menuBar], controller: nil, locked: nil)
  #expect(cbor(ControlResponse.hello(host: capabilities))
    == [0xA1, 0x00, 0xA1, 0x00, 0xA3, 0x00, 0x66, 0x53, 0x74, 0x75, 0x64, 0x69, 0x6F, 0x01, 0x00, 0x02, 0x82, 0x00, 0x01])

  // Floats are single precision when that is exact, double otherwise.
  #expect(cbor(ControlResponse.textInputMoved(state: TextInputState(
    frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: nil
  ))) == [
    0xA1, 0x18, 0x1B, 0xA1, 0x00, 0xA1, 0x00, 0xA4,
    0x00, 0xFA, 0x00, 0x00, 0x00, 0x00,
    0x01, 0xFA, 0x3F, 0x00, 0x00, 0x00,
    0x02, 0xFA, 0x3F, 0x80, 0x00, 0x00,
    0x03, 0xFB, 0x3F, 0xB9, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9A,
  ])

  // maxFps (key 4) is absent; codecs are their indices.
  let options = SessionOptions(
    display: DisplaySize(width: 1, height: 2), maxBitrate: 3, fullChroma: false,
    hdr: false, maxFps: nil, fitsContent: false, videoCodecs: [.h264], audioCodecs: [.opus], audio: false
  )
  #expect(cbor(ControlRequest.beginSession(options: options, role: .control)) == [
    0xA1, 0x06, 0xA2, 0x00,
    0xA8, 0x00, 0xA2, 0x00, 0x01, 0x01, 0x02, 0x01, 0x03, 0x02, 0xF4, 0x03, 0xF4, 0x05, 0xF4,
    0x06, 0x81, 0x01, 0x07, 0x81, 0x01, 0x08, 0xF4,
    0x01, 0x00,
  ])
}

private func cbor(_ request: ControlRequest) -> [UInt8] { Array(request.encoded()) }
private func cbor(_ response: ControlResponse) -> [UInt8] { Array(response.encoded()) }

@Test func inputEventsRoundTripAndHaveTheirBytes() throws {
  let events: [InputEvent] = [
    .pointer(x: 0.25, y: 1, buttons: PointerButtons.left.rawValue),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.125, phase: .changed),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: 0.5, phase: .momentumBegan),
    .magnify(x: 0.5, y: 0.5, amount: -0.5, phase: .ended),
    .key(keysym: Keysym.commandLeft, down: true),
  ]
  for event in events {
    #expect(try InputEvent(event.encode()) == event)
  }

  #expect(InputEvent.key(keysym: Keysym.commandLeft, down: true).encode() == Data([4, 0, 0, 0xFF, 0xEB, 1]))
  #expect(InputEvent.pointer(x: 0, y: 0, buttons: 0).encode() == Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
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
}

@Test func blobsRoundTripAndHaveTheirBytes() throws {
  let blobs: [Blob] = [
    .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50])),
    .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8])),
    .preview(jpeg: Data()),
    .touchBarPreview(title: "新标签页", jpeg: Data([0xFF])),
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
    hdr: false, maxFps: nil, fitsContent: false, videoCodecs: [.h264], audioCodecs: [.opus], audio: false
  ), role: .control).phases == [.admitted])
  #expect(ControlRequest.fetchPreview.phases == [.admitted, .session])
  #expect(ControlRequest.resizeDisplay(DisplaySize(width: 1, height: 1)).phases == [.session])
  #expect(ControlRequest.unlock(password: "pw").phases == [.session])
  #expect(ControlRequest.setAudio(on: true).phases == [.session])
  #expect(ControlRequest.captureFailed(reason: .denied).phases == [.session])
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
  #expect(throws: WireError.malformed(.video)) { try VideoPacket(header + Data([0, 0, 0, 1, 1, 0])) }
  #expect(throws: WireError.malformed(.video)) { try VideoPacket(Data([0x81]) + header.dropFirst() + Data([0, 0, 0, 1, 1])) }
  // A packet cut out of a longer buffer reads the same as one that starts its own.
  #expect(try VideoPacket((Data([9, 9]) + packet.encode()).dropFirst(2)) == packet)
}
