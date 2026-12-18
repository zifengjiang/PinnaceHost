import Foundation

/// Host → client control messages, the CBOR on `RelayChannel.control` (`Host/Protocol/v1.md`, section 5.2). Pictures of
/// the Mac, such as the preview and app icons, arrive as `Blob`s instead.
public enum ControlResponse: Codable, Hashable, Sendable {
  /// Sent when a client the host approved connects, or once its password let it in. Nothing else comes before it but
  /// pairing and the password.
  case hello(host: HostInfo)
  /// Sent instead of `hello` to a client whose key the host doesn't know, neither from the same iCloud account nor
  /// from an earlier pairing, and in answer to `requestPairing`, while the host's pairing window is open; answered
  /// with `requestCode` (see `Pairing`). With the window closed the host sends
  /// `authenticationFailed(.pairingClosed)` instead and closes the connection, as it does if the window closes before
  /// the pairing ends. The host ignores every request but the next step of pairing until it sends `hello`.
  case pairingRequired
  /// Asks for the login password of `user`, the Mac's: sent instead of `hello` to a phone on the Mac's iCloud account
  /// that hasn't given it yet, and after the last `passkeyReveal` of a code that passed. Answered with `authenticate`;
  /// a phone that can't tell this Mac from a device posing as it answers `requestPairing` instead.
  case passwordRequired(user: MacUser)
  /// The password `authenticate` gave was wrong; the Mac waits for another, as the login window does, and makes a
  /// phone that keeps getting it wrong wait longer before checking the next.
  case passwordRejected
  /// The Mac shows a code for the phone's person to type; answered with `passkeyCommit` for round 0.
  case enterCode
  /// The Mac's commitment to bit `round` of the code it shows. See `Passkey`.
  case passkeyCommit(round: Int, commitment: Data)
  /// Opens the Mac's commitment for `round`, once the phone's opened to the Mac's bit.
  case passkeyReveal(round: Int, nonce: Data)
  /// The attempt that began with `passkeyCommit` for round 0 didn't pass; the phone may start another.
  case codeRejected(reason: CodeRejection)
  /// Pairing didn't let the client in; the connection closes after it.
  case authenticationFailed(reason: AuthenticationFailure)
  /// Sent once the session's display exists and its media is about to start, with the codecs the host chose.
  case sessionReady(display: DisplaySize, videoCodec: VideoCodec, audioCodec: AudioCodec)
  /// Which session operates the Mac: sent right after `sessionReady`, and to every session whenever it changes.
  /// `showsWindow` says whether the display shows a window, for a session that just came to operate the Mac.
  case controller(Controller, showsWindow: Bool)
  /// Sent if the host cannot start the session, for example without the Screen Recording permission.
  case sessionFailed(message: String)
  /// The display after the operating session's `resizeDisplay`, sent to every session.
  case display(DisplaySize)
  /// What the video is sent as now; it changes as the bitrate follows the network.
  case quality(StreamQuality)
  /// The frontmost app's menu bar, sent on `fetchMenuBar` and whenever the frontmost app changes.
  case menuBar(MenuBar)
  /// The items of one top-level menu, answering `fetchMenu`.
  case menu(pid: Int32, index: Int, items: [MenuItem])
  /// A menu request could not be served, for example without the Accessibility permission.
  case menuFailed(message: String)
  /// The launcher's windows and apps, answering `fetchLauncher`.
  case launcher(contents: LauncherContents)
  /// The window `openApp` or `showWindow` asked for is full screen on the phone's display, its animation over.
  case launched
  /// `openApp` or `showWindow` could not be done.
  case launchFailed(message: String)
  /// The app will open a window to take the phone's display, answered like `showWindow` with `launched` or
  /// `launchFailed`, or with `noWindowOpened` when none comes in time.
  case awaitingWindow(appName: String)
  /// The app `awaitingWindow` announced opened no new window in time, or focus went back to the phone's window.
  case noWindowOpened
  /// The window on the phone's display closed, or its app quit, and the display shows nothing.
  case windowClosed
  /// `closeWindow` could not be done, or the window is still open, as when its app asks whether to save it.
  case closeFailed(message: String)
  /// App `pid`'s Touch Bar, empty when it has none or it can't be read. Its tab previews arrive as blobs.
  case touchBar(pid: Int32, items: [TouchBarItem])
  /// A Touch Bar press could not be done.
  case touchBarFailed(message: String)
  /// Focus moved into a text input on the phone's display, or out of one with no state; also sent when another app
  /// comes forward.
  case textInputFocus(state: TextInputState?)
  /// The insertion point of the focused input moved, as typing or a click moves it.
  case textInputMoved(state: TextInputState)
  /// The Mac's screen is locked, and `user`'s password unlocks it: sent right after `sessionReady` if it is, and
  /// whenever it locks.
  case screenLocked(user: MacUser)
  /// The Mac's screen unlocked, at the Mac or answering `unlock`.
  case screenUnlocked
  /// `unlock` didn't unlock the screen.
  case unlockFailed(reason: UnlockFailure)
  /// What the host wants from the phone's camera now, nil when nothing; sent again whenever it changes. The phone
  /// answers with `captureState`, or `captureFailed`, and sends its camera's pictures on `video` meanwhile.
  case captureWanted(camera: CameraWant?)
  /// The host couldn't decode the camera's pictures and waits for a keyframe.
  case requestCameraKeyframe
  /// The menu of the Dock tile of the app at `path`, as a right-click opens it, answering `fetchDockMenu`.
  case dockMenu(path: String, items: [MenuItem])
  /// Target window `id` (`CGWindowID`) settled on the session's display at `width` by `height` physical pixels; sent
  /// only to connections that sent `subscribeWindowSettled`.
  case windowSettled(id: UInt32, width: UInt32, height: UInt32)
  /// Current text of the host pasteboard (nil when none), answering `fetchClipboard` and pushed on change to
  /// connections that sent `subscribeClipboard`.
  case clipboard(text: String?)
  /// Current image metadata of the host pasteboard (nil when none), followed by `Blob.clipboardImage` when non-nil.
  case clipboardImage(image: ClipboardImageInfo?)
  /// Acknowledges `fileTransferStart` from a client, indicating acceptance or refusal reason.
  case fileTransferAck(id: String, accepted: Bool, reason: String?)
  /// Reports streaming progress for an active file transfer.
  case fileTransferProgress(id: String, bytesTransferred: UInt64)
  /// Reports completion of a file transfer (`savedPath` non-nil on client→host upload; `sha256` hex digest).
  case fileTransferCompleted(id: String, savedPath: String?, sha256: String?)
  /// Reports failure or cancellation of a file transfer.
  case fileTransferFailed(id: String, reason: String)
  /// Lists files currently offered by the host (from pasteboard or Finder selection).
  case hostFiles(files: [FileTransferInfo])
  /// Begins a host→client file download whose chunks follow as `Blob.fileChunk`.
  case fileTransferStart(file: FileTransferInfo)
  /// Announces all supported `HostFeature` values (including extended features) on demand or after opt-in probe.
  case hostFeatures(features: [HostFeature])
  /// Pushed to subscribed sessions when a macOS authentication dialog is detected.
  case authPromptDetected(prompt: AuthPromptInfo)
  /// Pushed to subscribed sessions when a previously detected authentication dialog closes.
  case authPromptDismissed(id: String)
  /// Reports the outcome of handling an `authPromptRespond` request.
  case authPromptResult(id: String, ok: Bool, reason: String?)
  /// Reports whether a whitelisted `restartManagedService` request succeeded.
  case managedServiceRestarted(service: ManagedServiceKind, ok: Bool, message: String?)
  /// Pushed to subscribed sessions when the host system cursor shape changes.
  case cursorShape(shape: CursorShape)
  /// Confirms or announces the active desktop presentation mode and effective display pixel size.
  case desktopMode(mode: DesktopMode, display: DisplaySize)
  /// Confirms the concrete audio stream parameters applied in response to `setAudioConfig`.
  case audioConfigApplied(config: AudioStreamConfig)

  /// A message's key is its case's position, and a field's its position in the case, so new ones go at the end.
  private enum CodingKeys: Int, CodingKey {
    case hello, pairingRequired, passwordRequired, passwordRejected, enterCode, passkeyCommit, passkeyReveal, codeRejected
    case authenticationFailed, sessionReady, controller, sessionFailed, display, quality, menuBar, menu, menuFailed
    case launcher, launched, launchFailed, awaitingWindow, noWindowOpened, windowClosed, closeFailed, touchBar
    case touchBarFailed, textInputFocus, textInputMoved, screenLocked, screenUnlocked, unlockFailed
    case captureWanted, requestCameraKeyframe, dockMenu, windowSettled, clipboard
    case clipboardImage, fileTransferAck, fileTransferProgress, fileTransferCompleted, fileTransferFailed
    case hostFiles, fileTransferStart, hostFeatures
    case authPromptDetected, authPromptDismissed, authPromptResult, managedServiceRestarted, cursorShape
    case desktopMode = 49
    // Keys 50, 51 are reserved.
    case audioConfigApplied = 52
  }
  private enum HelloCodingKeys: Int, CodingKey { case host }
  private enum PasswordRequiredCodingKeys: Int, CodingKey { case user }
  private enum PasskeyCommitCodingKeys: Int, CodingKey { case round, commitment }
  private enum PasskeyRevealCodingKeys: Int, CodingKey { case round, nonce }
  private enum CodeRejectedCodingKeys: Int, CodingKey { case reason }
  private enum AuthenticationFailedCodingKeys: Int, CodingKey { case reason }
  private enum SessionReadyCodingKeys: Int, CodingKey { case display, videoCodec, audioCodec }
  private enum ControllerCodingKeys: Int, CodingKey { case _0, showsWindow }
  private enum SessionFailedCodingKeys: Int, CodingKey { case message }
  private enum DisplayCodingKeys: Int, CodingKey { case _0 }
  private enum QualityCodingKeys: Int, CodingKey { case _0 }
  private enum MenuBarCodingKeys: Int, CodingKey { case _0 }
  private enum MenuCodingKeys: Int, CodingKey { case pid, index, items }
  private enum MenuFailedCodingKeys: Int, CodingKey { case message }
  private enum LauncherCodingKeys: Int, CodingKey { case contents }
  private enum LaunchFailedCodingKeys: Int, CodingKey { case message }
  private enum AwaitingWindowCodingKeys: Int, CodingKey { case appName }
  private enum CloseFailedCodingKeys: Int, CodingKey { case message }
  private enum TouchBarCodingKeys: Int, CodingKey { case pid, items }
  private enum TouchBarFailedCodingKeys: Int, CodingKey { case message }
  private enum TextInputFocusCodingKeys: Int, CodingKey { case state }
  private enum TextInputMovedCodingKeys: Int, CodingKey { case state }
  private enum ScreenLockedCodingKeys: Int, CodingKey { case user }
  private enum UnlockFailedCodingKeys: Int, CodingKey { case reason }
  private enum CaptureWantedCodingKeys: Int, CodingKey { case camera }
  private enum DockMenuCodingKeys: Int, CodingKey { case path, items }
  private enum WindowSettledCodingKeys: Int, CodingKey { case id, width, height }
  private enum ClipboardCodingKeys: Int, CodingKey { case text }
  private enum ClipboardImageCodingKeys: Int, CodingKey { case image }
  private enum FileTransferAckCodingKeys: Int, CodingKey { case id, accepted, reason }
  private enum FileTransferProgressCodingKeys: Int, CodingKey { case id, bytesTransferred }
  private enum FileTransferCompletedCodingKeys: Int, CodingKey { case id, savedPath, sha256 }
  private enum FileTransferFailedCodingKeys: Int, CodingKey { case id, reason }
  private enum HostFilesCodingKeys: Int, CodingKey { case files }
  private enum FileTransferStartCodingKeys: Int, CodingKey { case file }
  private enum HostFeaturesCodingKeys: Int, CodingKey { case features }
  private enum AuthPromptDetectedCodingKeys: Int, CodingKey { case prompt }
  private enum AuthPromptDismissedCodingKeys: Int, CodingKey { case id }
  private enum AuthPromptResultCodingKeys: Int, CodingKey { case id, ok, reason }
  private enum ManagedServiceRestartedCodingKeys: Int, CodingKey { case service, ok, message }
  private enum CursorShapeCodingKeys: Int, CodingKey { case shape }
  private enum DesktopModeCodingKeys: Int, CodingKey { case mode, display }
  private enum AudioConfigAppliedCodingKeys: Int, CodingKey { case config }
}

public enum AuthenticationFailure: Int, Codable, Hashable, Sendable {
  case wrongPassword
  /// The code passed too late, after the window or its attempt ended, or the phone is no longer on the Mac's iCloud
  /// account.
  case denied
  /// The host isn't taking pairings or passwords for now, after too many wrong ones, the last of which may be the one
  /// just given, or the window's codes ran out (`Pairing.CodeSchedule.maxFailures`); the window is closed then.
  case tooManyAttempts
  /// The host doesn't know the client and its pairing window is closed: someone has to open it at the Mac first.
  /// Sent instead of `pairingRequired`, before anything else; nothing was shown at the Mac and no password checked.
  case pairingClosed
}

/// Whose login password `ControlResponse.passwordRequired` asks for, as the phone shows it.
public struct MacUser: Codable, Hashable, Sendable {
  /// The full name, else the account name.
  public var name: String
  /// The account picture as a small JPEG, if it has one.
  public var picture: Data?
  /// The Mac's name, as `HostInfo.computerName`, so the phone can say whose password it asks for before
  /// `hello`.
  public var computerName: String

  public init(name: String, picture: Data?, computerName: String) {
    self.name = name
    self.picture = picture
    self.computerName = computerName
  }

  enum CodingKeys: Int, CodingKey {
    case name, picture, computerName
  }
}

/// Why the Mac didn't take a typed code; the phone may try again with the code the Mac shows now.
public enum CodeRejection: Int, Codable, Hashable, Sendable {
  /// A bit didn't match: the code was mistyped, or had already changed. The Mac shows a new one.
  case wrong
  /// Another attempt is running, or the last one began less than a second ago. Nothing was used up.
  case tooSoon
}

/// Why `ControlRequest.unlock` left the Mac locked.
public enum UnlockFailure: Int, Codable, Hashable, Sendable {
  /// The password isn't the Mac's login password; nothing was typed.
  case wrongPassword
  /// Too many wrong passwords from this phone: this one wasn't checked, and the phone has to wait before the next.
  case tooManyAttempts
}
