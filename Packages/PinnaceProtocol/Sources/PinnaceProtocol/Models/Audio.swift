import Foundation

/// Audio quality / transport profile negotiated for high-fidelity streaming (`HostFeature.highFidelityAudio`).
public enum AudioProfile: Int, Codable, Hashable, Sendable {
  /// Backward-compatible v0.1.4 unframed AAC-ELD 48 kHz stereo at ~128 kbps.
  case legacyAACELD = 0
  /// Lossless 48 kHz stereo 16-bit Little-Endian PCM in 5 ms (240-frame) datagrams (1536 kbps payload).
  case pcmLossless = 1
  /// High-bitrate 48 kHz stereo Opus in 10 ms (480-frame) datagrams (default 192 kbps).
  case opusHigh = 2
  /// Bandwidth-conscious 48 kHz stereo Opus in 10 ms (480-frame) datagrams (default 128 kbps).
  case opusStandard = 3
  /// Host selects `pcmLossless` on direct LAN QUIC paths and `opusHigh` on WAN / relayed / TCP paths.
  case auto = 4
}

/// Wire payload codec identifier carried in `AudioStreamConfig` and the 24-byte `AudioPacket` header.
public enum AudioWireCodec: Int, Codable, Hashable, Sendable {
  case aacELD = 0
  case pcmInt16LE = 1
  case opus = 2
}

/// Audio delivery / buffering mode negotiated on `setAudioConfig` (`HostFeature.highFidelityAudio`).
public enum AudioDeliveryMode: Int, Codable, Hashable, Sendable {
  /// Ultra-low latency (~25 ms client buffer, QUIC datagrams).
  case lowLatency = 0
  /// Zero-loss quality-priority mode (dedicated reliable ordered QUIC audio stream, 20 ms PCM16 frames, 150–220 ms client buffer).
  case qualityPriority = 1
}

/// Concrete audio stream parameters active on the host after applying `ControlRequest.setAudioConfig`.
public struct AudioStreamConfig: Codable, Hashable, Sendable {
  /// Resolved active profile (`.auto` resolves to `.pcmLossless` or `.opusHigh`).
  public var profile: AudioProfile
  /// Wire codec used for subsequent `RelayChannel.audio` packets.
  public var codec: AudioWireCodec
  /// Canonical sample rate in Hz (always `48_000`).
  public var sampleRate: Int
  /// Canonical channel count (always `2`, stereo).
  public var channels: Int
  /// Nominal packet duration in milliseconds (`5` or `20` for `pcmInt16LE`, `10` for `opus` and `aacELD`).
  public var frameDurationMs: Int
  /// Target / effective payload bitrate in bits per second (`1_536_000` for `pcmInt16LE`).
  public var bitrate: Int
  /// Encoder priming / lookahead samples at `sampleRate` (`0` for `pcmInt16LE`, `~312` for `opus`, `~240` for `aacELD`).
  public var primingFrames: Int
  /// Monotonic stream generation incremented on each `setAudioConfig` transition to disambiguate in-flight packets.
  public var generation: UInt8
  /// Optional active delivery mode (`lowLatency` or `qualityPriority`); omitted (`nil`) for older clients.
  public var deliveryMode: AudioDeliveryMode?
  /// Optional active host speaker mute policy (`false` keeps Mac speakers audible alongside the client); omitted (`nil`) for older clients.
  public var muteHostAudio: Bool?
  /// Optional actual Core Audio tap source sample rate in Hz (e.g. `48_000` or `44_100`); omitted (`nil`) for older clients.
  public var captureSourceRate: Int?
  /// Optional diagnostic label describing the active host capture/transport path; omitted (`nil`) for older clients.
  public var capturePath: String?

  public init(
    profile: AudioProfile,
    codec: AudioWireCodec,
    sampleRate: Int,
    channels: Int,
    frameDurationMs: Int,
    bitrate: Int,
    primingFrames: Int,
    generation: UInt8,
    deliveryMode: AudioDeliveryMode? = nil,
    muteHostAudio: Bool? = nil,
    captureSourceRate: Int? = nil,
    capturePath: String? = nil
  ) {
    self.profile = profile
    self.codec = codec
    self.sampleRate = sampleRate
    self.channels = channels
    self.frameDurationMs = frameDurationMs
    self.bitrate = bitrate
    self.primingFrames = primingFrames
    self.generation = generation
    self.deliveryMode = deliveryMode
    self.muteHostAudio = muteHostAudio
    self.captureSourceRate = captureSourceRate
    self.capturePath = capturePath
  }

  enum CodingKeys: Int, CodingKey {
    case profile, codec, sampleRate, channels, frameDurationMs, bitrate, primingFrames, generation
    case deliveryMode, muteHostAudio, captureSourceRate, capturePath
  }
}
