import Darwin
import Foundation
import os

private let mediaLog = Logger.host("MediaPause")

/// Sends a pause-only command to the system media playback controller.
public protocol MediaPlaybackPausing: Sendable {
  /// Requests media pause without ever toggling playback or launching idle media players.
  @discardableResult
  func pauseOnly() -> Bool
}

/// Pause-only `MediaRemote.framework` integration verified on macOS 27.4 (`26D5036g`) for ad-hoc signed non-Apple apps.
///
/// Deliberately sends ONLY `kMRPause` (`1`), never `kMRPlay` (`0`), `kMRTogglePlayPause` (`2`), or `NX_KEYTYPE_PLAY`,
/// because `MRMediaRemoteGetNowPlaying*` queries are redacted for non-`com.apple.` binaries on macOS 27.4 while
/// `MRMediaRemoteSendCommand(1, nil)` pauses active NowPlaying players and is a silent no-op when idle or already paused.
public final class SystemMediaRemotePauser: MediaPlaybackPausing, @unchecked Sendable {
  private static let frameworkPath = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
  private static let kMRPause: UInt32 = 1

  private typealias SendCommandFn = @convention(c) (UInt32, CFDictionary?) -> Bool

  private let sendCommand: SendCommandFn?

  public init() {
    guard let handle = dlopen(Self.frameworkPath, RTLD_NOW),
          let symbol = dlsym(handle, "MRMediaRemoteSendCommand")
    else {
      mediaLog.error("MediaRemote.framework or MRMediaRemoteSendCommand unavailable")
      self.sendCommand = nil
      return
    }
    self.sendCommand = unsafeBitCast(symbol, to: SendCommandFn.self)
  }

  @discardableResult
  public func pauseOnly() -> Bool {
    guard let sendCommand else {
      mediaLog.warning("Skipping media pause: MRMediaRemoteSendCommand unavailable")
      return false
    }
    let ok = sendCommand(Self.kMRPause, nil)
    mediaLog.notice("Dispatched MediaRemote kMRPause (accepted=\(ok))")
    return ok
  }
}
