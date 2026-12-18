import Foundation

/// What the host tells a client about itself when the client connects.
public struct HostInfo: Codable, Hashable, Sendable {
  /// The Mac's name, as in its Sharing settings, such as "Ann's MacBook Pro"; what a phone calls it unless its person
  /// named it.
  public var computerName: String
  public var platform: HostPlatform
  /// The parts of the protocol this host serves. A client doesn't ask for what isn't listed.
  public var features: [HostFeature]
  /// The name of the device operating the Mac in another connection, which the phone asks its person about before
  /// `beginSession`: watch, or take over. Nil when no device operates it, or the one that does is this same device, as
  /// after a dropped connection.
  public var controller: String?
  /// Whose password unlocks the Mac's screen, while it is locked, so the phone can ask for it before the display is
  /// made, and its list can say so without connecting. Nil when unlocked. Changes from here on come as `screenLocked`
  /// and `screenUnlocked`, once the session is ready.
  public var locked: MacUser?

  public init(
    computerName: String, platform: HostPlatform, features: [HostFeature], controller: String?, locked: MacUser?
  ) {
    self.computerName = computerName
    self.platform = platform
    self.features = features
    self.controller = controller
    self.locked = locked
  }

  enum CodingKeys: Int, CodingKey {
    case computerName, platform, features, controller, locked
  }
}

public enum HostPlatform: Int, Codable, Hashable, Sendable {
  case macos, windows, linux

  public var deviceKind: DeviceKind {
    self == .macos ? .mac : .pc
  }
}

public enum HostFeature: Int, Codable, Hashable, Sendable {
  case launcher, menuBar, touchBar, textInput, unlock, audio
  /// The Mac has the phone's camera among its own, and may send `captureWanted`.
  case camera
  /// Dynamic stream rate/scale control (`setMaxFPS`, `setScale`).
  case dynamicStreamControl
  /// Rich clipboard image sync (`subscribeClipboardImage`, `fetchClipboardImage`, `setClipboardImage`, `clipboardImage`).
  case richClipboard
  /// Bidirectional chunked file transfer (`fileTransferStart/Finish/Cancel`, `fetchHostFiles`, `requestHostFile`, `subscribeHostFiles`).
  case fileTransfer
  /// Opt-in window settled signal (`subscribeWindowSettled`, `windowSettled`).
  case windowSettled
  /// Bidirectional text clipboard sync (`subscribeClipboard`, `fetchClipboard`, `setClipboard`, `clipboard`).
  case clipboard
  /// Apple Pencil pressure & tilt injection (`InputEvent.stylus`).
  case stylusPressure
  /// macOS Touch ID / password prompt detection and Face ID-delegated approval (`subscribeAuthPrompts`, `authPromptRespond`).
  case authApproval
  /// Allowlisted managed service restart control (`restartManagedService`, `managedServiceRestarted`).
  case processRecovery
  /// Real-time macOS cursor shape sync (`subscribeCursorShape`, `cursorShape`).
  case cursorShape
  /// External-display full macOS desktop mode (`setDesktopMode`, `desktopMode`).
  case fullDesktop = 16
  /// High-fidelity lossless/Opus paced audio pipeline (`setAudioConfig`, `audioConfigApplied`, framed `AudioPacket`).
  case highFidelityAudio = 17

  /// The v0.1.4 baseline features safe to send inside `ControlResponse.hello` to official 0.1.1/0.1.4 clients.
  public static let baselineV1: [HostFeature] = [
    .launcher, .menuBar, .touchBar, .textInput, .unlock, .audio, .camera,
  ]

  /// Encodes extended feature tokens into a `RelayChannel.bottle` reply (`"veil-ext/1:token1,token2,..."`).
  public static func encodeExtensionBottle(_ features: [HostFeature]) -> String {
    let tokens = features.compactMap(\.extensionBottleToken)
    return "\(Relay.extensionProbeText):\(tokens.joined(separator: ","))"
  }

  /// Decodes a host's `"veil-ext/1:..."` bottle reply into known `HostFeature` values (ignoring unknown future tokens).
  public static func decodeExtensionBottle(_ text: String) -> [HostFeature]? {
    let prefix = "\(Relay.extensionProbeText):"
    guard text.hasPrefix(prefix) else { return nil }
    let rest = text.dropFirst(prefix.count)
    if rest.isEmpty { return [] }
    return rest.split(separator: ",").compactMap { Self.fromExtensionBottleToken(String($0)) }
  }

  private var extensionBottleToken: String? {
    switch self {
    case .dynamicStreamControl: "dynamicStreamControl"
    case .richClipboard: "richClipboard"
    case .fileTransfer: "fileTransfer"
    case .windowSettled: "windowSettled"
    case .clipboard: "clipboard"
    case .stylusPressure: "stylusPressure"
    case .authApproval: "authApproval"
    case .processRecovery: "processRecovery"
    case .cursorShape: "cursorShape"
    case .fullDesktop: "fullDesktop"
    case .highFidelityAudio: "highFidelityAudio"
    case .launcher, .menuBar, .touchBar, .textInput, .unlock, .audio, .camera: nil
    }
  }

  private static func fromExtensionBottleToken(_ token: String) -> HostFeature? {
    switch token {
    case "dynamicStreamControl": .dynamicStreamControl
    case "richClipboard": .richClipboard
    case "fileTransfer": .fileTransfer
    case "windowSettled": .windowSettled
    case "clipboard": .clipboard
    case "stylusPressure": .stylusPressure
    case "authApproval": .authApproval
    case "processRecovery": .processRecovery
    case "cursorShape": .cursorShape
    case "fullDesktop": .fullDesktop
    case "highFidelityAudio": .highFidelityAudio
    default: nil
    }
  }
}

/// How a session takes part. Only one session operates the Mac at a time; the others watch the same display.
public enum SessionRole: Int, Codable, Hashable, Sendable {
  /// Operates the Mac, taking over from the session that did.
  case control
  /// Watches; pointer, keys, launches, presses and unlocking are ignored until it sends `takeControl`.
  case observe
}

/// A video codec a session may use, as `SessionOptions.videoCodecs` lists them and `sessionReady` names the one chosen.
public enum VideoCodec: Int, Codable, Hashable, Sendable {
  /// H.265 Main or Main 10.
  case hevc
  /// H.264 High, for hosts without an HEVC encoder.
  case h264
}

public enum AudioCodec: Int, Codable, Hashable, Sendable {
  case aacELD
  case opus
}

/// Which session operates the Mac, as one session sees it.
public enum Controller: Codable, Hashable, Sendable {
  case you
  /// Another device, by the name it paired with.
  case other(name: String)
  /// None does: the one that did left. Any session may `takeControl`.
  case nobody

  private enum CodingKeys: Int, CodingKey { case you, other, nobody }
  private enum OtherCodingKeys: Int, CodingKey { case name }
}

/// A client's choices for one session. The host always covers its own displays while a session runs.
public struct SessionOptions: Codable, Hashable, Sendable {
  /// The display the host makes for the phone.
  public var display: DisplaySize
  /// The bitrate the host aims for, in bits per second: it climbs there as fast as the network shows room, and never
  /// above.
  public var maxBitrate: Int
  /// The phone decodes 4:4:4 video in hardware, so the host may send it once the bitrate allows.
  public var fullChroma: Bool
  /// The phone's screen shows HDR, so the host sends HDR video: what the Mac shows brighter than white stays so.
  public var hdr: Bool
  /// The most frames a second the video may have; nil leaves it to the host, which sends up to 60.
  public var maxFPS: Int?
  /// The host sends only what the picture needs rather than all the bitrate allows: text stops getting sharper once it
  /// looks right, and a still screen gets one sharper pass rather than three.
  public var fitsContent: Bool
  /// Video codecs the phone decodes, most preferred first.
  public var videoCodecs: [VideoCodec]
  /// Audio codecs the phone decodes, most preferred first.
  public var audioCodecs: [AudioCodec]
  /// The host sends the Mac's sound. Off, it sends none, so a muted phone doesn't pay for sound it throws away.
  public var audio: Bool

  public init(
    display: DisplaySize,
    maxBitrate: Int,
    fullChroma: Bool,
    hdr: Bool,
    maxFPS: Int?,
    fitsContent: Bool,
    videoCodecs: [VideoCodec],
    audioCodecs: [AudioCodec],
    audio: Bool
  ) {
    self.display = display
    self.maxBitrate = maxBitrate
    self.fullChroma = fullChroma
    self.hdr = hdr
    self.maxFPS = maxFPS
    self.fitsContent = fitsContent
    self.videoCodecs = videoCodecs
    self.audioCodecs = audioCodecs
    self.audio = audio
  }

  enum CodingKeys: Int, CodingKey {
    case display, maxBitrate, fullChroma, hdr, maxFPS, fitsContent, videoCodecs, audioCodecs, audio
  }
}

/// A display in pixels. The host's displays are HiDPI, so half that in points.
public struct DisplaySize: Codable, Hashable, Sendable {
  public var width: Int
  public var height: Int

  public init(width: Int, height: Int) {
    self.width = width
    self.height = height
  }

  enum CodingKeys: Int, CodingKey {
    case width, height
  }
}

/// The video as the host encodes it now.
public struct StreamQuality: Codable, Hashable, Sendable {
  /// The encoder's target, in bits per second.
  public var bitrate: Int
  public var fps: Int
  /// 4:4:4, every pixel's own color, which keeps colored text sharp; otherwise 4:2:0.
  public var fullChroma: Bool
  /// The video's size as a fraction of the display's; the phone stretches it back.
  public var scale: Double
  /// HDR: 10-bit Display P3 with the HLG transfer function; otherwise 8-bit SDR.
  public var hdr: Bool

  public init(bitrate: Int, fps: Int, fullChroma: Bool, scale: Double, hdr: Bool) {
    self.bitrate = bitrate
    self.fps = fps
    self.fullChroma = fullChroma
    self.scale = scale
    self.hdr = hdr
  }

  enum CodingKeys: Int, CodingKey {
    case bitrate, fps, fullChroma, scale, hdr
  }
}

/// How video arrived over one reporting interval, as the phone sends it on `RelayChannel.report`: 24 bytes, `bytes`
/// as u64, `milliseconds` and `queueDelay` as u32, then `capacity` as u64, 0 when nil (`Host/Protocol/v1.md`, section 5.3).
public struct ReceiverReport: Hashable, Sendable {
  public var bytes: Int
  public var milliseconds: Int
  /// How much later than the quickest recent frame the quickest frame of the interval arrived, in milliseconds: the
  /// network's delay beyond the quickest it has been. A frame late on its own, held up by Wi-Fi or by the frame before
  /// it, is jitter that the next one makes up; a queue makes every frame late.
  public var queueDelay: Int
  /// The link's speed seen in the interval's largest frame, in bits per second: its bytes over the time they took to
  /// arrive once they had started. Nil without a frame large enough to tell.
  public var capacity: Int?

  public init(bytes: Int, milliseconds: Int, queueDelay: Int, capacity: Int?) {
    self.bytes = bytes
    self.milliseconds = milliseconds
    self.queueDelay = queueDelay
    self.capacity = capacity
  }

  /// Reads a report's payload, failing unless it is exactly the 24 bytes.
  public init(_ payload: Data) throws(WireError) {
    var reader = WireReader(payload, channel: .report)
    bytes = Int(clamping: try reader.unsigned(UInt64.self))
    milliseconds = Int(try reader.unsigned(UInt32.self))
    queueDelay = Int(try reader.unsigned(UInt32.self))
    let capacity = try reader.unsigned(UInt64.self)
    self.capacity = capacity == 0 ? nil : Int(clamping: capacity)
    try reader.finish()
  }

  public func encode() -> Data {
    var data = Data()
    data.appendBigEndian(UInt64(clamping: bytes))
    data.appendBigEndian(UInt32(clamping: milliseconds))
    data.appendBigEndian(UInt32(clamping: queueDelay))
    data.appendBigEndian(UInt64(clamping: capacity ?? 0))
    return data
  }
}
