//! Section 5: control messages, CBOR on the control channel. A message is a map with one entry, from its case's index to
//! the case's fields, each keyed by its index. Indices follow declaration order, so reordering a field or a case changes
//! the wire format. A message without fields is an empty struct variant, which keeps its `{index: {}}` shape.

use serde::{Deserialize, Serialize};

use crate::cbor;
use crate::wire::{Channel, Error, REPORT_LEN};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Request {
    RequestCode {
        client: ClientInfo,
    },
    PasskeyCommit {
        round: u8,
        #[serde(with = "cbor::bytes")]
        commitment: Vec<u8>,
    },
    PasskeyReveal {
        round: u8,
        #[serde(with = "cbor::bytes")]
        nonce: Vec<u8>,
    },
    Authenticate {
        password: String,
        client: ClientInfo,
    },
    RequestPairing {},
    FetchPreview {},
    BeginSession {
        options: SessionOptions,
        role: SessionRole,
    },
    TakeControl {},
    ResizeDisplay {
        display: DisplaySize,
    },
    RequestKeyframe {},
    SetMaxBitrate {
        bitrate: u64,
    },
    SetFitsContent {
        fits: bool,
    },
    Text {
        text: String,
    },
    LeaveTextInput {},
    FetchMenuBar {},
    FetchMenu {
        pid: i32,
        index: u32,
    },
    PressMenuItem {
        pid: i32,
        path: Vec<u32>,
    },
    FetchTouchBar {},
    PressTouchBarItem {
        pid: i32,
        path: Vec<u32>,
    },
    FetchLauncher {
        cached_icons: Vec<String>,
    },
    OpenApp {
        path: String,
    },
    ShowWindow {
        id: u32,
        pid: i32,
    },
    CloseWindow {
        id: u32,
        pid: i32,
    },
    Unlock {
        password: String,
    },
    SetAudio {
        on: bool,
    },
    CaptureFailed {
        reason: CaptureFailure,
    },
    FetchDockMenu {
        path: String,
    },
    PressDockMenuItem {
        path: String,
        item: Vec<u32>,
    },
    SetTouchBarValue {
        pid: i32,
        path: Vec<u32>,
        value: f64,
    },
    SubscribeWindowSettled {},
    SubscribeClipboard {},
    FetchClipboard {},
    SetClipboard {
        text: String,
    },
    SetMaxFps {
        fps: u32,
    },
    SetScale {
        scale: f64,
    },
    SubscribeClipboardImage {},
    FetchClipboardImage {},
    SetClipboardImage {
        image: ClipboardImageInfo,
    },
    FileTransferStart {
        file: FileTransferInfo,
    },
    FileTransferFinish {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sha256: Option<String>,
    },
    FileTransferCancel {
        id: String,
    },
    FetchHostFiles {},
    RequestHostFile {
        id: String,
    },
    SubscribeHostFiles {},
    FetchHostFeatures {},
    SubscribeAuthPrompts {},
    AuthPromptRespond {
        id: String,
        approved: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        password: Option<String>,
    },
    RestartManagedService {
        service: ManagedServiceKind,
    },
    SubscribeCursorShape {},
    SetDesktopMode {
        mode: DesktopMode,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display: Option<DisplaySize>,
    },
    /// Reserved for future extensions (keys 50–51) so `SetAudioConfig` stays at key 52.
    #[doc(hidden)]
    Reserved50 {},
    #[doc(hidden)]
    Reserved51 {},
    SetAudioConfig {
        profile: AudioProfile,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        bitrate: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delivery_mode: Option<AudioDeliveryMode>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mute_host_audio: Option<bool>,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Response {
    Hello {
        host: HostInfo,
    },
    PairingRequired {},
    PasswordRequired {
        user: MacUser,
    },
    PasswordRejected {},
    EnterCode {},
    PasskeyCommit {
        round: u8,
        #[serde(with = "cbor::bytes")]
        commitment: Vec<u8>,
    },
    PasskeyReveal {
        round: u8,
        #[serde(with = "cbor::bytes")]
        nonce: Vec<u8>,
    },
    CodeRejected {
        reason: CodeRejection,
    },
    AuthenticationFailed {
        reason: AuthenticationFailure,
    },
    SessionReady {
        display: DisplaySize,
        video_codec: VideoCodec,
        audio_codec: AudioCodec,
    },
    Controller {
        controller: Controller,
        shows_window: bool,
    },
    SessionFailed {
        message: String,
    },
    Display {
        display: DisplaySize,
    },
    Quality {
        quality: StreamQuality,
    },
    MenuBar {
        menu_bar: MenuBar,
    },
    Menu {
        pid: i32,
        index: u32,
        items: Vec<MenuItem>,
    },
    MenuFailed {
        message: String,
    },
    Launcher {
        contents: LauncherContents,
    },
    Launched {},
    LaunchFailed {
        message: String,
    },
    AwaitingWindow {
        app_name: String,
    },
    NoWindowOpened {},
    WindowClosed {},
    CloseFailed {
        message: String,
    },
    TouchBar {
        pid: i32,
        items: Vec<TouchBarItem>,
    },
    TouchBarFailed {
        message: String,
    },
    /// No `state` when focus left every input.
    TextInputFocus {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        state: Option<TextInputState>,
    },
    TextInputMoved {
        state: TextInputState,
    },
    ScreenLocked {
        user: MacUser,
    },
    ScreenUnlocked {},
    UnlockFailed {
        reason: UnlockFailure,
    },
    /// What the host wants from the client's camera now, sent again on each change; no `camera` when it wants nothing.
    CaptureWanted {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        camera: Option<CameraWant>,
    },
    RequestCameraKeyframe {},
    DockMenu {
        path: String,
        items: Vec<MenuItem>,
    },
    WindowSettled {
        id: u32,
        width: u32,
        height: u32,
    },
    Clipboard {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        text: Option<String>,
    },
    ClipboardImage {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        image: Option<ClipboardImageInfo>,
    },
    FileTransferAck {
        id: String,
        accepted: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    FileTransferProgress {
        id: String,
        bytes_transferred: u64,
    },
    FileTransferCompleted {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        saved_path: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sha256: Option<String>,
    },
    FileTransferFailed {
        id: String,
        reason: String,
    },
    HostFiles {
        files: Vec<FileTransferInfo>,
    },
    FileTransferStart {
        file: FileTransferInfo,
    },
    HostFeatures {
        features: Vec<Feature>,
    },
    AuthPromptDetected {
        prompt: AuthPromptInfo,
    },
    AuthPromptDismissed {
        id: String,
    },
    AuthPromptResult {
        id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    ManagedServiceRestarted {
        service: ManagedServiceKind,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        message: Option<String>,
    },
    CursorShape {
        shape: CursorShape,
    },
    DesktopMode {
        mode: DesktopMode,
        display: DisplaySize,
    },
    /// Reserved for future extensions (keys 50–51) so `AudioConfigApplied` stays at key 52.
    #[doc(hidden)]
    Reserved50 {},
    #[doc(hidden)]
    Reserved51 {},
    AudioConfigApplied {
        config: AudioStreamConfig,
    },
}

impl Request {
    pub fn encode(&self) -> Result<Vec<u8>, cbor::Error> {
        cbor::to_vec(self)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, cbor::Error> {
        cbor::from_slice(bytes)
    }
}

impl Response {
    pub fn encode(&self) -> Result<Vec<u8>, cbor::Error> {
        cbor::to_vec(self)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, cbor::Error> {
        cbor::from_slice(bytes)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SessionRole {
    Control,
    Observe,
}

/// Declaration order matters: `You` is 0, `Other` 1, `Nobody` 2 on the wire.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Controller {
    You {},
    Other { name: String },
    Nobody {},
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CodeRejection {
    Wrong,
    TooSoon,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AuthenticationFailure {
    WrongPassword,
    Denied,
    TooManyAttempts,
    PairingClosed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum UnlockFailure {
    WrongPassword,
    /// Too many wrong passwords from this device: the host didn't check this one (section 6).
    TooManyAttempts,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CaptureFailure {
    /// The user didn't let the app use the camera.
    Denied,
    /// The app is in the background, where it can't capture.
    Background,
    /// Another app holds the camera.
    Busy,
    Thermal,
    /// The user turned the camera off in the app.
    Off,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CameraWant {
    pub size: DisplaySize,
    pub fps: u32,
    /// Most preferred first.
    pub codecs: Vec<VideoCodec>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum DeviceKind {
    #[default]
    Iphone,
    Ipad,
    Duo,
    Android,
    Harmony,
    Mac,
    Pc,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClientInfo {
    pub name: String,
    pub kind: DeviceKind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Platform {
    Macos,
    Windows,
    Linux,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Feature {
    Launcher,
    MenuBar,
    TouchBar,
    TextInput,
    Unlock,
    Audio,
    Camera,
    DynamicStreamControl,
    RichClipboard,
    FileTransfer,
    WindowSettled,
    Clipboard,
    StylusPressure,
    AuthApproval,
    ProcessRecovery,
    CursorShape,
    FullDesktop,
    HighFidelityAudio,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DesktopMode {
    SingleApp,
    FullDesktop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AuthPromptKind {
    TouchId,
    Password,
    SafariPasswords,
    Sudo,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AuthPromptInfo {
    pub id: String,
    pub kind: AuthPromptKind,
    pub app_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ManagedServiceKind {
    Orca,
    PinnaceHostSelf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CursorShape {
    Arrow,
    IBeam,
    PointingHand,
    OpenHand,
    ClosedHand,
    Crosshair,
    ResizeLeftRight,
    ResizeUpDown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioProfile {
    LegacyAacEld,
    PcmLossless,
    OpusHigh,
    OpusStandard,
    Auto,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioWireCodec {
    AacEld,
    PcmInt16Le,
    Opus,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioDeliveryMode {
    LowLatency,
    QualityPriority,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AudioStreamConfig {
    pub profile: AudioProfile,
    pub codec: AudioWireCodec,
    pub sample_rate: u32,
    pub channels: u8,
    pub frame_duration_ms: u32,
    pub bitrate: u64,
    pub priming_frames: u32,
    pub generation: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery_mode: Option<AudioDeliveryMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mute_host_audio: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_source_rate: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClipboardImageInfo {
    pub id: String,
    pub mime: String,
    pub size: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileTransferInfo {
    pub id: String,
    pub name: String,
    pub size: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    pub chunk_size: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum VideoCodec {
    Hevc,
    H264,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioCodec {
    AacEld,
    Opus,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HostInfo {
    pub computer_name: String,
    pub platform: Platform,
    pub features: Vec<Feature>,
    /// The device operating the host in another connection; absent when none, or when it is this device.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub controller: Option<String>,
    /// Whose password unlocks the screen; absent when it is unlocked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub locked: Option<MacUser>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SessionOptions {
    pub display: DisplaySize,
    /// Bits per second.
    pub max_bitrate: u64,
    pub full_chroma: bool,
    pub hdr: bool,
    /// Absent: the host decides.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_fps: Option<u32>,
    pub fits_content: bool,
    /// Most preferred first.
    pub video_codecs: Vec<VideoCodec>,
    /// Most preferred first.
    pub audio_codecs: Vec<AudioCodec>,
    /// The host sends its sound; `SetAudio` changes it.
    pub audio: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DisplaySize {
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamQuality {
    pub bitrate: u64,
    pub fps: u32,
    pub full_chroma: bool,
    pub scale: f64,
    pub hdr: bool,
}

/// How video arrived over one reporting interval: the payload of a `report` frame, client to host, once the session is
/// ready. Telemetry rather than a request, so it is binary on its own channel, not CBOR (`Host/Protocol/v1.md`,
/// sections 4 and 5.3).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiverReport {
    pub bytes: u64,
    pub milliseconds: u32,
    /// How much later than the quickest recent frame the interval's quickest frame arrived, in milliseconds.
    pub queue_delay: u32,
    /// Bits per second; absent without a large enough frame, encoded as 0.
    pub capacity: Option<u64>,
}

impl ReceiverReport {
    pub fn encode(&self) -> [u8; REPORT_LEN] {
        let mut bytes = [0; REPORT_LEN];
        bytes[0..8].copy_from_slice(&self.bytes.to_be_bytes());
        bytes[8..12].copy_from_slice(&self.milliseconds.to_be_bytes());
        bytes[12..16].copy_from_slice(&self.queue_delay.to_be_bytes());
        bytes[16..24].copy_from_slice(&self.capacity.unwrap_or(0).to_be_bytes());
        bytes
    }

    /// Reads a report's payload, failing unless it is exactly 24 bytes.
    pub fn decode(payload: &[u8]) -> Result<Self, Error> {
        let bytes: &[u8; REPORT_LEN] = payload.try_into().map_err(|_| Error::Malformed(Channel::Report))?;
        let capacity = u64::from_be_bytes(bytes[16..24].try_into().unwrap());
        Ok(ReceiverReport {
            bytes: u64::from_be_bytes(bytes[0..8].try_into().unwrap()),
            milliseconds: u32::from_be_bytes(bytes[8..12].try_into().unwrap()),
            queue_delay: u32::from_be_bytes(bytes[12..16].try_into().unwrap()),
            capacity: (capacity != 0).then_some(capacity),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MacUser {
    pub name: String,
    /// A JPEG; absent when none.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "cbor::optional_bytes")]
    pub picture: Option<Vec<u8>>,
    pub computer_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MenuBar {
    pub pid: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_name: Option<String>,
    pub titles: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MenuItem {
    pub title: String,
    pub is_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
    /// Absent for a leaf.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub submenu: Option<Vec<MenuItem>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LauncherContents {
    pub windows: Vec<LauncherWindow>,
    pub dock: Vec<DockApp>,
    pub apps: Vec<LauncherApp>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LauncherWindow {
    pub id: u32,
    pub pid: i32,
    pub title: String,
    pub app_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_path: Option<String>,
    /// Points.
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DockApp {
    pub path: String,
    pub name: String,
    pub is_running: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub badge: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LauncherApp {
    pub path: String,
    pub name: String,
    pub file_name: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum TouchBarItem {
    Buttons { items: Vec<TouchBarButton> },
    Scrubber { id: Vec<u32>, items: Vec<TouchBarButton> },
    Slider { item: TouchBarSlider },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TouchBarButton {
    pub path: Vec<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symbol: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<u32>,
    pub is_enabled: bool,
    pub is_selected: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TouchBarSlider {
    pub path: Vec<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symbol: Option<String>,
    pub value: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<u32>,
    pub is_enabled: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TextInputState {
    pub frame: Rect,
    /// Absent when unknown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caret: Option<Rect>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request_bytes(request: &Request) -> Vec<u8> {
        request.encode().unwrap()
    }

    fn response_bytes(response: &Response) -> Vec<u8> {
        response.encode().unwrap()
    }

    fn rect() -> Rect {
        Rect { x: 1.0, y: 2.5, width: 30.0, height: 40.0 }
    }

    fn options() -> SessionOptions {
        SessionOptions {
            display: DisplaySize { width: 1180, height: 2556 },
            max_bitrate: 40_000_000,
            full_chroma: true,
            hdr: false,
            max_fps: None,
            fits_content: true,
            video_codecs: vec![VideoCodec::Hevc, VideoCodec::H264],
            audio_codecs: vec![AudioCodec::AacEld, AudioCodec::Opus],
            audio: true,
        }
    }

    fn user() -> MacUser {
        MacUser { name: "Ada".into(), picture: Some(vec![0xFF, 0xD8, 0xFF]), computer_name: "Studio".into() }
    }

    fn all_requests() -> Vec<Request> {
        vec![
            Request::RequestCode { client: ClientInfo { name: "iPhone".into(), kind: DeviceKind::Iphone } },
            Request::RequestCode { client: ClientInfo { name: "Duo".into(), kind: DeviceKind::Duo } },
            Request::RequestCode { client: ClientInfo { name: "Pixel".into(), kind: DeviceKind::Android } },
            Request::RequestCode { client: ClientInfo { name: "Mate".into(), kind: DeviceKind::Harmony } },
            Request::RequestCode { client: ClientInfo { name: "Mac".into(), kind: DeviceKind::Mac } },
            Request::RequestCode { client: ClientInfo { name: "PC".into(), kind: DeviceKind::Pc } },
            Request::PasskeyCommit { round: 0, commitment: vec![1; 32] },
            Request::PasskeyReveal { round: 19, nonce: vec![2; 32] },
            Request::Authenticate {
                password: "hunter2".into(),
                client: ClientInfo { name: "Pad".into(), kind: DeviceKind::Ipad },
            },
            Request::RequestPairing {},
            Request::FetchPreview {},
            Request::BeginSession { options: options(), role: SessionRole::Control },
            Request::BeginSession { options: SessionOptions { max_fps: Some(60), ..options() }, role: SessionRole::Observe },
            Request::TakeControl {},
            Request::ResizeDisplay { display: DisplaySize { width: 1180, height: 2556 } },
            Request::RequestKeyframe {},
            Request::SetMaxBitrate { bitrate: 20_000_000 },
            Request::SetFitsContent { fits: false },
            Request::Text { text: "héllo".into() },
            Request::LeaveTextInput {},
            Request::FetchMenuBar {},
            Request::FetchMenu { pid: 501, index: 2 },
            Request::PressMenuItem { pid: 501, path: vec![2, 0, 3] },
            Request::FetchTouchBar {},
            Request::PressTouchBarItem { pid: 501, path: vec![0] },
            Request::FetchLauncher { cached_icons: vec!["/Applications/Safari.app".into()] },
            Request::OpenApp { path: "/Applications/Safari.app".into() },
            Request::ShowWindow { id: 42, pid: 501 },
            Request::CloseWindow { id: 42, pid: 501 },
            Request::Unlock { password: "hunter2".into() },
            Request::SetAudio { on: false },
            Request::CaptureFailed { reason: CaptureFailure::Denied },
            Request::CaptureFailed { reason: CaptureFailure::Background },
            Request::CaptureFailed { reason: CaptureFailure::Busy },
            Request::CaptureFailed { reason: CaptureFailure::Thermal },
            Request::CaptureFailed { reason: CaptureFailure::Off },
            Request::FetchDockMenu { path: "/Applications/Safari.app".into() },
            Request::PressDockMenuItem { path: "/Applications/Safari.app".into(), item: vec![7, 0] },
            Request::SetTouchBarValue { pid: 501, path: vec![0, 2], value: 0.5 },
            Request::SubscribeWindowSettled {},
            Request::SubscribeClipboard {},
            Request::FetchClipboard {},
            Request::SetClipboard { text: "hello".into() },
            Request::SetMaxFps { fps: 2 },
            Request::SetScale { scale: 0.75 },
            Request::SubscribeClipboardImage {},
            Request::FetchClipboardImage {},
            Request::SetClipboardImage {
                image: ClipboardImageInfo {
                    id: "img_1".into(),
                    mime: "image/png".into(),
                    size: 128,
                    width: Some(64),
                    height: Some(64),
                },
            },
            Request::FileTransferStart {
                file: FileTransferInfo {
                    id: "xfer_1".into(),
                    name: "photo.jpg".into(),
                    size: 1024,
                    mime: Some("image/jpeg".into()),
                    sha256: None,
                    chunk_size: 262_144,
                },
            },
            Request::FileTransferFinish { id: "xfer_1".into(), sha256: Some("ab".repeat(32)) },
            Request::FileTransferCancel { id: "xfer_1".into() },
            Request::FetchHostFiles {},
            Request::RequestHostFile { id: "host_1".into() },
            Request::SubscribeHostFiles {},
            Request::FetchHostFeatures {},
            Request::SubscribeAuthPrompts {},
            Request::AuthPromptRespond { id: "auth_1".into(), approved: true, password: Some("secret".into()) },
            Request::AuthPromptRespond { id: "auth_1".into(), approved: false, password: None },
            Request::RestartManagedService { service: ManagedServiceKind::Orca },
            Request::RestartManagedService { service: ManagedServiceKind::PinnaceHostSelf },
            Request::SubscribeCursorShape {},
            Request::SetDesktopMode { mode: DesktopMode::FullDesktop, display: None },
            Request::SetDesktopMode {
                mode: DesktopMode::FullDesktop,
                display: Some(DisplaySize { width: 2560, height: 1440 }),
            },
            Request::SetDesktopMode { mode: DesktopMode::SingleApp, display: None },
            Request::SetAudioConfig {
                profile: AudioProfile::Auto,
                bitrate: None,
                delivery_mode: None,
                mute_host_audio: None,
            },
            Request::SetAudioConfig {
                profile: AudioProfile::OpusHigh,
                bitrate: Some(192_000),
                delivery_mode: None,
                mute_host_audio: None,
            },
            Request::SetAudioConfig {
                profile: AudioProfile::Auto,
                bitrate: None,
                delivery_mode: Some(AudioDeliveryMode::QualityPriority),
                mute_host_audio: Some(false),
            },
            Request::SetAudioConfig {
                profile: AudioProfile::PcmLossless,
                bitrate: None,
                delivery_mode: Some(AudioDeliveryMode::LowLatency),
                mute_host_audio: Some(true),
            },
        ]
    }

    fn all_responses() -> Vec<Response> {
        let button = TouchBarButton {
            path: vec![0, 0],
            title: Some("Play".into()),
            symbol: Some("play.fill".into()),
            color: Some(0xFF2600),
            is_enabled: true,
            is_selected: true,
        };
        vec![
            Response::Hello {
                host: HostInfo {
                    computer_name: "Studio".into(),
                    platform: Platform::Macos,
                    features: vec![Feature::Launcher, Feature::MenuBar, Feature::TouchBar, Feature::TextInput, Feature::Unlock, Feature::Audio, Feature::Camera],
                    controller: Some("iPad".into()),
                    locked: Some(user()),
                },
            },
            Response::PairingRequired {},
            Response::PasswordRequired { user: user() },
            Response::PasswordRejected {},
            Response::EnterCode {},
            Response::PasskeyCommit { round: 3, commitment: vec![3; 32] },
            Response::PasskeyReveal { round: 3, nonce: vec![4; 32] },
            Response::CodeRejected { reason: CodeRejection::Wrong },
            Response::CodeRejected { reason: CodeRejection::TooSoon },
            Response::AuthenticationFailed { reason: AuthenticationFailure::WrongPassword },
            Response::AuthenticationFailed { reason: AuthenticationFailure::Denied },
            Response::AuthenticationFailed { reason: AuthenticationFailure::TooManyAttempts },
            Response::AuthenticationFailed { reason: AuthenticationFailure::PairingClosed },
            Response::SessionReady {
                display: DisplaySize { width: 1180, height: 2556 },
                video_codec: VideoCodec::Hevc,
                audio_codec: AudioCodec::Opus,
            },
            Response::Controller { controller: Controller::You {}, shows_window: true },
            Response::Controller { controller: Controller::Nobody {}, shows_window: false },
            Response::Controller { controller: Controller::Other { name: "iPad".into() }, shows_window: false },
            Response::SessionFailed { message: "No codec in common".into() },
            Response::Display { display: DisplaySize { width: 100, height: 200 } },
            Response::Quality {
                quality: StreamQuality { bitrate: 1, fps: 60, full_chroma: false, scale: 0.75, hdr: true },
            },
            Response::MenuBar { menu_bar: MenuBar { pid: 501, app_name: None, titles: vec!["Apple".into(), "Finder".into()] } },
            Response::Menu {
                pid: 501,
                index: 1,
                items: vec![MenuItem {
                    title: "View".into(),
                    is_enabled: true,
                    mark: Some("✓".into()),
                    shortcut: Some("⌥⌘N".into()),
                    submenu: Some(vec![MenuItem { title: String::new(), is_enabled: false, mark: None, shortcut: None, submenu: None }]),
                }],
            },
            Response::MenuFailed { message: "Gone".into() },
            Response::Launcher {
                contents: LauncherContents {
                    windows: vec![LauncherWindow {
                        id: 7,
                        pid: 501,
                        title: "Doc".into(),
                        app_name: "Pages".into(),
                        app_path: Some("/Applications/Pages.app".into()),
                        width: 800.0,
                        height: 600.5,
                    }],
                    dock: vec![DockApp {
                        path: "/Applications/Mail.app".into(),
                        name: "Mail".into(),
                        is_running: true,
                        badge: Some("3".into()),
                    }],
                    apps: vec![],
                    notice: None,
                },
            },
            Response::Launched {},
            Response::LaunchFailed { message: "No".into() },
            Response::AwaitingWindow { app_name: "Notes".into() },
            Response::NoWindowOpened {},
            Response::WindowClosed {},
            Response::CloseFailed { message: "No".into() },
            Response::TouchBar {
                pid: 501,
                items: vec![
                    TouchBarItem::Buttons { items: vec![button.clone()] },
                    TouchBarItem::Scrubber { id: vec![0, 1], items: vec![button] },
                    TouchBarItem::Slider {
                        item: TouchBarSlider {
                            path: vec![0, 2],
                            title: Some("Red".into()),
                            symbol: None,
                            value: 0.5,
                            color: Some(0xFF383C),
                            is_enabled: true,
                        },
                    },
                ],
            },
            Response::TouchBarFailed { message: "No".into() },
            Response::TextInputFocus { state: Some(TextInputState { frame: rect(), caret: Some(rect()) }) },
            Response::TextInputFocus { state: None },
            Response::TextInputMoved { state: TextInputState { frame: rect(), caret: None } },
            Response::ScreenLocked { user: MacUser { picture: None, ..user() } },
            Response::ScreenUnlocked {},
            Response::UnlockFailed { reason: UnlockFailure::WrongPassword },
            Response::UnlockFailed { reason: UnlockFailure::TooManyAttempts },
            Response::CaptureWanted {
                camera: Some(CameraWant {
                    size: DisplaySize { width: 1280, height: 720 },
                    fps: 30,
                    codecs: vec![VideoCodec::Hevc, VideoCodec::H264],
                }),
            },
            Response::CaptureWanted { camera: None },
            Response::RequestCameraKeyframe {},
            Response::DockMenu {
                path: "/Applications/Safari.app".into(),
                items: vec![MenuItem { title: "Quit".into(), is_enabled: true, mark: None, shortcut: None, submenu: None }],
            },
            Response::WindowSettled { id: 4242, width: 1180, height: 2556 },
            Response::Clipboard { text: Some("hello".into()) },
            Response::Clipboard { text: None },
            Response::ClipboardImage {
                image: Some(ClipboardImageInfo {
                    id: "img_1".into(),
                    mime: "image/png".into(),
                    size: 128,
                    width: Some(64),
                    height: Some(64),
                }),
            },
            Response::ClipboardImage { image: None },
            Response::FileTransferAck { id: "xfer_1".into(), accepted: true, reason: None },
            Response::FileTransferAck { id: "xfer_1".into(), accepted: false, reason: Some("too large".into()) },
            Response::FileTransferProgress { id: "xfer_1".into(), bytes_transferred: 512 },
            Response::FileTransferCompleted {
                id: "xfer_1".into(),
                saved_path: Some("/Users/ada/Downloads/Veil/photo.jpg".into()),
                sha256: Some("ab".repeat(32)),
            },
            Response::FileTransferFailed { id: "xfer_1".into(), reason: "cancelled".into() },
            Response::HostFiles {
                files: vec![FileTransferInfo {
                    id: "host_1".into(),
                    name: "notes.txt".into(),
                    size: 42,
                    mime: None,
                    sha256: None,
                    chunk_size: 262_144,
                }],
            },
            Response::FileTransferStart {
                file: FileTransferInfo {
                    id: "host_1".into(),
                    name: "notes.txt".into(),
                    size: 42,
                    mime: None,
                    sha256: None,
                    chunk_size: 262_144,
                },
            },
            Response::HostFeatures {
                features: vec![
                    Feature::Launcher,
                    Feature::DynamicStreamControl,
                    Feature::RichClipboard,
                    Feature::FileTransfer,
                    Feature::WindowSettled,
                    Feature::Clipboard,
                    Feature::StylusPressure,
                    Feature::AuthApproval,
                    Feature::ProcessRecovery,
                    Feature::CursorShape,
                    Feature::FullDesktop,
                    Feature::HighFidelityAudio,
                ],
            },
            Response::AuthPromptDetected {
                prompt: AuthPromptInfo {
                    id: "auth_1".into(),
                    kind: AuthPromptKind::TouchId,
                    app_name: "SecurityAgent".into(),
                    bundle_id: Some("com.apple.SecurityAgent".into()),
                    reason: Some("Install helper".into()),
                },
            },
            Response::AuthPromptDismissed { id: "auth_1".into() },
            Response::AuthPromptResult { id: "auth_1".into(), ok: true, reason: None },
            Response::AuthPromptResult { id: "auth_1".into(), ok: false, reason: Some("wrong password".into()) },
            Response::ManagedServiceRestarted {
                service: ManagedServiceKind::Orca,
                ok: true,
                message: Some("restarted".into()),
            },
            Response::ManagedServiceRestarted {
                service: ManagedServiceKind::PinnaceHostSelf,
                ok: false,
                message: None,
            },
            Response::CursorShape { shape: CursorShape::IBeam },
            Response::DesktopMode {
                mode: DesktopMode::FullDesktop,
                display: DisplaySize { width: 2560, height: 1440 },
            },
            Response::DesktopMode {
                mode: DesktopMode::SingleApp,
                display: DisplaySize { width: 1180, height: 2556 },
            },
            Response::AudioConfigApplied {
                config: AudioStreamConfig {
                    profile: AudioProfile::PcmLossless,
                    codec: AudioWireCodec::PcmInt16Le,
                    sample_rate: 48_000,
                    channels: 2,
                    frame_duration_ms: 5,
                    bitrate: 1_536_000,
                    priming_frames: 0,
                    generation: 1,
                    delivery_mode: None,
                    mute_host_audio: None,
                    capture_source_rate: None,
                    capture_path: None,
                },
            },
            Response::AudioConfigApplied {
                config: AudioStreamConfig {
                    profile: AudioProfile::OpusHigh,
                    codec: AudioWireCodec::Opus,
                    sample_rate: 48_000,
                    channels: 2,
                    frame_duration_ms: 10,
                    bitrate: 192_000,
                    priming_frames: 312,
                    generation: 2,
                    delivery_mode: None,
                    mute_host_audio: None,
                    capture_source_rate: None,
                    capture_path: None,
                },
            },
            Response::AudioConfigApplied {
                config: AudioStreamConfig {
                    profile: AudioProfile::PcmLossless,
                    codec: AudioWireCodec::PcmInt16Le,
                    sample_rate: 48_000,
                    channels: 2,
                    frame_duration_ms: 20,
                    bitrate: 1_536_000,
                    priming_frames: 0,
                    generation: 3,
                    delivery_mode: Some(AudioDeliveryMode::QualityPriority),
                    mute_host_audio: Some(false),
                    capture_source_rate: Some(48_000),
                    capture_path: Some("tap-only-48k-reliable".into()),
                },
            },
        ]
    }

    #[test]
    fn every_request_round_trips_as_one_entry_map() {
        for request in all_requests() {
            let bytes = request_bytes(&request);
            assert_eq!(bytes[0], 0xA1, "{request:?}");
            assert_eq!(Request::decode(&bytes).unwrap(), request);
        }
    }

    #[test]
    fn every_response_round_trips_as_one_entry_map() {
        for response in all_responses() {
            let bytes = response_bytes(&response);
            assert_eq!(bytes[0], 0xA1, "{response:?}");
            assert_eq!(Response::decode(&bytes).unwrap(), response);
        }
    }

    #[test]
    fn fieldless_messages_are_an_index_and_an_empty_map() {
        assert_eq!(Request::TakeControl {}.encode().unwrap(), [0xA1, 0x07, 0xA0]);
        assert_eq!(Response::ScreenUnlocked {}.encode().unwrap(), [0xA1, 0x18, 0x1D, 0xA0]);
        assert_eq!(Request::decode(&[0xA1, 0x07, 0xA0]).unwrap(), Request::TakeControl {});
    }

    #[test]
    fn fields_are_keyed_by_declaration_order() {
        let resize = Request::ResizeDisplay { display: DisplaySize { width: 1180, height: 2556 } };
        assert_eq!(
            resize.encode().unwrap(),
            [0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0x19, 0x04, 0x9C, 0x01, 0x19, 0x09, 0xFC]
        );
    }

    #[test]
    fn controller_cases_are_indexed_you_other_nobody() {
        let you = Response::Controller { controller: Controller::You {}, shows_window: true };
        assert_eq!(you.encode().unwrap(), [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x00, 0xA0, 0x01, 0xF5]);
        let nobody = Response::Controller { controller: Controller::Nobody {}, shows_window: false };
        assert_eq!(nobody.encode().unwrap(), [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x02, 0xA0, 0x01, 0xF4]);
        let other = Response::Controller { controller: Controller::Other { name: "iPad".into() }, shows_window: false };
        assert_eq!(other.encode().unwrap(), [0xA1, 0x0A, 0xA2, 0x00, 0xA1, 0x01, 0xA1, 0x00, 0x64, 0x69, 0x50, 0x61, 0x64, 0x01, 0xF4]);
    }

    #[test]
    fn byte_fields_are_byte_strings() {
        let commit = Request::PasskeyCommit { round: 1, commitment: vec![0xFB, 0xFF] };
        assert_eq!(commit.encode().unwrap(), [0xA1, 0x01, 0xA2, 0x00, 0x01, 0x01, 0x42, 0xFB, 0xFF]);
    }

    #[test]
    fn absent_fields_are_left_out_and_null_is_refused() {
        let focus = Response::TextInputFocus { state: None };
        assert_eq!(focus.encode().unwrap(), [0xA1, 0x18, 0x1A, 0xA0]);
        assert_eq!(Response::decode(&[0xA1, 0x18, 0x1A, 0xA0]).unwrap(), focus);
        assert!(Response::decode(&[0xA1, 0x18, 0x1A, 0xA1, 0x00, 0xF6]).is_err());

        let clipboard = Response::Clipboard { text: None };
        assert_eq!(clipboard.encode().unwrap(), [0xA1, 0x18, 0x23, 0xA0]);
        assert_eq!(Response::decode(&[0xA1, 0x18, 0x23, 0xA0]).unwrap(), clipboard);
        assert!(Response::decode(&[0xA1, 0x18, 0x23, 0xA1, 0x00, 0xF6]).is_err());
    }

    #[test]
    fn integers_do_not_stand_in_for_floats() {
        let moved = Response::TextInputMoved {
            state: TextInputState { frame: Rect { x: 1.0, y: 2.0, width: 3.0, height: 4.0 }, caret: None },
        };
        assert_eq!(Response::decode(&moved.encode().unwrap()).unwrap(), moved);
        let integral = [0xA1, 0x18, 0x1B, 0xA1, 0x00, 0xA1, 0x00, 0xA4, 0x00, 0x01, 0x01, 0x02, 0x02, 0x03, 0x03, 0x04];
        assert!(Response::decode(&integral).is_err());
        assert!(Response::decode(&[0xA1, 0x18, 0x1B, 0xA1, 0x00, 0xA1, 0x00]).is_err());
    }

    #[test]
    fn unknown_fields_and_messages_are_errors() {
        assert!(Request::decode(&[0xA1, 0x07, 0xA1, 0x00, 0x01]).is_err());
        assert!(Request::decode(&[0xA1, 0x18, 0x63, 0xA0]).is_err());
        assert!(Response::decode(&[0xA1, 0x18, 0x1A, 0xA1, 0x05, 0xF6]).is_err());
    }

    #[test]
    fn exactly_one_entry() {
        assert!(Request::decode(&[0xA2, 0x07, 0xA0, 0x08, 0xA0]).is_err());
        assert!(Request::decode(&[0xA0]).is_err());
    }

    #[test]
    fn missing_fields_and_wrong_types_are_errors() {
        assert!(Request::decode(&[0xA1, 0x08, 0xA1, 0x00, 0xA1, 0x00, 0x19, 0x04, 0x9C]).is_err());
        assert!(Request::decode(&[0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0xF9, 0x3C, 0x00, 0x01, 0x19, 0x09, 0xFC]).is_err());
        assert!(Request::decode(&[0xA1, 0x08, 0xA1, 0x00, 0xA2, 0x00, 0xF6, 0x01, 0x19, 0x09, 0xFC]).is_err());
    }

    #[test]
    fn receiver_report_is_twenty_four_bytes_big_endian() {
        let report = ReceiverReport { bytes: 120_000, milliseconds: 250, queue_delay: 4, capacity: Some(180_000_000) };
        assert_eq!(
            report.encode(),
            [0, 0, 0, 0, 0, 1, 0xD4, 0xC0, 0, 0, 0, 0xFA, 0, 0, 0, 4, 0, 0, 0, 0, 0x0A, 0xBA, 0x95, 0x00]
        );
        assert_eq!(ReceiverReport::decode(&report.encode()), Ok(report));
    }

    #[test]
    fn receiver_report_without_capacity_is_zero_and_exact_length_only() {
        let report = ReceiverReport { bytes: 1, milliseconds: 2, queue_delay: 0, capacity: None };
        assert_eq!(report.encode()[16..], [0; 8]);
        assert_eq!(ReceiverReport::decode(&report.encode()), Ok(report));
        assert!(ReceiverReport::decode(&[0; 23]).is_err());
        assert!(ReceiverReport::decode(&[0; 25]).is_err());
    }

    #[test]
    fn audio_config_extensions_use_key_52_and_feature_17() {
        let req = Request::SetAudioConfig {
            profile: AudioProfile::Auto,
            bitrate: None,
            delivery_mode: None,
            mute_host_audio: None,
        };
        assert_eq!(req.encode().unwrap(), [0xA1, 0x18, 0x34, 0xA1, 0x00, 0x04]);
        let req_br = Request::SetAudioConfig {
            profile: AudioProfile::OpusHigh,
            bitrate: Some(192_000),
            delivery_mode: None,
            mute_host_audio: None,
        };
        assert_eq!(
            req_br.encode().unwrap(),
            [0xA1, 0x18, 0x34, 0xA2, 0x00, 0x02, 0x01, 0x1A, 0x00, 0x02, 0xEE, 0x00]
        );
        let req_v2 = Request::SetAudioConfig {
            profile: AudioProfile::Auto,
            bitrate: None,
            delivery_mode: Some(AudioDeliveryMode::QualityPriority),
            mute_host_audio: Some(false),
        };
        assert_eq!(
            req_v2.encode().unwrap(),
            [0xA1, 0x18, 0x34, 0xA3, 0x00, 0x04, 0x02, 0x01, 0x03, 0xF4]
        );
        assert_eq!(Request::decode(&req_v2.encode().unwrap()).unwrap(), req_v2);
        // Reject CBOR null (0xF6) on optional keys 2 and 3.
        assert!(Request::decode(&[0xA1, 0x18, 0x34, 0xA2, 0x00, 0x04, 0x02, 0xF6]).is_err());
        assert!(Request::decode(&[0xA1, 0x18, 0x34, 0xA2, 0x00, 0x04, 0x03, 0xF6]).is_err());

        let feat = Response::HostFeatures { features: vec![Feature::HighFidelityAudio] };
        assert_eq!(feat.encode().unwrap(), [0xA1, 0x18, 0x2B, 0xA1, 0x00, 0x81, 0x11]);
        let applied = Response::AudioConfigApplied {
            config: AudioStreamConfig {
                profile: AudioProfile::PcmLossless,
                codec: AudioWireCodec::PcmInt16Le,
                sample_rate: 48_000,
                channels: 2,
                frame_duration_ms: 5,
                bitrate: 1_536_000,
                priming_frames: 0,
                generation: 1,
                delivery_mode: None,
                mute_host_audio: None,
                capture_source_rate: None,
                capture_path: None,
            },
        };
        let encoded = applied.encode().unwrap();
        assert_eq!(&encoded[..4], [0xA1, 0x18, 0x34, 0xA1]);
        assert_eq!(Response::decode(&encoded).unwrap(), applied);

        let applied_v2 = Response::AudioConfigApplied {
            config: AudioStreamConfig {
                profile: AudioProfile::PcmLossless,
                codec: AudioWireCodec::PcmInt16Le,
                sample_rate: 48_000,
                channels: 2,
                frame_duration_ms: 20,
                bitrate: 1_536_000,
                priming_frames: 0,
                generation: 3,
                delivery_mode: Some(AudioDeliveryMode::QualityPriority),
                mute_host_audio: Some(false),
                capture_source_rate: Some(48_000),
                capture_path: Some("tap-only-48k-reliable".into()),
            },
        };
        let encoded_v2 = applied_v2.encode().unwrap();
        assert_eq!(Response::decode(&encoded_v2).unwrap(), applied_v2);

        let desktop_req = Request::SetDesktopMode { mode: DesktopMode::FullDesktop, display: None };
        assert_eq!(desktop_req.encode().unwrap(), [0xA1, 0x18, 0x31, 0xA1, 0x00, 0x01]);
        let combined_feat = Response::HostFeatures {
            features: vec![Feature::FullDesktop, Feature::HighFidelityAudio],
        };
        assert_eq!(combined_feat.encode().unwrap(), [0xA1, 0x18, 0x2B, 0xA1, 0x00, 0x82, 0x10, 0x11]);
    }
}
