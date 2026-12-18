import Foundation

/// Strictly allowlisted services that the host may restart on a controller's request.
public enum ManagedServiceKind: Int, Codable, Hashable, Sendable {
  case orca = 0
  case pinnaceHostSelf = 1
}
