import Compression
import CoreGraphics
import CryptoKit
import Foundation
@testable import PinnaceProtocol
import Testing

/// The shared vectors, `Host/Protocol/vectors/v1.json`: one encoded example of each wire form in `v1.md`, which the Rust
/// core checks too. Regenerate after a deliberate protocol change with `PINNACE_WRITE_VECTORS=1 swift test`.
private let vectorsFile = URL(filePath: #filePath)
  .deletingLastPathComponent()
  .appending(path: "../../../../Protocol/vectors/v1.json")
  .standardizedFileURL

@Test func vectorsFileIsWhatTheEncodersWrite() throws {
  let expected = try Vectors.make()
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  if ProcessInfo.processInfo.environment["PINNACE_WRITE_VECTORS"] != nil {
    try encoder.encode(expected).write(to: vectorsFile)
  }
  #expect(try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsFile)) == expected)
}

@Test func vectorsDecodeAndEncodeAgainInSwift() throws {
  let stored = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsFile))
  #expect(stored.version == 1)
  #expect(hex(magic) == stored.preamble)

  // The core frames, deflates and checks them; here only the header is read back, to check each payload.
  for frame in stored.frames {
    let raw = try bytes(frame.frame)
    let channel = try #require(RelayChannel(rawValue: raw[0]))
    #expect(String(describing: channel) == frame.channel)
    #expect(framed(channel, raw.dropFirst(5)) == raw)
  }

  for message in stored.messages {
    let cbor = try bytes(message.cbor)
    switch message.direction {
    case "request":
      #expect(try ControlRequest.decode(cbor).encoded() == cbor)
    case "response":
      #expect(try ControlResponse.decode(cbor).encoded() == cbor)
    default:
      Issue.record("unknown direction \(message.direction)")
    }
  }

  // Deflate output differs between implementations, so the core checks a deflated frame by what it inflates to.
  for deflated in stored.deflated {
    #expect(try bytes(deflated.frame)[0] == RelayChannel.control.rawValue | 0x80)
    _ = try ControlResponse.decode(try bytes(deflated.payload))
  }

  for input in stored.inputs {
    let payload = try bytes(input.payload)
    #expect(try InputEvent(payload).encode() == payload)
  }
  for blob in stored.blobs {
    let payload = try bytes(blob.payload)
    #expect(try Blob(payload).encode() == payload)
  }
  for packet in stored.videoPackets {
    let payload = try bytes(packet.payload)
    #expect(try VideoPacket(payload).encode() == payload)
  }

  for identity in stored.identities {
    let point = try bytes(identity.point)
    #expect(hex(Data(SHA256.hash(data: point))) == identity.key)
  }

  let secret = try bytes(stored.pairing.secret)
  for code in stored.pairing.codes {
    #expect(Pairing.code(secret: secret, index: code.index) == code.code)
  }
  for commitment in stored.pairing.commitments {
    let role = try #require(PasskeyRole(rawValue: commitment.role))
    let nonce = try bytes(commitment.nonce)
    let computed = Passkey.commitment(
      role: role, ownKey: commitment.ownKey, peerKey: commitment.peerKey, round: commitment.round,
      nonce: nonce, bit: commitment.bit
    )
    #expect(hex(computed) == commitment.commitment)
  }
}

private struct Vectors: Codable, Equatable {
  struct Frame: Codable, Equatable {
    var channel: String
    var frame: String
  }

  struct Message: Codable, Equatable {
    var direction: String
    var cbor: String
  }

  struct Deflated: Codable, Equatable {
    var frame: String
    var payload: String
  }

  struct Payload: Codable, Equatable {
    var payload: String
  }

  struct Identity: Codable, Equatable {
    var point: String
    var key: String
  }

  struct Code: Codable, Equatable {
    var index: UInt64
    var code: String
  }

  struct PairingCommitment: Codable, Equatable {
    var role: UInt8
    var ownKey: String
    var peerKey: String
    var round: Int
    var bit: UInt8
    var nonce: String
    var commitment: String
  }

  struct PairingVectors: Codable, Equatable {
    var secret: String
    var codes: [Code]
    var commitments: [PairingCommitment]
  }

  var version: Int
  var preamble: String
  var frames: [Frame]
  var messages: [Message]
  var deflated: [Deflated]
  var inputs: [Payload]
  var blobs: [Payload]
  var videoPackets: [Payload]
  var identities: [Identity]
  var pairing: PairingVectors

  static func make() throws -> Vectors {
    let secret = Data((0..<32).map { UInt8($0) })
    let nonce = Data(repeating: 0x11, count: 16)
    let phoneKey = String(repeating: "cd", count: 32)
    let hostKey = String(repeating: "ab", count: 32)
    let code = "042917"
    // A real P-256 public key, as the 65-byte uncompressed point the Keychain gives: 04, X, Y.
    let point = try P256.Signing.PrivateKey(rawRepresentation: Data((1...32).map { UInt8($0) }))
      .publicKey.x963Representation
    let keyframe = VideoPacket(
      keyframe: true, sequence: 0x0A0B_0C0D, sentAt: 0x0102_0304_0506_0708,
      nalUnits: nalUnit(Data([0x40, 0x01, 0x0C])) + nalUnit(Data([0x26, 0x01, 0xAF, 0x09]))
    )
    let delta = VideoPacket(keyframe: false, sequence: 0x0A0B_0C0E, sentAt: 42, nalUnits: nalUnit(Data([0x02, 0x01, 0xD0])))

    let frames: [(RelayChannel, Data)] = [
      (.control, ControlResponse.hello(host: HostInfo(
        computerName: "Studio", platform: .macos, features: [.launcher, .menuBar], controller: nil,
        locked: MacUser(name: "Ann", picture: nil, computerName: "Studio")
      )).encoded()),
      (.video, keyframe.encode()),
      (.audio, Data(repeating: 0x7A, count: 12)),
      (.input, InputEvent.key(keysym: Keysym.commandLeft, down: true).encode()),
      (.blob, Blob.preview(jpeg: Data([0xFF, 0xD8, 0xFF])).encode()),
      (.ping, Data([0, 0, 0, 0, 0, 0, 0, 1])),
      (.pong, Data([0, 0, 0, 0, 0, 0, 0, 1])),
      (.report, ReceiverReport(
        bytes: 120_000, milliseconds: 250, queueDelay: 4, capacity: 180_000_000
      ).encode()),
      (.videoPart, Data(repeating: 0x5A, count: 6)),
      (.bottle, Data("BN · fair winds — Bitnil".utf8)),
    ]

    let requests: [ControlRequest] = [
      .takeControl,
      .requestCode(client: ClientInfo(name: "iPhone", kind: .iphone)),
      .requestCode(client: ClientInfo(name: "iPad", kind: .ipad)),
      .requestCode(client: ClientInfo(name: "Duo", kind: .duo)),
      .requestCode(client: ClientInfo(name: "Pixel", kind: .android)),
      .requestCode(client: ClientInfo(name: "Mate", kind: .harmony)),
      .requestCode(client: ClientInfo(name: "Mac", kind: .mac)),
      .requestCode(client: ClientInfo(name: "PC", kind: .pc)),
      .authenticate(password: "pw", client: ClientInfo(name: "iPad", kind: .ipad)),
      .beginSession(options: SessionOptions(
        display: DisplaySize(width: 1180, height: 2556), maxBitrate: 20_000_000,
        fullChroma: true, hdr: false, maxFps: nil, fitsContent: true,
        videoCodecs: [.hevc, .h264], audioCodecs: [.aacEld, .opus], audio: true
      ), role: .control),
      .resizeDisplay(DisplaySize(width: 1180, height: 2556)),
      .passkeyCommit(round: 0, commitment: Data(repeating: 0xAB, count: 32)),
      .unlock(password: "pw"),
      .setAudio(on: false),
      .captureFailed(reason: .background),
      .captureFailed(reason: .off),
      .showWindow(id: 4242),
      .closeWindow(id: 4242),
      .closeWindow(),
      .fetchDockMenu(path: "/Applications/Safari.app"),
      .pressDockMenuItem(path: "/Applications/Safari.app", item: [0, 1]),
      .setTouchBarValue(pid: 501, path: [0, 2], value: 0.5),
    ]
    let responses: [ControlResponse] = [
      .sessionReady(display: DisplaySize(width: 1180, height: 2556), videoCodec: .hevc, audioCodec: .aacEld),
      .textInputFocus(state: nil),
      .controller(controller: .other(name: "iPad"), showsWindow: false),
      .screenLocked(user: MacUser(name: "Ann", picture: nil, computerName: "Studio")),
      .unlockFailed(reason: .wrongPassword),
      .unlockFailed(reason: .tooManyAttempts),
      .captureWanted(camera: CameraWant(size: DisplaySize(width: 1280, height: 720), fps: 30, codecs: [.hevc, .h264])),
      .captureWanted(camera: nil),
      .requestCameraKeyframe,
      .dockMenu(path: "/Applications/Safari.app", items: [
        MenuItem(title: "Options", submenu: [MenuItem(title: "Open at Login", mark: "✓")]),
        MenuItem(title: "", isEnabled: false),
        MenuItem(title: "Quit"),
      ]),
      .touchBar(pid: 501, items: [
        .buttons([TouchBarButton(path: [0, 0], symbol: "paintpalette", color: 0xFF2600, isSelected: true)]),
        .slider(TouchBarSlider(path: [0, 1], title: "R", value: 0.5, color: 0xFF383C)),
      ]),
      .closeButton(rect: WireRect(CGRect(x: 0.025, y: 0.015, width: 0.09, height: 0.02))),
      .closeButton(rect: nil),
      .hello(host: HostInfo(
        computerName: "Studio", platform: .macos, features: [.launcher, .camera], controller: nil, locked: nil
      )),
    ]
    let messages = requests.map { Message(direction: "request", cbor: hex($0.encoded())) }
      + responses.map { Message(direction: "response", cbor: hex($0.encoded())) }
    let launcher = ControlResponse.launcher(contents: LauncherContents(
      windows: [],
      dock: [],
      apps: ["Calendar", "Mail", "Maps", "Music", "Notes", "Photos", "Reminders", "Safari"].map {
        LauncherApp(path: "/System/Applications/\($0).app", name: $0, fileName: $0)
      }
    )).encoded()

    let inputs: [InputEvent] = [
      .pointer(x: 0.25, y: 1, buttons: PointerButtons.left.rawValue),
      .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.125, phase: .changed),
      .scroll(x: 0.5, y: 0.5, dx: 0, dy: 0.5, phase: .momentumBegan),
      .magnify(x: 0.5, y: 0.5, amount: -0.5, phase: .ended),
      .key(keysym: Keysym.returnKey, down: false),
    ]
    let blobs: [Blob] = [
      .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50, 0x4E, 0x47])),
      .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8])),
      .preview(jpeg: Data()),
      .touchBarPreview(title: "新标签页", jpeg: Data([0xFF])),
    ]

    let codes = [0, 1, 1_000_000].map { UInt64($0) }
    let commitments = try [0, 19].map { round in
      let bit = try #require(Passkey.bit(round, of: code))
      return PairingCommitment(
        role: PasskeyRole.phone.rawValue, ownKey: phoneKey, peerKey: hostKey, round: round, bit: bit,
        nonce: hex(nonce), commitment: hex(Passkey.commitment(
          role: .phone, ownKey: phoneKey, peerKey: hostKey, round: round, nonce: nonce, bit: bit
        ))
      )
    }

    return Vectors(
      version: 1,
      preamble: hex(magic),
      frames: frames.map { Frame(channel: String(describing: $0.0), frame: hex(framed($0.0, $0.1))) },
      messages: messages,
      deflated: [Deflated(frame: hex(deflatedControl(launcher)), payload: hex(launcher))],
      inputs: inputs.map { Payload(payload: hex($0.encode())) },
      blobs: blobs.map { Payload(payload: hex($0.encode())) },
      videoPackets: [keyframe, delta].map { Payload(payload: hex($0.encode())) },
      identities: [Identity(point: hex(point), key: hex(Data(SHA256.hash(data: point))))],
      pairing: PairingVectors(
        secret: hex(secret),
        codes: codes.map { Code(index: $0, code: Pairing.code(secret: secret, index: $0)) },
        commitments: commitments
      )
    )
  }
}

private let magic = Data([0x42, 0x4E, 1, 0])

/// `[channel][length: u32 BE][payload]`, as the core frames it.
private func framed(_ channel: RelayChannel, _ payload: Data) -> Data {
  frame(channel.rawValue, payload)
}

private func frame(_ channel: UInt8, _ payload: Data) -> Data {
  var data = Data([channel])
  withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
  return data + payload
}

/// A control frame whose payload is raw deflate, flagged by the channel byte's top bit.
private func deflatedControl(_ payload: Data) -> Data {
  let source = Array(payload)
  let output = [UInt8](unsafeUninitializedCapacity: source.count) { buffer, count in
    count = compression_encode_buffer(buffer.baseAddress!, buffer.count, source, source.count, nil, COMPRESSION_ZLIB)
  }
  return frame(RelayChannel.control.rawValue | 0x80, Data(output))
}

private func nalUnit(_ unit: Data) -> Data {
  var data = Data()
  withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
  data.append(unit)
  return data
}

private func hex(_ data: Data) -> String {
  data.map { String(format: "%02x", $0) }.joined()
}

private func bytes(_ hex: String) throws -> Data {
  let values = try stride(from: 0, to: hex.count, by: 2).map { offset in
    let start = hex.index(hex.startIndex, offsetBy: offset)
    return try #require(UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16))
  }
  return Data(values)
}
