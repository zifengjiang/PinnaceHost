//! TURN-over-TLS (`turns`) transport adapter per RFC 5389/8489 & RFC 5766/8656.
//!
//! Frames STUN and ChannelData messages onto a WebPKI-verified TLS 1.3/TCP stream and exposes the result as a
//! `webrtc_util::Conn` so `turn::client::Client` produces standard UDP relay candidates (`CandidateType::Relay`) when
//! UDP STUN/TURN is blocked.

use std::collections::{HashMap, HashSet};
use std::io;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use bytes::{Buf, Bytes, BytesMut};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, RootCertStore};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{Mutex as AsyncMutex, Semaphore, mpsc, oneshot, watch};
use tokio::task::{JoinHandle, JoinSet};
use tokio_rustls::TlsConnector;
use webrtc_ice::agent::Agent;
use webrtc_ice::candidate::candidate_base::CandidateBaseConfig;
use webrtc_ice::candidate::candidate_relay::CandidateRelayConfig;
use webrtc_ice::candidate::Candidate;
use webrtc_util::Conn;

const COMPONENT_RTP: u16 = 1;
const STUN_HEADER_LEN: usize = 20;
const STUN_MAGIC_COOKIE: [u8; 4] = [0x21, 0x12, 0xA4, 0x42];
const CHANNEL_DATA_HEADER_LEN: usize = 4;
const READ_CHUNK_LEN: usize = 16 * 1024;
const MAX_FRAME_BUFFER_LEN: usize = 256 * 1024;
const CHANNEL_QUEUE: usize = 256;

const MAX_CONCURRENT_TLS_DIALS: usize = 4;
const MAX_ADDRS_PER_PORT: usize = 4;
const DNS_TIMEOUT: Duration = Duration::from_millis(1000);
const ADDR_STAGGER: Duration = Duration::from_millis(250);
const PORT_FALLBACK_HEAD_START: Duration = Duration::from_millis(400);
const ENDPOINT_ATTEMPT_TIMEOUT: Duration = Duration::from_millis(3500);
const TLS_TURN_RTO_MS: u16 = 800;

static WEBPKI_TLS_CONFIG: LazyLock<Arc<ClientConfig>> = LazyLock::new(|| {
    let provider = crate::tls::webpki_provider();
    let roots = RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
    Arc::new(
        ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .expect("ring TLS versions")
            .with_root_certificates(roots)
            .with_no_client_auth(),
    )
});

pub(super) fn webpki_tls_config() -> Arc<ClientConfig> {
    Arc::clone(&WEBPKI_TLS_CONFIG)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct TlsTurnTarget {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub credential: String,
}

#[derive(Debug, Clone)]
struct TlsTurnGroup {
    host: String,
    ports: Vec<u16>,
    username: String,
    credential: String,
}

/// Parses one complete STUN or ChannelData frame from `buf`, returning `Some((wire_len, emit_len))` where `wire_len`
/// includes any RFC 5766 §11.5 4-byte ChannelData padding and `emit_len` is the unpadded message length for `turn`.
fn parse_next_frame(buf: &[u8]) -> io::Result<Option<(usize, usize)>> {
    if buf.is_empty() {
        return Ok(None);
    }
    match buf[0] & 0xC0 {
        0x00 => {
            if buf.len() < STUN_HEADER_LEN {
                return Ok(None);
            }
            if buf[4..8] != STUN_MAGIC_COOKIE {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid STUN magic cookie on TURN TLS stream"));
            }
            let payload_len = usize::from(u16::from_be_bytes([buf[2], buf[3]]));
            if payload_len % 4 != 0 {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "unaligned STUN length on TURN TLS stream"));
            }
            let total_len = STUN_HEADER_LEN + payload_len;
            if buf.len() < total_len {
                return Ok(None);
            }
            Ok(Some((total_len, total_len)))
        }
        0x40 => {
            if buf.len() < CHANNEL_DATA_HEADER_LEN {
                return Ok(None);
            }
            let payload_len = usize::from(u16::from_be_bytes([buf[2], buf[3]]));
            let unpadded_len = CHANNEL_DATA_HEADER_LEN + payload_len;
            let padded_len = (unpadded_len + 3) & !3;
            if buf.len() < padded_len {
                return Ok(None);
            }
            Ok(Some((padded_len, unpadded_len)))
        }
        _ => Err(io::Error::new(io::ErrorKind::InvalidData, "invalid TURN TLS frame prefix")),
    }
}

/// Validates an outbound STUN or ChannelData message and ensures RFC 5766 §11.5 4-byte padding on TCP/TLS.
fn prepare_outbound_frame(buf: &[u8]) -> io::Result<Bytes> {
    if buf.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "empty TURN TLS frame"));
    }
    match buf[0] & 0xC0 {
        0x00 => {
            if buf.len() < STUN_HEADER_LEN || buf[4..8] != STUN_MAGIC_COOKIE {
                return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid outbound STUN frame"));
            }
            let payload_len = usize::from(u16::from_be_bytes([buf[2], buf[3]]));
            if payload_len % 4 != 0 || buf.len() != STUN_HEADER_LEN + payload_len {
                return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid outbound STUN frame length"));
            }
            Ok(Bytes::copy_from_slice(buf))
        }
        0x40 => {
            if buf.len() < CHANNEL_DATA_HEADER_LEN {
                return Err(io::Error::new(io::ErrorKind::InvalidInput, "truncated ChannelData header"));
            }
            let payload_len = usize::from(u16::from_be_bytes([buf[2], buf[3]]));
            let unpadded_len = CHANNEL_DATA_HEADER_LEN + payload_len;
            let padded_len = (unpadded_len + 3) & !3;
            if buf.len() == padded_len {
                Ok(Bytes::copy_from_slice(buf))
            } else if buf.len() == unpadded_len {
                let mut padded = Vec::with_capacity(padded_len);
                padded.extend_from_slice(buf);
                padded.resize(padded_len, 0);
                Ok(Bytes::from(padded))
            } else {
                Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid outbound ChannelData length"))
            }
        }
        _ => Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid outbound TURN TLS frame prefix")),
    }
}

struct OutboundWrite {
    wire: Bytes,
    caller_len: usize,
    ack: oneshot::Sender<io::Result<usize>>,
}

/// A `webrtc_util::Conn` adapter framing STUN and ChannelData messages over a stream (TLS/TCP in production, duplex in
/// tests). Dedicated reader/writer tasks ensure concurrent `send_to` calls never interleave or tear mid-frame.
pub(crate) struct TurnTlsConn {
    local_addr: SocketAddr,
    peer_addr: SocketAddr,
    closed: AtomicBool,
    shutdown: watch::Sender<bool>,
    inbound_rx: AsyncMutex<mpsc::Receiver<io::Result<Bytes>>>,
    outbound_tx: mpsc::Sender<OutboundWrite>,
    tasks: Mutex<Vec<JoinHandle<()>>>,
}

impl TurnTlsConn {
    pub(crate) fn from_stream<S>(stream: S, local_addr: SocketAddr, peer_addr: SocketAddr) -> Arc<Self>
    where
        S: AsyncRead + AsyncWrite + Send + 'static,
    {
        let (read_half, write_half) = tokio::io::split(stream);
        let (shutdown, reader_shutdown) = watch::channel(false);
        let writer_shutdown = reader_shutdown.clone();
        let (inbound_tx, inbound_rx) = mpsc::channel(CHANNEL_QUEUE);
        let (outbound_tx, outbound_rx) = mpsc::channel(CHANNEL_QUEUE);

        let reader_handle = tokio::spawn(run_reader(
            read_half,
            inbound_tx,
            reader_shutdown,
            shutdown.clone(),
        ));
        let writer_handle = tokio::spawn(run_writer(
            write_half,
            outbound_rx,
            writer_shutdown,
            shutdown.clone(),
        ));

        Arc::new(TurnTlsConn {
            local_addr,
            peer_addr,
            closed: AtomicBool::new(false),
            shutdown,
            inbound_rx: AsyncMutex::new(inbound_rx),
            outbound_tx,
            tasks: Mutex::new(vec![reader_handle, writer_handle]),
        })
    }

    pub(crate) fn shutdown_sync(&self) {
        self.closed.store(true, Ordering::Release);
        let _ = self.shutdown.send(true);
        let mut tasks = self.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        for handle in tasks.drain(..) {
            handle.abort();
        }
    }
}

impl Drop for TurnTlsConn {
    fn drop(&mut self) {
        self.shutdown_sync();
    }
}

async fn run_reader<R: AsyncRead + Unpin>(
    mut reader: R,
    inbound_tx: mpsc::Sender<io::Result<Bytes>>,
    mut shutdown_rx: watch::Receiver<bool>,
    shutdown_tx: watch::Sender<bool>,
) {
    let mut buffer = BytesMut::with_capacity(READ_CHUNK_LEN);
    loop {
        if *shutdown_rx.borrow() {
            break;
        }
        loop {
            match parse_next_frame(&buffer) {
                Ok(Some((wire_len, emit_len))) => {
                    let frame = Bytes::copy_from_slice(&buffer[..emit_len]);
                    buffer.advance(wire_len);
                    let send_ok = tokio::select! {
                        biased;
                        res = shutdown_rx.changed() => {
                            let _ = res;
                            false
                        }
                        sent = inbound_tx.send(Ok(frame)) => sent.is_ok(),
                    };
                    if !send_ok {
                        let _ = shutdown_tx.send(true);
                        return;
                    }
                }
                Ok(None) => break,
                Err(err) => {
                    let _ = inbound_tx.try_send(Err(err));
                    let _ = shutdown_tx.send(true);
                    return;
                }
            }
        }
        if buffer.len() > MAX_FRAME_BUFFER_LEN {
            let _ = inbound_tx.try_send(Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "TURN TLS frame exceeds buffer limit",
            )));
            let _ = shutdown_tx.send(true);
            return;
        }
        let read_res = tokio::select! {
            biased;
            res = shutdown_rx.changed() => {
                let _ = res;
                return;
            }
            res = reader.read_buf(&mut buffer) => res,
        };
        match read_res {
            Ok(0) => {
                let _ = inbound_tx.try_send(Err(io::Error::new(io::ErrorKind::UnexpectedEof, "TURN TLS EOF")));
                let _ = shutdown_tx.send(true);
                return;
            }
            Ok(_) => {}
            Err(err) => {
                let _ = inbound_tx.try_send(Err(err));
                let _ = shutdown_tx.send(true);
                return;
            }
        }
    }
}

async fn run_writer<W: AsyncWrite + Unpin>(
    mut writer: W,
    mut outbound_rx: mpsc::Receiver<OutboundWrite>,
    mut shutdown_rx: watch::Receiver<bool>,
    shutdown_tx: watch::Sender<bool>,
) {
    loop {
        let first = tokio::select! {
            biased;
            res = shutdown_rx.changed() => {
                let _ = res;
                break;
            }
            item = outbound_rx.recv() => match item {
                Some(item) => item,
                None => break,
            }
        };
        let mut acks = Vec::with_capacity(8);
        let mut pending = Some(first);
        let mut write_err: Option<io::Error> = None;

        while let Some(item) = pending.take() {
            if let Err(err) = writer.write_all(&item.wire).await {
                let _ = item.ack.send(Err(io::Error::new(err.kind(), err.to_string())));
                write_err = Some(err);
                break;
            }
            acks.push((item.ack, item.caller_len));
            if acks.len() < 16 {
                pending = outbound_rx.try_recv().ok();
            }
        }

        if let Some(err) = write_err {
            for (ack, _) in acks {
                let _ = ack.send(Err(io::Error::new(err.kind(), err.to_string())));
            }
            let _ = shutdown_tx.send(true);
            break;
        }

        match writer.flush().await {
            Ok(()) => {
                for (ack, len) in acks {
                    let _ = ack.send(Ok(len));
                }
            }
            Err(err) => {
                for (ack, _) in acks {
                    let _ = ack.send(Err(io::Error::new(err.kind(), err.to_string())));
                }
                let _ = shutdown_tx.send(true);
                break;
            }
        }
    }
    let _ = writer.shutdown().await;
}

#[async_trait]
impl Conn for TurnTlsConn {
    async fn connect(&self, addr: SocketAddr) -> webrtc_util::Result<()> {
        if addr == self.peer_addr {
            Ok(())
        } else {
            Err(io::Error::new(io::ErrorKind::InvalidInput, "TURN TLS socket already connected").into())
        }
    }

    async fn recv(&self, buf: &mut [u8]) -> webrtc_util::Result<usize> {
        self.recv_from(buf).await.map(|(n, _)| n)
    }

    async fn recv_from(&self, buf: &mut [u8]) -> webrtc_util::Result<(usize, SocketAddr)> {
        if self.closed.load(Ordering::Acquire) {
            return Err(io::Error::new(io::ErrorKind::ConnectionAborted, "TURN TLS connection closed").into());
        }
        let item = {
            let mut rx = self.inbound_rx.lock().await;
            rx.recv().await
        };
        match item {
            Some(Ok(frame)) => {
                if frame.len() > buf.len() {
                    return Err(io::Error::new(io::ErrorKind::InvalidInput, "short buffer for TURN TLS frame").into());
                }
                buf[..frame.len()].copy_from_slice(&frame);
                Ok((frame.len(), self.peer_addr))
            }
            Some(Err(err)) => Err(err.into()),
            None => Err(io::Error::new(io::ErrorKind::ConnectionAborted, "TURN TLS connection closed").into()),
        }
    }

    async fn send(&self, buf: &[u8]) -> webrtc_util::Result<usize> {
        self.send_to(buf, self.peer_addr).await
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> webrtc_util::Result<usize> {
        if self.closed.load(Ordering::Acquire) {
            return Err(io::Error::new(io::ErrorKind::ConnectionAborted, "TURN TLS connection closed").into());
        }
        if target != self.peer_addr {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "target does not match TURN TLS peer").into());
        }
        let wire = prepare_outbound_frame(buf)?;
        let (ack_tx, ack_rx) = oneshot::channel();
        self.outbound_tx
            .send(OutboundWrite { wire, caller_len: buf.len(), ack: ack_tx })
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "TURN TLS writer closed"))?;
        let n = ack_rx
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "TURN TLS writer closed"))??;
        Ok(n)
    }

    fn local_addr(&self) -> webrtc_util::Result<SocketAddr> {
        Ok(self.local_addr)
    }

    fn remote_addr(&self) -> Option<SocketAddr> {
        Some(self.peer_addr)
    }

    async fn close(&self) -> webrtc_util::Result<()> {
        self.shutdown_sync();
        Ok(())
    }

    fn as_any(&self) -> &(dyn std::any::Any + Send + Sync) {
        self
    }
}

/// Ensures an abandoned or failed TURN-over-TLS allocation closes its socket and client immediately without waiting for
/// background tasks to observe cancellation.
struct ClientCleanupGuard {
    conn: Option<Arc<TurnTlsConn>>,
    client: Option<Arc<turn::client::Client>>,
    relay_conn: Option<Arc<dyn Conn + Send + Sync>>,
}

impl ClientCleanupGuard {
    fn new(conn: Arc<TurnTlsConn>) -> Self {
        ClientCleanupGuard { conn: Some(conn), client: None, relay_conn: None }
    }

    fn disarm(&mut self) {
        self.conn = None;
        self.client = None;
        self.relay_conn = None;
    }
}

impl Drop for ClientCleanupGuard {
    fn drop(&mut self) {
        if let Some(conn) = self.conn.take() {
            conn.shutdown_sync();
        }
        let relay_conn = self.relay_conn.take();
        let client = self.client.take();
        if (relay_conn.is_some() || client.is_some())
            && let Ok(rt) = tokio::runtime::Handle::try_current()
        {
            rt.spawn(async move {
                if let Some(relay_conn) = relay_conn {
                    let _ = relay_conn.close().await;
                }
                if let Some(client) = client {
                    let _ = client.close().await;
                }
            });
        }
    }
}

fn group_targets(targets: Vec<TlsTurnTarget>) -> Vec<TlsTurnGroup> {
    let mut groups: Vec<TlsTurnGroup> = Vec::new();
    let mut by_key: HashMap<(String, String, String), usize> = HashMap::new();
    for target in targets {
        let key = (target.host.to_ascii_lowercase(), target.username.clone(), target.credential.clone());
        if let Some(&idx) = by_key.get(&key) {
            if !groups[idx].ports.contains(&target.port) {
                groups[idx].ports.push(target.port);
            }
        } else {
            let idx = groups.len();
            by_key.insert(key, idx);
            groups.push(TlsTurnGroup {
                host: target.host,
                ports: vec![target.port],
                username: target.username,
                credential: target.credential,
            });
        }
    }
    groups
}

/// Interleaves IPv4 and IPv6 addresses (Happy Eyeballs order) and caps how many addresses are tried per port.
fn order_addresses<I: IntoIterator<Item = SocketAddr>>(addrs: I) -> Vec<SocketAddr> {
    let mut v4 = Vec::new();
    let mut v6 = Vec::new();
    let mut seen = HashSet::new();
    for addr in addrs {
        if !seen.insert(addr) {
            continue;
        }
        if addr.is_ipv4() { v4.push(addr) } else { v6.push(addr) }
    }
    let mut ordered = Vec::with_capacity((v4.len() + v6.len()).min(MAX_ADDRS_PER_PORT));
    let mut iv4 = v4.into_iter();
    let mut iv6 = v6.into_iter();
    while ordered.len() < MAX_ADDRS_PER_PORT {
        let mut added = false;
        if let Some(a) = iv4.next() {
            ordered.push(a);
            added = true;
            if ordered.len() == MAX_ADDRS_PER_PORT {
                break;
            }
        }
        if let Some(a) = iv6.next() {
            ordered.push(a);
            added = true;
        }
        if !added {
            break;
        }
    }
    ordered
}

/// Gathers TURN-over-TLS relay candidates for `targets` and adds them to `agent`, returning the marshaled candidate
/// lines (`candidate:...`) that were added.
pub(super) async fn gather_tls_relays(
    agent: Arc<Agent>,
    targets: Vec<TlsTurnTarget>,
    tls_config: Arc<ClientConfig>,
) -> Vec<String> {
    let groups = group_targets(targets);
    if groups.is_empty() {
        return Vec::new();
    }
    let semaphore = Arc::new(Semaphore::new(MAX_CONCURRENT_TLS_DIALS));
    let mut set = JoinSet::new();
    for group in groups {
        let sem = Arc::clone(&semaphore);
        let cfg = Arc::clone(&tls_config);
        set.spawn(async move { gather_group(group, cfg, sem).await });
    }
    let mut added = Vec::new();
    while let Some(joined) = set.join_next().await {
        let Ok(Some(candidate)) = joined else { continue };
        let line = format!("candidate:{}", candidate.marshal());
        match agent.add_local_candidate(&candidate).await {
            Ok(()) => added.push(line),
            Err(err) => {
                log::warn!("failed to add TURN TLS candidate: {err}");
                let _ = candidate.close().await;
            }
        }
    }
    added
}

async fn gather_group(
    group: TlsTurnGroup,
    tls_config: Arc<ClientConfig>,
    semaphore: Arc<Semaphore>,
) -> Option<Arc<dyn Candidate + Send + Sync>> {
    let mut ports = group.ports.into_iter();
    let first_port = ports.next()?;
    let remaining_ports: Vec<u16> = ports.collect();

    let mut port_set = JoinSet::new();
    {
        let host = group.host.clone();
        let username = group.username.clone();
        let password = group.credential.clone();
        let cfg = Arc::clone(&tls_config);
        let sem = Arc::clone(&semaphore);
        port_set.spawn(async move { allocate_for_port(&host, first_port, username, password, cfg, sem).await });
    }

    let mut fallback_started = remaining_ports.is_empty();
    let head_start = tokio::time::sleep(PORT_FALLBACK_HEAD_START);
    tokio::pin!(head_start);

    loop {
        tokio::select! {
            biased;
            joined = port_set.join_next() => {
                match joined {
                    Some(Ok(Some(candidate))) => {
                        port_set.abort_all();
                        return Some(candidate);
                    }
                    Some(_) => {
                        if !fallback_started {
                            fallback_started = true;
                            for port in &remaining_ports {
                                let host = group.host.clone();
                                let username = group.username.clone();
                                let password = group.credential.clone();
                                let cfg = Arc::clone(&tls_config);
                                let sem = Arc::clone(&semaphore);
                                let port = *port;
                                port_set.spawn(async move {
                                    allocate_for_port(&host, port, username, password, cfg, sem).await
                                });
                            }
                        } else if port_set.is_empty() {
                            return None;
                        }
                    }
                    None => return None,
                }
            }
            () = &mut head_start, if !fallback_started => {
                fallback_started = true;
                for port in &remaining_ports {
                    let host = group.host.clone();
                    let username = group.username.clone();
                    let password = group.credential.clone();
                    let cfg = Arc::clone(&tls_config);
                    let sem = Arc::clone(&semaphore);
                    let port = *port;
                    port_set.spawn(async move {
                        allocate_for_port(&host, port, username, password, cfg, sem).await
                    });
                }
            }
        }
    }
}

async fn allocate_for_port(
    host: &str,
    port: u16,
    username: String,
    password: String,
    tls_config: Arc<ClientConfig>,
    semaphore: Arc<Semaphore>,
) -> Option<Arc<dyn Candidate + Send + Sync>> {
    let resolved = match tokio::time::timeout(DNS_TIMEOUT, tokio::net::lookup_host((host, port))).await {
        Ok(Ok(addrs)) => order_addresses(addrs),
        Ok(Err(err)) => {
            log::warn!("TURN TLS lookup for {host}:{port} failed: {err}");
            return None;
        }
        Err(_) => {
            log::warn!("TURN TLS lookup for {host}:{port} timed out");
            return None;
        }
    };
    if resolved.is_empty() {
        log::warn!("TURN TLS lookup for {host}:{port} returned no addresses");
        return None;
    }

    let mut attempts = JoinSet::new();
    let mut addrs = resolved.into_iter();

    let spawn_next = |attempts: &mut JoinSet<Option<Arc<dyn Candidate + Send + Sync>>>, addr: SocketAddr| {
        let host = host.to_owned();
        let username = username.clone();
        let password = password.clone();
        let cfg = Arc::clone(&tls_config);
        let sem = Arc::clone(&semaphore);
        attempts.spawn(async move {
            let Ok(_permit) = sem.acquire_owned().await else { return None };
            match tokio::time::timeout(
                ENDPOINT_ATTEMPT_TIMEOUT,
                allocate_on_addr(addr, &host, username, password, cfg),
            )
            .await
            {
                Ok(Ok(candidate)) => Some(candidate),
                Ok(Err(err)) => {
                    log::warn!("TURN TLS allocation at {host} ({addr}) failed: {err}");
                    None
                }
                Err(_) => {
                    log::warn!("TURN TLS allocation at {host} ({addr}) timed out");
                    None
                }
            }
        });
    };

    if let Some(first) = addrs.next() {
        spawn_next(&mut attempts, first);
    }

    let mut next_addr = addrs.next();
    let stagger = tokio::time::sleep(ADDR_STAGGER);
    tokio::pin!(stagger);

    loop {
        tokio::select! {
            biased;
            joined = attempts.join_next() => {
                match joined {
                    Some(Ok(Some(candidate))) => {
                        attempts.abort_all();
                        return Some(candidate);
                    }
                    Some(_) => {
                        if let Some(addr) = next_addr.take() {
                            next_addr = addrs.next();
                            spawn_next(&mut attempts, addr);
                        } else if attempts.is_empty() {
                            return None;
                        }
                    }
                    None => return None,
                }
            }
            () = &mut stagger, if next_addr.is_some() => {
                if let Some(addr) = next_addr.take() {
                    next_addr = addrs.next();
                    spawn_next(&mut attempts, addr);
                }
                stagger.as_mut().reset(tokio::time::Instant::now() + ADDR_STAGGER);
            }
        }
    }
}

async fn allocate_on_addr(
    addr: SocketAddr,
    sni_host: &str,
    username: String,
    password: String,
    tls_config: Arc<ClientConfig>,
) -> Result<Arc<dyn Candidate + Send + Sync>, Box<dyn std::error::Error + Send + Sync>> {
    let server_name = ServerName::try_from(sni_host.to_owned())?;
    let tcp = TcpStream::connect(addr).await?;
    let _ = tcp.set_nodelay(true);
    let local_addr = tcp.local_addr()?;
    let peer_addr = tcp.peer_addr()?;
    let tls = TlsConnector::from(tls_config).connect(server_name, tcp).await?;

    let tls_conn = TurnTlsConn::from_stream(tls, local_addr, peer_addr);
    let mut guard = ClientCleanupGuard::new(Arc::clone(&tls_conn));

    let cfg = turn::client::ClientConfig {
        stun_serv_addr: String::new(),
        turn_serv_addr: peer_addr.to_string(),
        username,
        password,
        realm: String::new(),
        software: String::new(),
        rto_in_ms: TLS_TURN_RTO_MS,
        conn: tls_conn,
        vnet: None,
    };
    let client = Arc::new(turn::client::Client::new(cfg).await?);
    guard.client = Some(Arc::clone(&client));
    client.listen().await?;

    let relay_conn: Arc<dyn Conn + Send + Sync> = Arc::new(client.allocate().await?);
    guard.relay_conn = Some(Arc::clone(&relay_conn));

    let raddr = relay_conn.local_addr()?;
    let candidate = CandidateRelayConfig {
        base_config: CandidateBaseConfig {
            network: "udp".to_owned(),
            address: raddr.ip().to_string(),
            port: raddr.port(),
            component: COMPONENT_RTP,
            conn: Some(relay_conn),
            ..CandidateBaseConfig::default()
        },
        rel_addr: local_addr.ip().to_string(),
        rel_port: local_addr.port(),
        relay_client: Some(client),
    }
    .new_candidate_relay()?;

    guard.disarm();
    Ok(Arc::new(candidate))
}

#[cfg(test)]
mod tests {
    use super::*;
    use stun::attributes::ATTR_USERNAME;
    use stun::message::{BINDING_REQUEST, Message};
    use stun::textattrs::Username;

    fn stun_sample(user: &str) -> Vec<u8> {
        let mut msg = Message::new();
        msg.build(&[Box::new(BINDING_REQUEST), Box::new(Username::new(ATTR_USERNAME, user.to_owned()))])
            .unwrap();
        msg.raw
    }

    fn channel_data_wire(channel: u16, payload: &[u8]) -> Vec<u8> {
        let unpadded = 4 + payload.len();
        let padded = (unpadded + 3) & !3;
        let mut out = Vec::with_capacity(padded);
        out.extend_from_slice(&channel.to_be_bytes());
        out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        out.extend_from_slice(payload);
        out.resize(padded, 0);
        out
    }

    #[tokio::test]
    async fn framing_handles_partial_and_coalesced_reads_and_padding() {
        let (client_io, mut server_io) = tokio::io::duplex(64 * 1024);
        let local: SocketAddr = "127.0.0.1:40000".parse().unwrap();
        let peer: SocketAddr = "127.0.0.1:5349".parse().unwrap();
        let conn = TurnTlsConn::from_stream(client_io, local, peer);

        // Coalesce: STUN message + 1-byte padded ChannelData + 3-byte padded ChannelData + 4-byte unpadded ChannelData,
        // fed across awkward byte boundaries (partial header and partial payload).
        let stun_msg = stun_sample("u");
        let cd1 = channel_data_wire(0x4001, b"a");
        let cd2 = channel_data_wire(0x4002, b"abc");
        let cd3 = channel_data_wire(0x4003, b"wxyz");

        let mut combined = Vec::new();
        combined.extend_from_slice(&stun_msg);
        combined.extend_from_slice(&cd1);
        combined.extend_from_slice(&cd2);
        combined.extend_from_slice(&cd3);

        let writer = tokio::spawn(async move {
            server_io.write_all(&combined[..3]).await.unwrap();
            server_io.flush().await.unwrap();
            tokio::time::sleep(Duration::from_millis(10)).await;
            server_io.write_all(&combined[3..22]).await.unwrap();
            server_io.flush().await.unwrap();
            tokio::time::sleep(Duration::from_millis(10)).await;
            server_io.write_all(&combined[22..]).await.unwrap();
            server_io.flush().await.unwrap();
            server_io
        });

        let mut buf = vec![0u8; 2048];
        let (n, from) = conn.recv_from(&mut buf).await.unwrap();
        assert_eq!(from, peer);
        assert_eq!(&buf[..n], &stun_msg);

        let (n, _) = conn.recv_from(&mut buf).await.unwrap();
        assert_eq!(&buf[..n], &cd1[..5]); // 4-byte header + 1-byte payload (padding stripped)

        let (n, _) = conn.recv_from(&mut buf).await.unwrap();
        assert_eq!(&buf[..n], &cd2[..7]);

        let (n, _) = conn.recv_from(&mut buf).await.unwrap();
        assert_eq!(&buf[..n], &cd3[..8]);

        // Outbound ChannelData with unpadded payload is zero-padded on the wire to a multiple of 4 bytes.
        let mut server_io = writer.await.unwrap();
        let unpadded = [0x40, 0x05, 0x00, 0x02, b'h', b'i'];
        let written = conn.send_to(&unpadded, peer).await.unwrap();
        assert_eq!(written, unpadded.len());
        let mut on_wire = [0u8; 8];
        server_io.read_exact(&mut on_wire).await.unwrap();
        assert_eq!(on_wire, [0x40, 0x05, 0x00, 0x02, b'h', b'i', 0, 0]);

        conn.close().await.unwrap();
    }

    #[tokio::test]
    async fn framing_rejects_malformed_bytes_and_unblocks_on_close() {
        let (client_io, mut server_io) = tokio::io::duplex(4096);
        let local: SocketAddr = "127.0.0.1:40001".parse().unwrap();
        let peer: SocketAddr = "127.0.0.1:5349".parse().unwrap();
        let conn = TurnTlsConn::from_stream(client_io, local, peer);

        // Leading byte 0b11... is invalid in RFC 5766/8656 framing.
        server_io.write_all(&[0xC0, 0x00, 0x00, 0x00]).await.unwrap();
        let mut buf = vec![0u8; 64];
        let err = conn.recv_from(&mut buf).await.unwrap_err();
        assert!(!err.to_string().is_empty());

        // Dropping/closing a quiet connection cancels background tasks cleanly and stops recv_from.
        let (client_io2, _server_io2) = tokio::io::duplex(4096);
        let conn2 = TurnTlsConn::from_stream(client_io2, local, peer);
        let conn2_close = Arc::clone(&conn2);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(20)).await;
            let _ = conn2_close.close().await;
        });
        assert!(conn2.recv_from(&mut buf).await.is_err());
        assert!(conn2.send_to(&stun_sample("x"), peer).await.is_err());
    }
}
