import Foundation

/// Client → host control messages, the CBOR on `RelayChannel.control` (`Host/Protocol/v1.md`, section 5.1). Input events
/// and attachments aren't here: see `InputEvent` and `Blob`. Closing the relay connection ends the session.
public enum ControlRequest: Codable, Hashable, Sendable {
  /// Answers `pairingRequired`: the host shows a code to type, and answers `enterCode`. See `Pairing`.
  case requestCode(client: ClientInfo)
  /// The client's commitment to bit `round` of the code its person typed, after `enterCode` or `codeRejected`; round 0
  /// starts an attempt. See `Passkey`.
  case passkeyCommit(round: Int, commitment: Data)
  /// Opens the client's commitment for `round`, once the host committed to its own.
  case passkeyReveal(round: Int, nonce: Data)
  /// Answers `passwordRequired` with the host's login password, which the client keeps to unlock the host with. Sent
  /// only to a host the client knows, by the key it saved for it or from its account, or one whose commitments opened
  /// to the code typed on the client for every round in this connection. Answered with `hello`, or with
  /// `authenticationFailed`.
  case authenticate(password: String, client: ClientInfo)
  /// Asks a host that greeted with `hello` or `passwordRequired` to pair anyway, before `beginSession`: the client
  /// doesn't know the host's key yet, as after the host's identity changed, so it can't tell the host from a device
  /// posing as it. Answered with `pairingRequired`, or `authenticationFailed(.pairingClosed)`.
  case requestPairing
  /// Asks for a small picture of the host's screen as it is now, answered with a `preview` blob. Heard once the client
  /// is let in, with or without a session, so a client can show its hosts' screens in its list.
  case fetchPreview
  /// Starts the session. Every session shows the same display, made at the size of the first one's client; `role` says
  /// whether this one operates the host or watches.
  case beginSession(options: SessionOptions, role: SessionRole)
  /// Makes this session the one that operates the host, the one that did watching from then on. Every session is told
  /// with `controller`.
  case takeControl
  /// Resizes the display, for example when the device turns; only the operating session's is heard. Every session is
  /// sent `display`.
  case resizeDisplay(DisplaySize)
  /// Asks for a keyframe, after the client could not decode the stream.
  case requestKeyframe
  /// Changes `SessionOptions.maxBitrate` while the session runs.
  case setMaxBitrate(bitrate: Int)
  /// Changes `SessionOptions.fitsContent` while the session runs.
  case setFitsContent(fits: Bool)
  /// Types `text` with the modifiers held, as if each character were typed on the host's keyboard.
  case text(String)
  /// Takes keyboard focus out of the text input it is in, as the client puts its keyboard away. The host tells where
  /// focus went with `textInputFocus`, as for any move.
  case leaveTextInput
  /// Asks for the frontmost app's menu bar; the host answers with `menuBar` and pushes it again whenever another app
  /// comes forward.
  case fetchMenuBar
  /// Asks for the items of top-level menu `index`, answered with `menu`.
  case fetchMenu(pid: Int32, index: Int)
  /// Chooses the item at `path` (see `MenuItem`) as if clicked.
  case pressMenuItem(pid: Int32, path: [Int])
  /// Asks for the frontmost app's Touch Bar, answered with `touchBar`; the host pushes it again whenever another app
  /// comes forward.
  case fetchTouchBar
  /// Presses the Touch Bar item at `path`: an index into the top-level items, then into each one's children. Answered
  /// with the Touch Bar as it is afterwards, or `touchBarFailed`.
  case pressTouchBarItem(pid: Int32, path: [Int])
  /// Asks for the launcher, answered with `launcher`, then a blob for every app icon whose path is not in
  /// `cachedIcons`, and a blob for every window.
  case fetchLauncher(cachedIcons: [String])
  /// Opens the app at `path` and puts its window full screen on the session's display. Answered with `launched` once
  /// it is there, or `launchFailed`.
  case openApp(path: String)
  /// Brings window `id` to the session's display and puts it full screen, like `openApp`.
  case showWindow(id: UInt32, pid: Int32)
  /// Closes window `id` as its close button does. Answered with `launcher` once it closed, or `closeFailed`.
  case closeWindow(id: UInt32, pid: Int32)
  /// Unlocks the host's screen with its login password, typed into the lock screen once the host checked it. Answered
  /// with `screenUnlocked`, or `unlockFailed`.
  case unlock(password: String)
  /// Changes `SessionOptions.audio` while the session runs, as the client mutes the host or stops showing the session.
  case setAudio(on: Bool)
  /// The client isn't sending what `captureWanted` asks for.
  case captureFailed(reason: CaptureFailure)
  /// Asks for the menu of the Dock tile of the app at `path`, a `LauncherApp`'s, as a right-click opens it. Answered
  /// with `dockMenu`, or `menuFailed`.
  case fetchDockMenu(path: String)
  /// Chooses the item at index path `item` of that menu (see `MenuItem`) as if clicked. Answered only when it fails,
  /// with `menuFailed`; a window it brings forward comes to the session's display as with `awaitingWindow`.
  case pressDockMenuItem(path: String, item: [Int])
  /// Sets the continuous value of the Touch Bar slider at `path`.
  case setTouchBarValue(pid: Int32, path: [Int], value: Double)
  /// Opts this connection in to `windowSettled` responses once `sessionReady` has been sent. Connections that never send
  /// this request (such as older clients) never receive `windowSettled`.
  case subscribeWindowSettled
  /// Opts this connection in to `clipboard` notifications when the host pasteboard's text changes. Connections that
  /// never send this request (such as older clients) never receive unsolicited `clipboard` messages.
  case subscribeClipboard
  /// Asks for the host pasteboard's current text, answered with `clipboard(text:)`.
  case fetchClipboard
  /// Writes `text` to the host's general pasteboard.
  case setClipboard(text: String)
  /// Dynamically caps the encoder frame rate (1–60 fps, e.g. 1–2 fps in PiP) while the session runs.
  case setMaxFPS(fps: Int)
  /// Dynamically scales the encoded video dimensions (0.25–1.0) without resizing the virtual display.
  case setScale(scale: Double)
  /// Opts this connection in to `clipboardImage` notifications when the host pasteboard image changes.
  case subscribeClipboardImage
  /// Asks for the host pasteboard's current image, answered with `clipboardImage(image:)` and `Blob.clipboardImage`.
  case fetchClipboardImage
  /// Announces an incoming clipboard image whose payload arrives immediately after as `Blob.clipboardImage`.
  case setClipboardImage(image: ClipboardImageInfo)
  /// Begins a chunked file upload from the client to the host (`~/Downloads/Veil/`).
  case fileTransferStart(file: FileTransferInfo)
  /// Finalizes an uploaded file once all chunks have been sent, optionally carrying its lowercase hex SHA-256.
  case fileTransferFinish(id: String, sha256: String?)
  /// Cancels an active file upload or download transfer by ID.
  case fileTransferCancel(id: String)
  /// Asks for the list of files currently available on the host (from pasteboard or Finder selection).
  case fetchHostFiles
  /// Requests the host to stream the offered file `id` to the client in `Blob.fileChunk` frames.
  case requestHostFile(id: String)
  /// Opts this connection in to `hostFiles` updates when the host pasteboard changes to contain files.
  case subscribeHostFiles
  /// Asks the host to send `ControlResponse.hostFeatures` announcing all supported features (including extensions).
  case fetchHostFeatures
  /// Opts this connection in to `authPromptDetected` / `authPromptDismissed` notifications.
  case subscribeAuthPrompts
  /// Responds to an active macOS authentication prompt after Face ID verification on the client.
  case authPromptRespond(id: String, approved: Bool, password: String?)
  /// Requests an allowlisted restart of a managed service (`orca` or `pinnaceHostSelf`).
  case restartManagedService(service: ManagedServiceKind)
  /// Opts this connection in to real-time `cursorShape` updates when the host system cursor changes.
  case subscribeCursorShape
  /// Switches the session between single-app virtual-stage mode and full macOS desktop mode, optionally specifying target pixel size.
  case setDesktopMode(mode: DesktopMode, display: DisplaySize?)
  /// Selects the high-fidelity audio profile (`pcmLossless`, `opusHigh`, `opusStandard`, `auto`, or `legacyAACELD`),
  /// optional target bitrate override (`bps`) for Opus modes, optional delivery mode (`lowLatency` or
  /// `qualityPriority`), and optional Mac speaker mute policy (`muteHostAudio`).
  case setAudioConfig(
    profile: AudioProfile,
    bitrate: Int?,
    deliveryMode: AudioDeliveryMode? = nil,
    muteHostAudio: Bool? = nil
  )

  /// A message's key is its case's position, and a field's its position in the case, so new ones go at the end.
  private enum CodingKeys: Int, CodingKey {
    case requestCode, passkeyCommit, passkeyReveal, authenticate, requestPairing, fetchPreview, beginSession, takeControl
    case resizeDisplay, requestKeyframe, setMaxBitrate, setFitsContent, text, leaveTextInput, fetchMenuBar, fetchMenu
    case pressMenuItem, fetchTouchBar, pressTouchBarItem, fetchLauncher, openApp, showWindow, closeWindow, unlock
    case setAudio, captureFailed, fetchDockMenu, pressDockMenuItem, setTouchBarValue, subscribeWindowSettled
    case subscribeClipboard, fetchClipboard, setClipboard
    case setMaxFPS, setScale, subscribeClipboardImage, fetchClipboardImage, setClipboardImage
    case fileTransferStart, fileTransferFinish, fileTransferCancel, fetchHostFiles, requestHostFile, subscribeHostFiles
    case fetchHostFeatures
    case subscribeAuthPrompts, authPromptRespond, restartManagedService, subscribeCursorShape
    case setDesktopMode = 49
    // Keys 50, 51 are reserved.
    case setAudioConfig = 52
  }
  private enum RequestCodeCodingKeys: Int, CodingKey { case client }
  private enum PasskeyCommitCodingKeys: Int, CodingKey { case round, commitment }
  private enum PasskeyRevealCodingKeys: Int, CodingKey { case round, nonce }
  private enum AuthenticateCodingKeys: Int, CodingKey { case password, client }
  private enum BeginSessionCodingKeys: Int, CodingKey { case options, role }
  private enum ResizeDisplayCodingKeys: Int, CodingKey { case _0 }
  private enum SetMaxBitrateCodingKeys: Int, CodingKey { case bitrate }
  private enum SetFitsContentCodingKeys: Int, CodingKey { case fits }
  private enum TextCodingKeys: Int, CodingKey { case _0 }
  private enum FetchMenuCodingKeys: Int, CodingKey { case pid, index }
  private enum PressMenuItemCodingKeys: Int, CodingKey { case pid, path }
  private enum PressTouchBarItemCodingKeys: Int, CodingKey { case pid, path }
  private enum FetchLauncherCodingKeys: Int, CodingKey { case cachedIcons }
  private enum OpenAppCodingKeys: Int, CodingKey { case path }
  private enum ShowWindowCodingKeys: Int, CodingKey { case id, pid }
  private enum CloseWindowCodingKeys: Int, CodingKey { case id, pid }
  private enum UnlockCodingKeys: Int, CodingKey { case password }
  private enum SetAudioCodingKeys: Int, CodingKey { case on }
  private enum CaptureFailedCodingKeys: Int, CodingKey { case reason }
  private enum FetchDockMenuCodingKeys: Int, CodingKey { case path }
  private enum PressDockMenuItemCodingKeys: Int, CodingKey { case path, item }
  private enum SetTouchBarValueCodingKeys: Int, CodingKey { case pid, path, value }
  private enum SetClipboardCodingKeys: Int, CodingKey { case text }
  private enum SetMaxFPSCodingKeys: Int, CodingKey { case fps }
  private enum SetScaleCodingKeys: Int, CodingKey { case scale }
  private enum SetClipboardImageCodingKeys: Int, CodingKey { case image }
  private enum FileTransferStartCodingKeys: Int, CodingKey { case file }
  private enum FileTransferFinishCodingKeys: Int, CodingKey { case id, sha256 }
  private enum FileTransferCancelCodingKeys: Int, CodingKey { case id }
  private enum RequestHostFileCodingKeys: Int, CodingKey { case id }
  private enum AuthPromptRespondCodingKeys: Int, CodingKey { case id, approved, password }
  private enum RestartManagedServiceCodingKeys: Int, CodingKey { case service }
  private enum SetDesktopModeCodingKeys: Int, CodingKey { case mode, display }
  private enum SetAudioConfigCodingKeys: Int, CodingKey { case profile, bitrate, deliveryMode, muteHostAudio }

  /// The phases this request may be sent in. A request outside them is a protocol violation.
  public var phases: Set<RelayPhase> {
    switch self {
    case .requestCode, .passkeyCommit, .passkeyReveal, .authenticate: [.admission]
    case .requestPairing: [.admission, .admitted]
    case .beginSession: [.admitted]
    case .fetchPreview: [.admitted, .session]
    case .takeControl, .resizeDisplay, .requestKeyframe, .setMaxBitrate, .setFitsContent, .text, .leaveTextInput,
      .fetchMenuBar, .fetchMenu, .pressMenuItem, .fetchTouchBar, .pressTouchBarItem, .setTouchBarValue, .fetchLauncher,
      .openApp, .showWindow, .closeWindow, .unlock, .setAudio, .captureFailed,
      .fetchDockMenu, .pressDockMenuItem, .subscribeWindowSettled,
      .subscribeClipboard, .fetchClipboard, .setClipboard,
      .setMaxFPS, .setScale, .subscribeClipboardImage, .fetchClipboardImage, .setClipboardImage,
      .fileTransferStart, .fileTransferFinish, .fileTransferCancel, .fetchHostFiles, .requestHostFile, .subscribeHostFiles,
      .fetchHostFeatures,
      .subscribeAuthPrompts, .authPromptRespond, .restartManagedService, .subscribeCursorShape,
      .setDesktopMode, .setAudioConfig: [.session]
    }
  }
}

/// The phases of a relay connection, in order (`Host/Protocol/v1.md`, section 6).
public enum RelayPhase: Sendable, Hashable {
  /// From the preambles until `hello`.
  case admission
  /// After `hello`, until `beginSession`.
  case admitted
  /// After `beginSession`, until `sessionReady`.
  case starting
  /// After `sessionReady`.
  case session
}
