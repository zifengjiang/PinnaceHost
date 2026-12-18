import Foundation

/// Metadata describing an image on the pasteboard whose raw PNG/JPEG bytes ride on `Blob.clipboardImage`.
public struct ClipboardImageInfo: Codable, Hashable, Sendable {
  public var id: String
  public var mime: String
  public var size: UInt32
  public var width: UInt32?
  public var height: UInt32?

  public init(id: String, mime: String, size: UInt32, width: UInt32? = nil, height: UInt32? = nil) {
    self.id = id
    self.mime = mime
    self.size = size
    self.width = width
    self.height = height
  }

  enum CodingKeys: Int, CodingKey {
    case id, mime, size, width, height
  }
}

/// Metadata describing a file being offered or transferred in chunks via `Blob.fileChunk`.
public struct FileTransferInfo: Codable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var size: UInt64
  public var mime: String?
  public var sha256: String?
  public var chunkSize: UInt32

  public init(
    id: String,
    name: String,
    size: UInt64,
    mime: String? = nil,
    sha256: String? = nil,
    chunkSize: UInt32 = UInt32(Relay.defaultFileChunkSize)
  ) {
    self.id = id
    self.name = name
    self.size = size
    self.mime = mime
    self.sha256 = sha256
    self.chunkSize = chunkSize
  }

  enum CodingKeys: Int, CodingKey {
    case id, name, size, mime, sha256, chunkSize
  }
}

/// Validation helpers for transfer identifiers shared between control metadata and `Blob` keys.
public enum TransferID {
  public static let maxLength = 64

  /// Returns whether `value` is 1...64 ASCII bytes consisting strictly of `[A-Za-z0-9_-]`.
  public static func isValid(_ value: String) -> Bool {
    let utf8 = value.utf8
    guard (1...maxLength).contains(utf8.count) else { return false }
    return utf8.allSatisfy { byte in
      (0x30...0x39).contains(byte)
        || (0x41...0x5A).contains(byte)
        || (0x61...0x7A).contains(byte)
        || byte == 0x2D
        || byte == 0x5F
    }
  }
}
