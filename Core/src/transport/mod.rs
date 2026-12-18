//! Section 2: the carriers. Either carrier gives the same `Connection`: send frames by channel, receive frames. The
//! connection answers pings itself, sends one after 15 idle seconds, and reports the peer dead after 45 seconds
//! without anything from it; in the `session` phase the times are 2 and 6 seconds.

mod ice;
mod quic;
mod stream;
mod turn_tls;

use std::io::{self, IoSlice};
use std::net::SocketAddr;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::task::JoinHandle;

use crate::wire::{
    self, BOTTLE, Channel, DEAD_AFTER, Frame, FrameDecoder, PING_AFTER, PREAMBLE, Peer, SESSION_DEAD_AFTER,
    SESSION_PING_AFTER,
};

pub use ice::{IceAgent, IceServer, Mapping, connect_cached};
pub use quic::connect_quic;
pub use stream::{accept_stream, connect_stream, connect_tcp};

pub const PORT: u16 = 5988;
/// How long a client waits for QUIC before it settles for the stream carrier.
pub const QUIC_HEAD_START: Duration = Duration::from_millis(300);
/// How long a `Listener` gives a client's TLS handshake and preamble (section 6, limits).
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const QUEUE: usize = 64;
/// A frame from the peer with how long it took to arrive, from its first byte to its last; zero but for video.
type Received = Result<(Frame, Duration), Error>;
/// The room a reader keeps in its buffer for each read.
const READ_AHEAD: usize = 64 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Wire(#[from] wire::Error),
    #[error(transparent)]
    Tls(#[from] rustls::Error),
    #[error(transparent)]
    QuicConnect(#[from] quinn::ConnectError),
    #[error(transparent)]
    QuicConnection(#[from] quinn::ConnectionError),
    #[error(transparent)]
    QuicWrite(#[from] quinn::WriteError),
    #[error(transparent)]
    QuicDatagram(#[from] quinn::SendDatagramError),
    #[error("QUIC configuration: {0}")]
    QuicConfig(String),
    #[error(transparent)]
    Ice(#[from] webrtc_ice::Error),
    #[error(transparent)]
    Util(#[from] webrtc_util::Error),
    #[error("no ICE path in {} seconds", .0.as_secs())]
    IceTimeout(Duration),
    #[error("no handshake in {} seconds", .0.as_secs())]
    HandshakeTimeout(Duration),
    #[error("a {0}-byte datagram is over the limit")]
    DatagramTooLarge(usize),
    #[error("nothing from the peer for {} seconds", .0.as_secs())]
    Dead(Duration),
    #[error("the connection is closed")]
    Closed,
    #[error("neither carrier connected; quic: {quic}; stream: {stream}")]
    Unreachable { quic: Box<Error>, stream: Box<Error> },
}

impl Error {
    /// Whether the peer broke the protocol, as opposed to the path or the connection going away.
    pub fn is_protocol_error(&self) -> bool {
        matches!(self, Error::Wire(_))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Carrier {
    Stream,
    Quic,
}

/// What a connection's packets travel over, for the person to see.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PathKind {
    /// An address dialed or listened on, without ICE.
    Direct,
    /// An ICE pair of two host candidates.
    Lan,
    /// An ICE pair with a server- or peer-reflexive candidate: a hole punched through NAT.
    Punched,
    /// An ICE pair through a TURN relay.
    Relayed,
    Unknown,
}

/// One session with a peer, over either carrier. Dropping it closes the connection.
pub struct Connection {
    carrier: Carrier,
    /// Set by the ICE path after the connection is made over it.
    path: PathKind,
    post_quantum: bool,
    peer_key: String,
    address: SocketAddr,
    sender: Sender,
    frames: mpsc::Receiver<Received>,
    link: Arc<Link>,
    _tasks: Tasks,
}

impl Connection {
    pub fn carrier(&self) -> Carrier {
        self.carrier
    }

    /// The path as it was when the connection was made: ICE's selected pair, or `Direct` without ICE.
    pub fn path_kind(&self) -> PathKind {
        self.path
    }

    /// Whether the connection's TLS 1.3 handshake negotiated post-quantum hybrid key exchange (`X25519MLKEM768`).
    pub fn is_post_quantum(&self) -> bool {
        self.post_quantum
    }

    pub(crate) fn set_path_kind(&mut self, path: PathKind) {
        self.path = path;
    }

    /// QUIC's current estimate of the round trip; None on the stream carrier, which has none.
    pub fn rtt(&self) -> Option<Duration> {
        self.sender.rtt()
    }

    /// The key the peer's certificate holds (section 1). A host decides admission by it.
    pub fn peer_key(&self) -> &str {
        &self.peer_key
    }

    /// The address the peer's packets came from. Its port is the one the carrier used, not one that listens.
    pub fn address(&self) -> SocketAddr {
        self.address
    }

    /// Which end the peer is: a `Listener`'s connections hear from clients, a `connect`'s from a host.
    pub fn peer(&self) -> Peer {
        self.link.peer
    }

    /// A handle other tasks can send with while this one receives.
    pub fn sender(&self) -> Sender {
        self.sender.clone()
    }

    pub async fn send(&self, frame: Frame) -> Result<(), Error> {
        self.sender.send(frame).await
    }

    /// Sends one audio frame synchronously without waiting behind control or video tasks.
    pub fn try_send_audio(&self, frame: Frame) -> Result<(), Error> {
        self.sender.try_send_audio(frame)
    }

    /// Sends one audio frame on the ordered reliable audio lane (`qualityPriority` mode: persistent QUIC
    /// unidirectional stream with higher priority than video/control, or ordered stream-carrier audio queue).
    pub fn try_send_audio_reliable(&self, frame: Frame) -> Result<(), Error> {
        self.sender.try_send_audio_reliable(frame)
    }

    /// A host calls this as it lets the client in, before it sends `hello`: the client's control messages may be
    /// `wire::MAX_CLIENT_CONTROL` long from here on, where before they were held to `wire::MAX_ADMISSION_CONTROL`.
    /// Changes nothing on a client's connection.
    pub fn admit(&self) {
        self.sender.admit();
    }

    /// Either end calls this as the `session` phase begins, with `sessionReady`: pings go out after
    /// `wire::SESSION_PING_AFTER` and the peer is dead after `wire::SESSION_DEAD_AFTER`, counted from now.
    pub fn enter_session(&self) {
        self.sender.enter_session();
    }

    /// The next frame from the peer, whichever stream or datagram it came by. Pings are answered and not returned;
    /// pongs are. A video packet sent in parts comes joined, and on QUIC video comes in `sequence` order. After an
    /// error the connection is done.
    pub async fn recv(&mut self) -> Result<Frame, Error> {
        self.recv_timed().await.map(|(frame, _)| frame)
    }

    /// `recv`, with how long a video packet took from its first byte to its last: the peer's sending time taken out
    /// of its delay, and the link's speed.
    pub async fn recv_timed(&mut self) -> Received {
        loop {
            let dead_after = self.link.dead_after();
            let deadline = self.link.received.last() + dead_after;
            tokio::select! {
                frame = self.frames.recv() => return frame.unwrap_or(Err(Error::Closed)),
                () = tokio::time::sleep_until(deadline.into()) => {
                    if self.link.received.last().elapsed() >= dead_after {
                        return Err(Error::Dead(dead_after));
                    }
                }
            }
        }
    }
}

#[derive(Clone)]
pub struct Sender {
    inner: Arc<SenderInner>,
}

struct SenderInner {
    route: Route,
    link: Arc<Link>,
}

enum Route {
    Stream(stream::Queues),
    Quic(quic::Route),
}

impl Sender {
    fn new(route: Route, link: Arc<Link>) -> Self {
        Sender { inner: Arc::new(SenderInner { route, link }) }
    }

    /// Sends `frame` the way its channel goes on this carrier. On the stream carrier a long video packet goes out in
    /// parts, with other channels' frames between them. On QUIC, video takes a stream of its own, audio a datagram,
    /// and a pointer event that holds the buttons of the one before it a datagram.
    pub async fn send(&self, frame: Frame) -> Result<(), Error> {
        self.inner.link.sent.touch();
        match &self.inner.route {
            Route::Stream(queues) => queues.send(frame).await,
            Route::Quic(route) => route.send(frame).await,
        }
    }

    /// Sends one audio frame synchronously on the audio lane without waiting behind control or video tasks.
    pub fn try_send_audio(&self, frame: Frame) -> Result<(), Error> {
        if frame.channel != Channel::Audio {
            return Err(Error::Wire(wire::Error::UnexpectedChannel(frame.channel)));
        }
        self.inner.link.sent.touch();
        match &self.inner.route {
            Route::Stream(queues) => queues.try_send_audio(frame),
            Route::Quic(route) => route.try_send_audio(frame),
        }
    }

    /// Sends one audio frame on the ordered reliable audio lane (`qualityPriority` mode).
    pub fn try_send_audio_reliable(&self, frame: Frame) -> Result<(), Error> {
        if frame.channel != Channel::Audio {
            return Err(Error::Wire(wire::Error::UnexpectedChannel(frame.channel)));
        }
        self.inner.link.sent.touch();
        match &self.inner.route {
            Route::Stream(queues) => queues.try_send_audio_reliable(frame),
            Route::Quic(route) => route.try_send_audio_reliable(frame),
        }
    }

    /// The bytes of video handed to `send` that haven't gone out yet. An encoder skips pictures while this is large,
    /// rather than queue them: what the client sees stays current.
    pub fn video_backlog(&self) -> usize {
        self.inner.link.video_backlog.load(Ordering::Relaxed)
    }

    /// `Connection::rtt`, for a task that sends while another waits in `recv`.
    pub fn rtt(&self) -> Option<Duration> {
        match &self.inner.route {
            Route::Stream(_) => None,
            Route::Quic(route) => Some(route.rtt()),
        }
    }

    /// `Connection::admit`, for a task that sends while another waits in `recv`.
    pub fn admit(&self) {
        self.inner.link.admitted.store(true, Ordering::Relaxed);
    }

    /// `Connection::enter_session`, for a task that sends while another waits in `recv`.
    pub fn enter_session(&self) {
        let link = &self.inner.link;
        link.in_session.store(true, Ordering::Relaxed);
        link.received.touch();
        link.phase_changed.notify_one();
    }

    /// Answers `ping`. A pong still waiting to go out gives way to this one, so a peer that pings without reading
    /// never has more than one waiting.
    fn pong(&self, ping: &Frame) {
        self.inner.link.sent.touch();
        match &self.inner.route {
            Route::Stream(queues) => queues.pong(Frame::pong(ping)),
            Route::Quic(route) => route.pong(Frame::pong(ping)),
        }
    }
}

/// What a connection's handles and tasks share.
struct Link {
    /// The other end.
    peer: Peer,
    sent: Stamp,
    /// When bytes last came from the peer, so a long frame still arriving is not silence.
    received: Stamp,
    admitted: AtomicBool,
    in_session: AtomicBool,
    /// Wakes the keepalive when the session begins, since how long it waits changes.
    phase_changed: Notify,
    video_backlog: AtomicUsize,
}

impl Link {
    fn new(peer: Peer) -> Arc<Self> {
        Arc::new(Link {
            peer,
            sent: Stamp::new(),
            received: Stamp::new(),
            admitted: AtomicBool::new(false),
            in_session: AtomicBool::new(false),
            phase_changed: Notify::new(),
            video_backlog: AtomicUsize::new(0),
        })
    }

    fn ping_after(&self) -> Duration {
        if self.in_session.load(Ordering::Relaxed) { SESSION_PING_AFTER } else { PING_AFTER }
    }

    fn dead_after(&self) -> Duration {
        if self.in_session.load(Ordering::Relaxed) { SESSION_DEAD_AFTER } else { DEAD_AFTER }
    }
}

/// When something last happened, readable from any task.
struct Stamp {
    base: Instant,
    millis: AtomicU64,
}

impl Stamp {
    fn new() -> Self {
        Stamp { base: Instant::now(), millis: AtomicU64::new(0) }
    }

    fn touch(&self) {
        self.millis.store(self.base.elapsed().as_millis() as u64, Ordering::Relaxed);
    }

    fn last(&self) -> Instant {
        self.base + Duration::from_millis(self.millis.load(Ordering::Relaxed))
    }
}

/// The tasks behind a connection or listener, stopped when it is dropped.
struct Tasks {
    handles: Vec<JoinHandle<()>>,
    quic: Option<(quinn::Connection, quinn::Endpoint)>,
}

impl Drop for Tasks {
    fn drop(&mut self) {
        for handle in &self.handles {
            handle.abort();
        }
        if let Some((connection, _)) = &self.quic {
            connection.close(quinn::VarInt::from_u32(0), b"");
        }
    }
}

fn connection(
    carrier: Carrier,
    post_quantum: bool,
    peer_key: String,
    address: SocketAddr,
    sender: Sender,
    frames: mpsc::Receiver<Received>,
    mut tasks: Tasks,
) -> Connection {
    tasks.handles.push(tokio::spawn(keepalive(sender.clone())));
    let link = sender.inner.link.clone();
    Connection { carrier, path: PathKind::Direct, post_quantum, peer_key, address, sender, frames, link, _tasks: tasks }
}

async fn keepalive(sender: Sender) {
    let link = &sender.inner.link;
    let mut count = 0u64;
    loop {
        let after = link.ping_after();
        tokio::select! {
            () = tokio::time::sleep_until((link.sent.last() + after).into()) => {}
            () = link.phase_changed.notified() => continue,
        }
        if link.sent.last().elapsed() < after {
            continue;
        }
        count += 1;
        if sender.send(Frame::ping(count.to_be_bytes())).await.is_err() {
            return;
        }
    }
}

/// Reads the peer's frames off a control stream until it fails, answering pings. Returns why it stopped.
async fn read_frames<R: AsyncRead + Unpin>(mut reader: R, sender: &Sender, frames: &mpsc::Sender<Received>) -> Error {
    let link = &sender.inner.link;
    let mut decoder = FrameDecoder::new(link.peer);
    // When the first bytes came of the frame at the head of the buffer, and of the video packet being joined.
    let mut head_began = Instant::now();
    let mut video_began = head_began;
    loop {
        let was_empty = decoder.pending() == 0;
        match reader.read_buf(decoder.read_buffer(READ_AHEAD)).await {
            Ok(0) => return Error::Closed,
            Ok(_) => link.received.touch(),
            Err(error) => return Error::Io(error),
        }
        let read_at = Instant::now();
        if was_empty {
            head_began = read_at;
        }
        loop {
            if link.admitted.load(Ordering::Relaxed) {
                decoder.admit();
            }
            let began = if decoder.joining_video() { video_began } else { head_began };
            let frame = match decoder.next_frame() {
                Ok(Some(frame)) => frame,
                Ok(None) => {
                    if decoder.joining_video() {
                        video_began = began;
                    }
                    break;
                }
                Err(error) => return Error::Wire(error),
            };
            head_began = read_at;
            if frame.channel == Channel::Ping {
                sender.pong(&frame);
                continue;
            }
            let took = if frame.channel == Channel::Video { read_at - began } else { Duration::ZERO };
            if frames.send(Ok((frame, took))).await.is_err() {
                return Error::Closed;
            }
        }
    }
}

/// Writes `frame`'s header and payload without joining them first; a writer that takes both at once gets both.
async fn write_frame<W: AsyncWrite + Unpin>(writer: &mut W, frame: &Frame) -> io::Result<()> {
    let (header, payload) = frame.wire();
    let mut slices = [IoSlice::new(&header), IoSlice::new(&payload)];
    let mut left = &mut slices[..];
    while !left.is_empty() {
        let written = writer.write_vectored(left).await?;
        if written == 0 {
            return Err(io::ErrorKind::WriteZero.into());
        }
        IoSlice::advance_slices(&mut left, written);
    }
    Ok(())
}

/// The client's side of section 3: it speaks first.
async fn client_preamble<R, W>(reader: &mut R, writer: &mut W) -> Result<(), Error>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    writer.write_all(&PREAMBLE).await?;
    writer.flush().await?;
    let mut peer = [0u8; 4];
    reader.read_exact(&mut peer).await?;
    wire::check_preamble(peer)?;
    Ok(())
}

/// The host's side of section 3, the same for both carriers: a client of another version gets the host's preamble
/// so it can tell its user which end needs updating, then the connection closes. A client of this version gets the
/// preamble and the host's bottle.
async fn host_preamble<R, W>(reader: &mut R, writer: &mut W) -> Result<(), Error>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut peer = [0u8; 4];
    reader.read_exact(&mut peer).await?;
    let checked = wire::check_preamble(peer);
    if let Err(wire::Error::UnsupportedVersion(_)) = checked {
        writer.write_all(&PREAMBLE).await?;
        writer.shutdown().await?;
    }
    checked?;
    writer.write_all(&PREAMBLE).await?;
    writer.write_all(&Frame::bottle(BOTTLE)?.encode()).await?;
    writer.flush().await?;
    Ok(())
}

/// Connects over a caller-managed overlay `quinn::Endpoint` (such as an embedded Tailnet WireGuard socket).
pub(crate) async fn connect_overlay(
    endpoint: quinn::Endpoint,
    remote: SocketAddr,
    config: Arc<rustls::ClientConfig>,
) -> Result<Connection, Error> {
    quic::handshake_on(endpoint, remote, config).await?.finish().await
}

/// Connects to a host by both carriers at once, on the same address and port: QUIC gets `QUIC_HEAD_START`, then the
/// first carrier whose TLS handshake finished is kept, QUIC if both have.
pub async fn connect(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    let mut quic = pin!(quic::handshake(address, config.clone()));
    let mut stream = pin!(stream::tcp_handshake(address, config));
    let mut head_start = pin!(tokio::time::sleep(QUIC_HEAD_START));
    let mut head_started = false;
    let mut quic_result = None;
    let mut stream_result = None;
    loop {
        tokio::select! {
            biased;
            result = &mut quic, if quic_result.is_none() => quic_result = Some(result),
            result = &mut stream, if stream_result.is_none() => stream_result = Some(result),
            () = &mut head_start, if !head_started => head_started = true,
        }
        match (quic_result.take(), stream_result.take()) {
            (Some(Ok(handshake)), _) => return handshake.finish().await,
            (failed_quic, Some(Ok(handshake))) if head_started || failed_quic.is_some() => {
                return handshake.finish().await;
            }
            (Some(Err(quic)), Some(Err(stream))) => {
                return Err(Error::Unreachable { quic: Box::new(quic), stream: Box::new(stream) });
            }
            (quic, stream) => {
                quic_result = quic;
                stream_result = stream;
            }
        }
    }
}

/// A host's port: TCP and UDP on the same port number, both handed to the same admission.
pub struct Listener {
    address: SocketAddr,
    connections: mpsc::Receiver<Connection>,
    server: quinn::ServerConfig,
    handoff: mpsc::Sender<Connection>,
    _tasks: Tasks,
}

impl Listener {
    /// Binds TCP to `address`, then UDP to the same address and port (the one TCP got, if `address` asked for 0).
    pub async fn bind(address: SocketAddr, config: Arc<rustls::ServerConfig>) -> Result<Self, Error> {
        let tcp = TcpListener::bind(address).await?;
        let address = tcp.local_addr()?;
        let server = quic::server_config(config.clone())?;
        let endpoint = quinn::Endpoint::server(server.clone(), address)?;
        let (sender, connections) = mpsc::channel(QUEUE);
        let handles = vec![
            tokio::spawn(stream::serve(tcp, config, sender.clone())),
            tokio::spawn(quic::serve(endpoint, sender.clone())),
        ];
        Ok(Listener { address, connections, server, handoff: sender, _tasks: Tasks { handles, quic: None } })
    }

    #[cfg(test)]
    pub(crate) fn virtual_only(config: Arc<rustls::ServerConfig>) -> Result<Self, Error> {
        let server = quic::server_config(config)?;
        let (sender, connections) = mpsc::channel(QUEUE);
        let address = SocketAddr::from((std::net::Ipv4Addr::LOCALHOST, PORT));
        Ok(Listener { address, connections, server, handoff: sender, _tasks: Tasks { handles: Vec::new(), quic: None } })
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.address
    }

    /// Answers ICE from clients of this listener, without holding the listener itself: `accept` takes `&mut self` and
    /// may wait a long time.
    pub fn answerer(&self) -> Answerer {
        Answerer { server: self.server.clone(), handoff: self.handoff.clone() }
    }

    /// The next client past TLS and the preamble, by either carrier. Clients that fail either, or take longer than
    /// `HANDSHAKE_TIMEOUT`, are dropped.
    pub async fn accept(&mut self) -> Option<Connection> {
        self.connections.recv().await
    }
}

/// Hands ICE paths to a `Listener`'s admission. Must be called inside a tokio runtime.
#[derive(Clone)]
pub struct Answerer {
    server: quinn::ServerConfig,
    handoff: mpsc::Sender<Connection>,
}

impl Answerer {
    /// Answers a client that reached this host through ICE, in the background: the path is checked as the controlled
    /// side, then the connection comes out of the listener's `accept` like any other, past the same admission. The
    /// receiver gets the selected pair once the connection is handed on, or the error that ended the attempt.
    pub fn answer(&self, agent: IceAgent, remote_ufrag: String, remote_pwd: String) -> oneshot::Receiver<Result<String, Error>> {
        let server = self.server.clone();
        let handoff = self.handoff.clone();
        let (reporter, outcome) = oneshot::channel();
        tokio::spawn(async move {
            let result: Result<String, Error> = async {
                let path = agent.accept(remote_ufrag, remote_pwd).await?;
                let pair = path.pair().to_owned();
                path.answer(server, handoff).await?;
                Ok(pair)
            }
            .await;
            let _ = reporter.send(result);
        });
        outcome
    }

    /// Accepts incoming QUIC sessions from an overlay socket (such as Tailnet UDP `:5988`) into this listener's
    /// admission queue until either `socket` or the listener closes.
    pub(crate) fn serve_overlay<F>(&self, socket: Arc<dyn quinn::AsyncUdpSocket>, path_for: F) -> Result<JoinHandle<()>, Error>
    where
        F: Fn(SocketAddr) -> PathKind + Send + Sync + 'static,
    {
        let runtime = quinn::default_runtime().ok_or_else(|| Error::QuicConfig("no async runtime".into()))?;
        let ep = quinn::Endpoint::new_with_abstract_socket(
            quinn::EndpointConfig::default(),
            Some(self.server.clone()),
            socket,
            runtime,
        )?;
        let handoff = self.handoff.clone();
        let path_for = Arc::new(path_for);
        Ok(tokio::spawn(async move {
            loop {
                tokio::select! {
                    incoming = ep.accept() => {
                        let Some(incoming) = incoming else { break };
                        let (ep_c, tx, pf) = (ep.clone(), handoff.clone(), path_for.clone());
                        tokio::spawn(take_in(
                            async move {
                                let mut conn = quic::accept(incoming, ep_c).await?;
                                conn.path = pf(conn.address);
                                Ok(conn)
                            },
                            tx,
                        ));
                    }
                    () = handoff.closed() => {
                        ep.close(quinn::VarInt::from_u32(0), b"listener closed");
                        break;
                    }
                }
            }
        }))
    }
}

/// Runs a host's handshake for one client, giving up after `HANDSHAKE_TIMEOUT`, and hands the connection on. The
/// other limits of section 6 are the session layer's, which knows whom it let in: at most 32 connections not yet let
/// in, 4 from one address, and 5 minutes to be let in.
async fn take_in<F>(handshake: F, connections: mpsc::Sender<Connection>) -> Result<(), Error>
where
    F: Future<Output = Result<Connection, Error>>,
{
    let connection = tokio::time::timeout(HANDSHAKE_TIMEOUT, handshake)
        .await
        .map_err(|_| Error::HandshakeTimeout(HANDSHAKE_TIMEOUT))??;
    connections.send(connection).await.map_err(|_| Error::Closed)
}
