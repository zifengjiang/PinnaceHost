import Foundation

public enum Relay {
  public static let defaultPort: UInt16 = 5988
  /// The version this package speaks, as `Host/Protocol/v1.md` section 3 numbers it.
  public static let protocolVersion: UInt8 = 1
  /// The ALPN every TLS connection offers.
  public static let alpn = "pinnace/1"
  /// The first four bytes each end sends on a connection: "BN", the version, and no flags.
  public static let preamble = Data([0x42, 0x4E, protocolVersion, 0])
  /// The bottle a host sends after its preamble; see `RelayChannel.bottle`.
  public static let bottleText = "BN · fair winds — Bitnil"
  /// The longest video packet or blob. A 4:4:4 keyframe of a large display at a LAN bitrate runs to a few megabytes.
  public static let maxFrameSize = 16 << 20
  /// The longest blob payload an admitted client may send (clipboard images and file chunks).
  public static let clientBlobLimit = 8 << 20
  /// The longest individual file chunk a peer may send in a `fileChunk` blob.
  public static let maxFileChunkSize = 1 << 20
  /// The default chunk size used when streaming files from host to client.
  public static let defaultFileChunkSize = 256 << 10
  /// The maximum total file size accepted for a single file transfer (512 MiB).
  public static let maxFileTransferSize: UInt64 = 512 << 20
  /// The opt-in `RelayChannel.bottle` probe a fork-aware client sends to discover extended `HostFeature`s
  /// without changing `ControlResponse.hello` for older official clients.
  public static let extensionProbeText = "veil-ext/1"
  /// How long the parts of a video packet are on a stream, where a frame holds up every other until its last byte:
  /// about a TLS record, so sound and replies wait behind a few milliseconds of video at most.
  public static let videoPartSize = 16 << 10
  /// The longest control payload a client sends before the host let it in: a name, a commitment, a password.
  public static let admissionControlLimit = 4 << 10
  /// The longest control payload a client sends once let in: typed text, the launcher's cached icons.
  public static let clientControlLimit = 256 << 10
  public static let headerSize = 5
  /// How long a host waits for the phone to be let in, and for a refusal to go out.
  public static let admissionTimeout: TimeInterval = 300
  public static let closingTimeout: TimeInterval = 5
  /// How many connections a host keeps that it hasn't let in, in all and from one address; the oldest makes room.
  public static let maxUnadmitted = 32
  public static let maxUnadmittedPerSource = 4
  /// Set on a frame's channel byte when its payload is raw deflate. The length counts the bytes on the wire.
  public static let deflateFlag: UInt8 = 0x80
  /// A control payload this long or longer is deflated when that makes it smaller.
  public static let deflateThreshold = 256

  /// How Pinnace Host advertises itself on the local network, only while its pairing window is open: a phone that
  /// saved it connects by address, so only one about to pair needs to find it. Its TXT record carries `txtKey` and
  /// `txtHost`.
  public static let bonjourType = "_pinnace._tcp"
  /// The host's key, as `DeviceIdentity.key`. Anyone on the network can advertise any key, so a phone takes it only as
  /// a hint of which Mac is which, never as a reason to trust one: only the Mac's own screen tells it the key, through
  /// `Pairing`.
  public static let txtKey = "key"
  /// The host's local name, such as `studio.local`, to save as its address.
  public static let txtHost = "host"
}
