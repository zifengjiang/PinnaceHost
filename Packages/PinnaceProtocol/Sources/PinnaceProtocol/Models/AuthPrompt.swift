import Foundation

/// The kind of macOS authentication prompt detected by the host.
public enum AuthPromptKind: Int, Codable, Hashable, Sendable {
  case touchID = 0
  case password = 1
  case safariPasswords = 2
  case sudo = 3
}

/// Metadata describing an active macOS authentication dialog detected on the host.
public struct AuthPromptInfo: Codable, Hashable, Sendable {
  public var id: String
  public var kind: AuthPromptKind
  public var appName: String
  public var bundleID: String?
  public var reason: String?

  public init(
    id: String,
    kind: AuthPromptKind,
    appName: String,
    bundleID: String? = nil,
    reason: String? = nil
  ) {
    self.id = id
    self.kind = kind
    self.appName = appName
    self.bundleID = bundleID
    self.reason = reason
  }

  enum CodingKeys: Int, CodingKey {
    case id, kind, appName, bundleID, reason
  }
}
