//! Section 11: the path ICE finds, and QUIC over it. webrtc-ice gathers candidates and checks pairs; the selected pair
//! becomes a socket that quinn runs on, with the same TLS, ALPN and preambles as on a listening port, kept open across
//! sessions while ICE consent holds so checks and reconnects reuse the punched tunnel.

use std::collections::{HashMap, HashSet};
use std::fmt::{self, Debug, Formatter};
use std::io::{self, IoSliceMut};
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex, PoisonError, Weak};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, EndpointConfig, UdpPoller};
use stun::agent::TransactionId;
use stun::message::{BINDING_REQUEST, Getter, Message};
use stun::xoraddr::XorMappedAddress;
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::Instant;
use webrtc_ice::agent::Agent;
use webrtc_ice::agent::agent_config::AgentConfig;
use webrtc_ice::candidate::candidate_base::{CandidateBaseConfig, unmarshal_candidate};
use webrtc_ice::candidate::candidate_peer_reflexive::CandidatePeerReflexiveConfig;
use webrtc_ice::candidate::candidate_server_reflexive::CandidateServerReflexiveConfig;
use webrtc_ice::candidate::{Candidate, CandidateType};
use webrtc_ice::mdns::MulticastDnsMode;
use webrtc_ice::network_type::NetworkType;
use webrtc_ice::state::ConnectionState;
use webrtc_ice::url::{ProtoType, SchemeType, Url};
use webrtc_util::Conn;

use super::{Connection, Error, PathKind, QUEUE, quic, turn_tls};

const ICE_TIMEOUT: Duration = Duration::from_secs(30);
const GATHER_TIMEOUT: Duration = Duration::from_millis(2500);
const CACHED_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(2);
/// Binding requests to a STUN server that hasn't answered go out again at these offsets from the first.
const STUN_RESENDS: [Duration; 3] = [Duration::ZERO, Duration::from_millis(250), Duration::from_millis(600)];
/// Two answers classify the NAT at once; with one answer, wait at most `STUN_SETTLE` for a second.
const STUN_SETTLE: Duration = Duration::from_millis(400);
const STUN_DEADLINE: Duration = Duration::from_millis(1200);
/// The sockets sprayed toward a peer's server-reflexive candidate: one file descriptor each. Against M = 128 mapped
/// ports among N = 64512, a round of K = 512 random probes hits with 1 - e^(-MK/N), about 64%; four rounds about 98%.
const SPRAY_SOCKETS: usize = 128;
/// Probes from a server-reflexive candidate: rounds of distinct random ports, `PROBE_BATCH` every `PROBE_INTERVAL`, so a
/// round takes about a second, paced below gateways' flood protection.
const PROBE_ROUND: usize = 512;
const PROBE_ROUNDS: usize = 8;
const PROBE_BATCH: usize = 4;
const PROBE_INTERVAL: Duration = Duration::from_millis(8);
/// Every unprivileged port: a carrier NAT that allocates port blocks may map a subscriber anywhere. 4500 (IPsec NAT
/// traversal) is left out.
const PROBE_PORTS: std::ops::RangeInclusive<u16> = 1024..=65_535;
/// While punching, the peer's relay candidates wait this long: selection is final, and webrtc-ice would nominate a
/// relayed pair 2 s into the checks, before the probes have had their rounds.
const RELAY_DELAY: Duration = Duration::from_secs(4);
/// The RTP component: QUIC runs over the one component ICE checks here.
const COMPONENT: u16 = 1;
/// Larger than any datagram, so none is cut short on its way from the agent.
const DATAGRAM: usize = 65_536;

struct CachedPath {
    agent: Weak<Agent>,
    endpoint: quinn::Endpoint,
    remote: SocketAddr,
    kind: PathKind,
}

static CACHED_PATHS: LazyLock<Mutex<HashMap<String, CachedPath>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

/// Opens a new QUIC session over the ICE tunnel cached for `host_key`, evicting it if it no longer answers.
pub async fn connect_cached(host_key: &str, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    let (agent, ep, remote, kind) = {
        let paths = CACHED_PATHS.lock().unwrap_or_else(PoisonError::into_inner);
        let cached = paths.get(host_key).ok_or(Error::Closed)?;
        (cached.agent.clone(), cached.endpoint.clone(), cached.remote, cached.kind)
    };
    let attempt = async {
        let handshake = tokio::time::timeout(CACHED_HANDSHAKE_TIMEOUT, quic::handshake_on(ep, remote, config))
            .await
            .map_err(|_| Error::HandshakeTimeout(CACHED_HANDSHAKE_TIMEOUT))??;
        let mut connection = handshake.finish().await?;
        connection.path = kind;
        Ok(connection)
    }
    .await;
    if attempt.is_err() {
        let mut paths = CACHED_PATHS.lock().unwrap_or_else(PoisonError::into_inner);
        if paths.get(host_key).is_some_and(|cached| Weak::ptr_eq(&cached.agent, &agent))
            && let Some(removed) = paths.remove(host_key)
        {
            removed.endpoint.close(quinn::VarInt::from_u32(0), b"unreachable");
        }
    }
    attempt
}

/// A STUN or TURN server from an `iceServers` list, one URL each. Empty `username` and `credential` mean none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IceServer {
    pub url: String,
    pub username: String,
    pub credential: String,
}

/// How a side's NAT maps its sockets, from the mappings STUN servers saw: `Independent` when they all saw the same one,
/// `Dependent` when they saw different ones, `Unknown` with fewer than two answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mapping {
    Independent,
    Dependent,
    Unknown,
}

struct AbortOnDrop(Option<JoinHandle<Vec<String>>>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

/// One side's agent for one attempt: gather candidates, exchange them and the credentials, then `dial` or accept.
pub struct IceAgent {
    agent: Closing,
    gathered: mpsc::UnboundedReceiver<Option<String>>,
    tls_turn: AbortOnDrop,
    mapping: Mapping,
    /// This side's server-reflexive candidate, on the socket its mapping was found with.
    reflexive: Option<String>,
}

impl IceAgent {
    /// Starts gathering host and relay candidates, then maps the NAT with the STUN servers: the socket that asked them
    /// becomes this side's server-reflexive candidate. Loopback addresses are candidates only for tests.
    pub async fn gather(servers: &[IceServer], include_loopback: bool) -> Result<Self, Error> {
        Self::gather_inner(servers, include_loopback, turn_tls::webpki_tls_config()).await
    }

    async fn gather_inner(
        servers: &[IceServer],
        include_loopback: bool,
        tls_config: Arc<rustls::ClientConfig>,
    ) -> Result<Self, Error> {
        let (stun, urls, tls_targets) = split_servers(servers)?;
        let candidate_types = if urls.is_empty() && tls_targets.is_empty() {
            vec![CandidateType::Host]
        } else {
            vec![CandidateType::Host, CandidateType::Relay]
        };
        let agent = Closing(Arc::new(
            Agent::new(AgentConfig {
                urls,
                candidate_types,
                network_types: vec![NetworkType::Udp4, NetworkType::Udp6],
                multicast_dns_mode: MulticastDnsMode::Disabled,
                include_loopback,
                check_interval: Duration::from_millis(50),
                srflx_acceptance_min_wait: Some(Duration::from_millis(100)),
                prflx_acceptance_min_wait: Some(Duration::from_millis(200)),
                ..Default::default()
            })
            .await?,
        ));
        let (sender, gathered) = mpsc::unbounded_channel();
        agent.0.on_candidate(Box::new(move |candidate| {
            // Only host and relay lines go out: the server-reflexive candidates are made here, from their own socket.
            if candidate.as_ref().is_none_or(|candidate| matches!(candidate.candidate_type(), CandidateType::Host | CandidateType::Relay)) {
                let _ = sender.send(candidate.map(|candidate| format!("candidate:{}", candidate.marshal())));
            }
            Box::pin(std::future::ready(()))
        }));
        agent.0.gather_candidates()?;
        let tls_turn = AbortOnDrop((!tls_targets.is_empty()).then(|| {
            tokio::spawn(turn_tls::gather_tls_relays(Arc::clone(&agent.0), tls_targets, tls_config))
        }));
        let (mapping, reflexive) = map_nat(&agent.0, &stun).await?;
        Ok(IceAgent { agent, gathered, tls_turn, mapping, reflexive })
    }

    /// The candidates gathered, each once, until gathering finishes or `GATHER_TIMEOUT` passes. Lines are in the SDP
    /// form of section 11, `candidate:` included.
    pub async fn candidates(&mut self) -> Vec<String> {
        let mut found: Vec<String> = self.reflexive.iter().cloned().collect();
        let mut seen: HashSet<String> = found.iter().cloned().collect();
        let mut push_unique = |line: String| {
            if seen.insert(line.clone()) {
                found.push(line);
            }
        };

        let mut gathered_done = false;
        let mut tls_turn = self.tls_turn.0.take();
        let deadline = Instant::now() + GATHER_TIMEOUT;

        let _ = tokio::time::timeout_at(deadline, async {
            loop {
                if gathered_done && tls_turn.is_none() {
                    break;
                }
                tokio::select! {
                    item = self.gathered.recv(), if !gathered_done => match item {
                        Some(Some(candidate)) => push_unique(candidate),
                        Some(None) | None => gathered_done = true,
                    },
                    joined = async {
                        match tls_turn.as_mut() {
                            Some(handle) => handle.await,
                            None => std::future::pending().await,
                        }
                    }, if tls_turn.is_some() => {
                        tls_turn = None;
                        if let Ok(lines) = joined {
                            for line in lines {
                                push_unique(line);
                            }
                        }
                    }
                }
            }
        })
        .await;

        if let Some(handle) = tls_turn.take() {
            handle.abort();
        }
        while let Ok(Some(candidate)) = self.gathered.try_recv() {
            push_unique(candidate);
        }
        found
    }

    pub fn mapping(&self) -> Mapping {
        self.mapping
    }

    pub async fn credentials(&self) -> (String, String) {
        self.agent.0.get_local_user_credentials().await
    }

    /// Adds the other side's candidates and mapping. Where one side's NAT is symmetric and the other's is not, they
    /// punch by birthday collision: the symmetric side sprays sockets toward the other's server-reflexive candidate,
    /// and the other side probes random ports (see `spray` and `probe_peer`); the relay candidates wait meanwhile.
    pub async fn add_remote(&self, candidates: &[String], peer: Mapping) -> Result<(), Error> {
        let remotes = candidates
            .iter()
            .map(|candidate| {
                let raw = candidate.strip_prefix("candidate:").unwrap_or(candidate);
                Ok::<_, Error>(Arc::new(unmarshal_candidate(raw)?) as Arc<dyn Candidate + Send + Sync>)
            })
            .collect::<Result<Vec<_>, _>>()?;
        let punching = matches!(
            (self.mapping, peer),
            (Mapping::Dependent, Mapping::Independent) | (Mapping::Independent, Mapping::Dependent)
        );
        let (relays, direct): (Vec<_>, Vec<_>) =
            remotes.into_iter().partition(|remote| punching && remote.candidate_type() == CandidateType::Relay);
        direct.iter().try_for_each(|remote| self.agent.0.add_remote_candidate(remote))?;
        match (self.mapping, peer) {
            (Mapping::Dependent, Mapping::Independent) => self.spray().await?,
            (Mapping::Independent, Mapping::Dependent) => self.probe_peer(&direct),
            (ours, theirs) => log::info!("NAT {ours:?} with {theirs:?}: no birthday punching"),
        }
        if !relays.is_empty() {
            let agent = Arc::downgrade(&self.agent.0);
            tokio::spawn(async move {
                tokio::time::sleep(RELAY_DELAY).await;
                let Some(agent) = agent.upgrade().filter(|agent| agent.get_selected_candidate_pair().is_none()) else { return };
                log::info!("no punched pair after {RELAY_DELAY:?}: adding the peer's {} relay candidates", relays.len());
                relays.iter().for_each(|relay| {
                    let _ = agent.add_remote_candidate(relay);
                });
            });
        }
        Ok(())
    }

    /// The controlling side: checks until a pair is selected, then runs QUIC over it as the client and caches the tunnel.
    pub async fn dial(self, remote_ufrag: String, remote_pwd: String, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
        let (_cancel, cancel) = mpsc::channel(1);
        let conn = tokio::time::timeout(ICE_TIMEOUT, self.agent.0.dial(cancel, remote_ufrag, remote_pwd))
            .await
            .map_err(|_| Error::IceTimeout(ICE_TIMEOUT))??;
        IcePath::new(self.agent, conn)?.connect(config).await
    }

    /// The controlled side: waits for the pair the controlling side selects.
    pub(super) async fn accept(self, remote_ufrag: String, remote_pwd: String) -> Result<IcePath, Error> {
        let (_cancel, cancel) = mpsc::channel(1);
        let conn = tokio::time::timeout(ICE_TIMEOUT, self.agent.0.accept(cancel, remote_ufrag, remote_pwd))
            .await
            .map_err(|_| Error::IceTimeout(ICE_TIMEOUT))??;
        IcePath::new(self.agent, conn)
    }

    /// Opens a socket per port the symmetric NAT may map: each is a local peer-reflexive candidate, whose checks toward
    /// the peer's server-reflexive candidate open this NAT's mappings toward it. The peer's probes then reach one.
    async fn spray(&self) -> Result<(), Error> {
        raise_open_files();
        for _ in 0..SPRAY_SOCKETS {
            let socket = UdpSocket::bind("0.0.0.0:0").await?;
            let port = socket.local_addr()?.port();
            let candidate: Arc<dyn Candidate + Send + Sync> = Arc::new(
                CandidatePeerReflexiveConfig {
                    base_config: CandidateBaseConfig {
                        candidate_id: String::new(),
                        network: "udp".to_owned(),
                        address: "0.0.0.0".to_owned(),
                        port,
                        component: COMPONENT,
                        priority: 0,
                        foundation: String::new(),
                        conn: Some(Arc::new(socket)),
                        initialized_ch: None,
                    },
                    rel_addr: "0.0.0.0".to_owned(),
                    rel_port: 0,
                }
                .new_candidate_peer_reflexive()?,
            );
            self.agent.0.add_local_candidate(&candidate).await?;
        }
        log::info!("sprayed {SPRAY_SOCKETS} sockets toward the peer's server-reflexive candidate");
        Ok(())
    }

    /// Probes the symmetric peer's ports from this side's server-reflexive candidate, once the checks start.
    fn probe_peer(&self, remotes: &[Arc<dyn Candidate + Send + Sync>]) {
        let peer = remotes
            .iter()
            .find(|candidate| candidate.candidate_type() == CandidateType::ServerReflexive)
            .and_then(|candidate| candidate.address().parse::<IpAddr>().ok());
        let Some(ip) = peer else {
            log::info!("NAT Independent with Dependent: the peer has no server-reflexive candidate to probe");
            return;
        };
        log::info!("probing {PROBE_ROUNDS} rounds of {PROBE_ROUND} random ports at {ip}");
        self.agent.0.probe(probe_targets(ip), PROBE_BATCH, PROBE_INTERVAL);
    }
}

fn split_servers(servers: &[IceServer]) -> Result<(Vec<&IceServer>, Vec<Url>, Vec<turn_tls::TlsTurnTarget>), webrtc_ice::Error> {
    let mut stun = Vec::new();
    let mut udp_turn = Vec::new();
    let mut tls_turn = Vec::new();
    let mut cloudflare_creds: Vec<(String, String)> = Vec::new();

    for server in servers {
        if server.url.starts_with("stun:") {
            stun.push(server);
            continue;
        }
        let url = server_url(server)?;
        if url.scheme == SchemeType::Turns {
            if url.proto != ProtoType::Tcp {
                return Err(webrtc_ice::Error::ErrProtoType);
            }
            if !url.username.is_empty() && !url.password.is_empty() {
                tls_turn.push(turn_tls::TlsTurnTarget {
                    host: url.host,
                    port: url.port,
                    username: url.username,
                    credential: url.password,
                });
            }
            continue;
        }
        if url.scheme == SchemeType::Turn
            && url.proto == ProtoType::Udp
            && url.host.eq_ignore_ascii_case("turn.cloudflare.com")
            && !url.username.is_empty()
            && !url.password.is_empty()
        {
            let creds = (url.username.clone(), url.password.clone());
            if !cloudflare_creds.contains(&creds) {
                cloudflare_creds.push(creds);
            }
        }
        udp_turn.push(url);
    }

    // D1 host rows carry UDP TURN URLs only for compatibility with older clients; supplement Cloudflare's
    // TURN-over-TLS ports (5349 primary, 443 fallback) here for the same ephemeral credentials.
    for (username, credential) in cloudflare_creds {
        let already_present = tls_turn.iter().any(|target| {
            target.host.eq_ignore_ascii_case("turn.cloudflare.com")
                && target.username == username
                && target.credential == credential
        });
        if !already_present {
            tls_turn.push(turn_tls::TlsTurnTarget {
                host: "turn.cloudflare.com".to_owned(),
                port: 5349,
                username: username.clone(),
                credential: credential.clone(),
            });
            tls_turn.push(turn_tls::TlsTurnTarget {
                host: "turn.cloudflare.com".to_owned(),
                port: 443,
                username,
                credential,
            });
        }
    }

    Ok((stun, udp_turn, tls_turn))
}

fn server_url(server: &IceServer) -> Result<Url, webrtc_ice::Error> {
    let mut url = Url::parse_url(&server.url)?;
    url.username = server.username.clone();
    url.password = server.credential.clone();
    Ok(url)
}

/// Maps the NAT with `servers`, and makes the socket that asked them this side's server-reflexive candidate on the first
/// answer's mapping. Nil when none answered: then there is no candidate, and nothing to punch with.
async fn map_nat(agent: &Agent, servers: &[&IceServer]) -> Result<(Mapping, Option<String>), Error> {
    let addresses = stun_addresses(servers).await;
    let (socket, mapped) = map_ports(&addresses).await?;
    let mapping = classify(&mapped);
    log::info!("NAT {mapping:?}: {mapped:?} from {} of {} STUN servers", mapped.len(), addresses.len());
    let Some((socket, first)) = socket.zip(mapped.first().copied()) else {
        return Ok((mapping, None));
    };
    let local = socket.local_addr()?;
    let conn: Arc<dyn Conn + Send + Sync> = Arc::new(socket);
    let candidate: Arc<dyn Candidate + Send + Sync> = Arc::new(
        CandidateServerReflexiveConfig {
            base_config: CandidateBaseConfig {
                candidate_id: String::new(),
                network: "udp".to_owned(),
                address: first.ip().to_string(),
                port: first.port(),
                component: COMPONENT,
                priority: 0,
                foundation: String::new(),
                conn: Some(conn),
                initialized_ch: None,
            },
            rel_addr: local.ip().to_string(),
            rel_port: local.port(),
        }
        .new_candidate_server_reflexive()?,
    );
    agent.add_local_candidate(&candidate).await?;
    Ok((mapping, Some(format!("candidate:{}", candidate.marshal()))))
}

/// The IPv4 address of each STUN server, resolved concurrently; one that doesn't resolve is left out.
async fn stun_addresses(servers: &[&IceServer]) -> Vec<SocketAddr> {
    let mut lookups = JoinSet::new();
    for (index, server) in servers.iter().enumerate() {
        let Ok(url) = Url::parse_url(&server.url) else { continue };
        lookups.spawn(async move {
            tokio::net::lookup_host((url.host.as_str(), url.port))
                .await
                .ok()?
                .find(SocketAddr::is_ipv4)
                .map(|addr| (index, addr))
        });
    }
    let mut resolved = Vec::new();
    while let Some(Ok(Some(item))) = lookups.join_next().await {
        resolved.push(item);
    }
    resolved.sort_unstable_by_key(|(index, _)| *index);
    resolved.into_iter().map(|(_, addr)| addr).collect()
}

/// One socket sends a binding request to each address and reads the mapping each answer saw, in the order of the
/// addresses. Stops as soon as two servers have answered, enough to classify the NAT.
async fn map_ports(addresses: &[SocketAddr]) -> Result<(Option<UdpSocket>, Vec<SocketAddr>), Error> {
    if addresses.is_empty() {
        return Ok((None, Vec::new()));
    }
    let socket = UdpSocket::bind("0.0.0.0:0").await?;
    let requests = addresses.iter().map(|_| binding_request()).collect::<Result<Vec<_>, _>>()?;
    let mut mapped: Vec<Option<SocketAddr>> = vec![None; addresses.len()];
    let enough = 2.min(addresses.len());
    let start = Instant::now();
    let mut round = 0;
    let mut first_answer: Option<Instant> = None;
    let mut buffer = vec![0; DATAGRAM];
    loop {
        let now = Instant::now();
        let deadline = first_answer.map_or(start + STUN_DEADLINE, |at| (at + STUN_SETTLE).min(start + STUN_DEADLINE));
        if now >= deadline || mapped.iter().filter(|a| a.is_some()).count() >= enough {
            break;
        }
        if STUN_RESENDS.get(round).is_some_and(|offset| now >= start + *offset) {
            for ((address, (_, raw)), _) in addresses.iter().zip(&requests).zip(&mapped).filter(|(_, answer)| answer.is_none()) {
                let _ = socket.send_to(raw, address).await;
            }
            round += 1;
            continue;
        }
        let next = STUN_RESENDS.get(round).map_or(deadline, |offset| (start + *offset).min(deadline));
        let received = tokio::select! {
            received = socket.recv_from(&mut buffer) => received,
            () = tokio::time::sleep_until(next) => continue,
        };
        let Ok((length, _)) = received else { break };
        let mut reply = Message::new();
        let Ok(()) = reply.unmarshal_binary(&buffer[..length]) else { continue };
        let Some(index) = requests.iter().position(|(id, _)| *id == reply.transaction_id) else { continue };
        let mut xor = XorMappedAddress::default();
        let Ok(()) = xor.get_from(&reply) else { continue };
        mapped[index] = Some(SocketAddr::new(xor.ip, xor.port));
        first_answer.get_or_insert_with(Instant::now);
    }
    let found: Vec<SocketAddr> = mapped.into_iter().flatten().collect();
    let socket = (!found.is_empty()).then_some(socket);
    Ok((socket, found))
}

fn binding_request() -> Result<(TransactionId, Vec<u8>), Error> {
    let mut message = Message::new();
    message.build(&[Box::new(BINDING_REQUEST), Box::new(TransactionId::new())]).map_err(webrtc_ice::Error::from)?;
    Ok((message.transaction_id, message.raw))
}

/// Independent when every answer saw the same mapping, dependent when they differ; unknown with fewer than two answers.
fn classify(mapped: &[SocketAddr]) -> Mapping {
    let [first, rest @ ..] = mapped else { return Mapping::Unknown };
    if rest.is_empty() {
        return Mapping::Unknown;
    }
    if rest.iter().all(|address| address == first) { Mapping::Independent } else { Mapping::Dependent }
}

/// Rounds of distinct random ports in `PROBE_PORTS`, `PROBE_ROUND` each. Sequential prediction is not tried: NATs
/// randomize (RFC 6056), and a carrier's is shared by many subscribers whose mappings interleave.
fn probe_targets(ip: IpAddr) -> Vec<SocketAddr> {
    let span = usize::from(PROBE_PORTS.end() - PROBE_PORTS.start()) + 1;
    (0..PROBE_ROUNDS)
        .flat_map(|_| rand::seq::index::sample(&mut rand::rng(), span, PROBE_ROUND).into_iter())
        .map(|offset| PROBE_PORTS.start() + offset as u16)
        .filter(|port| *port != 4500)
        .map(|port| SocketAddr::new(ip, port))
        .collect()
}

/// Raises the soft open-file limit to the hard one, up to 4096: a spray is a socket per port. Apple's start at 256.
fn raise_open_files() {
    use nix::sys::resource::{Resource, getrlimit, setrlimit};
    let Ok((soft, hard)) = getrlimit(Resource::RLIMIT_NOFILE) else { return };
    let wanted = hard.min(4096);
    if wanted > soft {
        let _ = setrlimit(Resource::RLIMIT_NOFILE, wanted, hard);
    }
}

/// Closes the agent when its last holder lets go, so its checks and gathering stop.
struct Closing(Arc<Agent>);

impl Drop for Closing {
    fn drop(&mut self) {
        let agent = Arc::clone(&self.0);
        // Dropped off the runtime (say, from the app's own thread), there is nothing to close it on.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let _ = agent.close().await;
            });
        }
    }
}

/// A selected pair as a socket for quinn. Two pumps move datagrams between it and the agent's connection.
pub(super) struct IcePath {
    agent: Closing,
    kind: PathKind,
    /// The selected pair as `type address:port to type address:port`, for logs.
    pair: String,
    local: SocketAddr,
    remote: SocketAddr,
    outbound: mpsc::UnboundedSender<Bytes>,
    inbound: Mutex<mpsc::Receiver<Bytes>>,
}

impl IcePath {
    fn new(agent: Closing, conn: Arc<dyn Conn + Send + Sync>) -> Result<Self, Error> {
        let local = conn.local_addr()?;
        let remote = conn.remote_addr().ok_or(Error::Closed)?;
        // The agent stores the pair before `dial` or `accept` returns, and the controlling side nominates only once.
        let selected = agent.0.get_selected_candidate_pair();
        let kind = selected.as_ref().map_or(PathKind::Unknown, |pair| {
            path_kind(pair.local.candidate_type(), pair.remote.candidate_type())
        });
        let pair = selected.map_or_else(
            || "no selected pair".to_owned(),
            |pair| {
                format!(
                    "{} {}:{} to {} {}:{}",
                    pair.local.candidate_type(),
                    pair.local.address(),
                    pair.local.port(),
                    pair.remote.candidate_type(),
                    pair.remote.address(),
                    pair.remote.port()
                )
            },
        );
        let (outbound, mut sending) = mpsc::unbounded_channel::<Bytes>();
        let (inbound_sender, inbound) = mpsc::channel(QUEUE);
        let receiving = Arc::clone(&conn);
        tokio::spawn(async move {
            let mut buffer = vec![0; DATAGRAM];
            while let Ok(length) = receiving.recv(&mut buffer).await {
                if inbound_sender.send(Bytes::copy_from_slice(&buffer[..length])).await.is_err() {
                    break;
                }
            }
        });
        tokio::spawn(async move {
            while let Some(packet) = sending.recv().await {
                let _ = conn.send(&packet).await;
            }
        });
        Ok(IcePath { agent, kind, pair, local, remote, outbound, inbound: Mutex::new(inbound) })
    }

    pub(super) fn pair(&self) -> &str {
        &self.pair
    }

    async fn connect(self, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
        let (address, kind) = (self.remote, self.kind);
        let (ep, agent) = endpoint(self, None)?;
        let mut connection = quic::handshake_on(ep.clone(), address, config).await?.finish().await?;
        connection.path = kind;
        if let Some(previous) = CACHED_PATHS
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(connection.peer_key().to_owned(), CachedPath { agent, endpoint: ep, remote: address, kind })
        {
            previous.endpoint.close(quinn::VarInt::from_u32(0), b"replaced");
        }
        Ok(connection)
    }

    pub(super) async fn answer(self, server: quinn::ServerConfig, handoff: mpsc::Sender<Connection>) -> Result<(), Error> {
        let kind = self.kind;
        let (ep, _) = endpoint(self, Some(server))?;
        let first = tokio::time::timeout(super::HANDSHAKE_TIMEOUT, async {
            let incoming = ep.accept().await.ok_or(Error::Closed)?;
            let mut conn = quic::accept(incoming, ep.clone()).await?;
            conn.path = kind;
            Ok::<_, Error>(conn)
        })
        .await
        .map_err(|_| Error::HandshakeTimeout(super::HANDSHAKE_TIMEOUT))??;
        handoff.send(first).await.map_err(|_| Error::Closed)?;
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    incoming = ep.accept() => {
                        let Some(incoming) = incoming else { break };
                        let (ep, tx) = (ep.clone(), handoff.clone());
                        tokio::spawn(super::take_in(
                            async move {
                                let mut conn = quic::accept(incoming, ep).await?;
                                conn.path = kind;
                                Ok(conn)
                            },
                            tx,
                        ));
                    }
                    () = handoff.closed() => {
                        ep.close(quinn::VarInt::from_u32(0), b"closed");
                        break;
                    }
                }
            }
        });
        Ok(())
    }
}

fn path_kind(local: CandidateType, remote: CandidateType) -> PathKind {
    use CandidateType::{Host, PeerReflexive, Relay, ServerReflexive};
    match (local, remote) {
        (Relay, _) | (_, Relay) => PathKind::Relayed,
        (ServerReflexive | PeerReflexive, _) | (_, ServerReflexive | PeerReflexive) => PathKind::Punched,
        (Host, Host) => PathKind::Lan,
        _ => PathKind::Unknown,
    }
}

fn endpoint(path: IcePath, server: Option<quinn::ServerConfig>) -> Result<(quinn::Endpoint, Weak<Agent>), Error> {
    let runtime = quinn::default_runtime().ok_or_else(|| Error::QuicConfig("no async runtime".into()))?;
    let weak_agent = Arc::downgrade(&path.agent.0);
    let arc_path = Arc::new(path);
    let ep = quinn::Endpoint::new_with_abstract_socket(EndpointConfig::default(), server, arc_path.clone(), runtime)?;
    let ep_on_close = ep.clone();
    let agent_on_close = weak_agent.clone();
    arc_path.agent.0.on_connection_state_change(Box::new(move |state| {
        if matches!(state, ConnectionState::Failed | ConnectionState::Closed) {
            CACHED_PATHS
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .retain(|_, cached| !Weak::ptr_eq(&cached.agent, &agent_on_close));
            ep_on_close.close(quinn::VarInt::from_u32(0), b"ice closed");
            let weak = agent_on_close.clone();
            tokio::spawn(async move {
                if let Some(agent) = weak.upgrade() {
                    let _ = agent.close().await;
                }
            });
        }
        Box::pin(std::future::ready(()))
    }));
    Ok((ep, weak_agent))
}

impl Debug for IcePath {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        f.debug_struct("IcePath").field("remote", &self.remote).finish_non_exhaustive()
    }
}

impl AsyncUdpSocket for IcePath {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(Writable)
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        self.outbound
            .send(Bytes::copy_from_slice(transmit.contents))
            .map_err(|_| io::ErrorKind::BrokenPipe.into())
    }

    fn poll_recv(&self, cx: &mut Context, bufs: &mut [IoSliceMut<'_>], meta: &mut [RecvMeta]) -> Poll<io::Result<usize>> {
        let mut inbound = self.inbound.lock().unwrap_or_else(PoisonError::into_inner);
        match inbound.poll_recv(cx) {
            Poll::Ready(Some(packet)) => {
                let length = packet.len().min(bufs[0].len());
                bufs[0][..length].copy_from_slice(&packet[..length]);
                meta[0] = RecvMeta { addr: self.remote, len: length, stride: length, ecn: None, dst_ip: None };
                Poll::Ready(Ok(1))
            }
            Poll::Ready(None) | Poll::Pending => Poll::Pending,
        }
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(self.local)
    }
}

/// The channel is unbounded, so a send never has to wait for the pump.
#[derive(Debug)]
struct Writable;

impl UdpPoller for Writable {
    fn poll_writable(self: Pin<&mut Self>, _: &mut Context) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::identity::Identity;
    use crate::tls::{AcceptedKeys, client_config, server_config};
    use crate::transport::Carrier;
    use crate::wire::{Channel, Frame};
    use rcgen::{CertificateParams, KeyPair, PKCS_ECDSA_P256_SHA256};
    use rustls::RootCertStore;
    use rustls::pki_types::PrivateKeyDer;
    use stun::attributes::ATTR_USERNAME;
    use stun::error_code::CODE_UNAUTHORIZED;
    use stun::fingerprint::FINGERPRINT;
    use stun::integrity::MessageIntegrity;
    use stun::message::{
        CLASS_ERROR_RESPONSE, CLASS_INDICATION, CLASS_REQUEST, CLASS_SUCCESS_RESPONSE, METHOD_ALLOCATE,
        METHOD_CHANNEL_BIND, METHOD_CREATE_PERMISSION, METHOD_DATA, METHOD_REFRESH, METHOD_SEND, MessageType,
    };
    use stun::textattrs::{Nonce, Realm, Username};
    use tokio::net::TcpListener;
    use tokio_rustls::TlsAcceptor;
    use turn::proto::chandata::ChannelData;
    use turn::proto::channum::ChannelNumber;
    use turn::proto::data::Data;
    use turn::proto::lifetime::Lifetime;
    use turn::proto::peeraddr::PeerAddress;
    use turn::proto::relayaddr::RelayedAddress;

    #[test]
    fn classifies_mappings() {
        let (a, b) = ("1.2.3.4:5000".parse().unwrap(), "1.2.3.4:5004".parse().unwrap());
        assert_eq!(classify(&[]), Mapping::Unknown);
        assert_eq!(classify(&[a]), Mapping::Unknown);
        assert_eq!(classify(&[a, a]), Mapping::Independent);
        assert_eq!(classify(&[a, b]), Mapping::Dependent);
    }

    #[test]
    fn probes_rounds_of_distinct_unprivileged_ports() {
        let ip = "1.2.3.4".parse().unwrap();
        let targets = probe_targets(ip);
        assert!(targets.len() >= (PROBE_ROUND - 1) * PROBE_ROUNDS);
        assert!(targets.iter().all(|target| target.ip() == ip && target.port() >= 1024 && target.port() != 4500));
        let mut round: Vec<u16> = targets[..PROBE_ROUND - 1].iter().map(SocketAddr::port).collect();
        round.sort_unstable();
        round.dedup();
        assert_eq!(round.len(), PROBE_ROUND - 1);
    }

    #[test]
    fn split_servers_supplements_cloudflare_tls_and_respects_explicit_turns() {
        let servers = vec![
            IceServer { url: "stun:stun.cloudflare.com:3478".into(), username: String::new(), credential: String::new() },
            IceServer { url: "turn:turn.cloudflare.com:3478?transport=udp".into(), username: "u1".into(), credential: "p1".into() },
            IceServer { url: "turn:turn.cloudflare.com:443?transport=udp".into(), username: "u1".into(), credential: "p1".into() },
            IceServer { url: "turn:other.example.com:3478?transport=udp".into(), username: "u2".into(), credential: "p2".into() },
        ];
        let (stun, udp, tls) = split_servers(&servers).unwrap();
        assert_eq!(stun.len(), 1);
        assert_eq!(udp.len(), 3);
        assert_eq!(
            tls,
            vec![
                turn_tls::TlsTurnTarget { host: "turn.cloudflare.com".into(), port: 5349, username: "u1".into(), credential: "p1".into() },
                turn_tls::TlsTurnTarget { host: "turn.cloudflare.com".into(), port: 443, username: "u1".into(), credential: "p1".into() },
            ]
        );

        // Explicit turns: suppresses duplicate synthesis for the same credentials, and defaults port to 5349.
        let explicit = vec![
            IceServer { url: "turn:turn.cloudflare.com:3478?transport=udp".into(), username: "u1".into(), credential: "p1".into() },
            IceServer { url: "turns:turn.cloudflare.com".into(), username: "u1".into(), credential: "p1".into() },
        ];
        let (_, _, tls2) = split_servers(&explicit).unwrap();
        assert_eq!(
            tls2,
            vec![turn_tls::TlsTurnTarget { host: "turn.cloudflare.com".into(), port: 5349, username: "u1".into(), credential: "p1".into() }]
        );

        // turns:?transport=udp is rejected.
        let bad = [IceServer { url: "turns:turn.cloudflare.com:5349?transport=udp".into(), username: "u".into(), credential: "p".into() }];
        assert!(split_servers(&bad).is_err());

        // Missing credentials are skipped cleanly.
        let no_creds = [IceServer { url: "turns:turn.cloudflare.com:5349?transport=tcp".into(), username: String::new(), credential: String::new() }];
        let (_, _, tls3) = split_servers(&no_creds).unwrap();
        assert!(tls3.is_empty());
    }

    struct MockTlsTurn {
        port: u16,
        client_tls: Arc<rustls::ClientConfig>,
        _task: JoinHandle<()>,
    }

    async fn spawn_mock_tls_turn(san_names: Vec<String>, expected_user: &str, expected_pass: &str) -> MockTlsTurn {
        let key_pair = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).unwrap();
        let cert = CertificateParams::new(san_names).unwrap().self_signed(&key_pair).unwrap();
        let cert_der = cert.der().clone();
        let key_der = PrivateKeyDer::Pkcs8(key_pair.serialize_der().into());

        let server_cfg = Arc::new(
            rustls::ServerConfig::builder_with_provider(crate::tls::webpki_provider())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![cert_der.clone()], key_der)
                .unwrap(),
        );
        let mut roots = RootCertStore::empty();
        roots.add(cert_der).unwrap();
        let client_tls = Arc::new(
            rustls::ClientConfig::builder_with_provider(crate::tls::webpki_provider())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        );

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let acceptor = TlsAcceptor::from(server_cfg);
        let user = expected_user.to_owned();
        let pass = expected_pass.to_owned();

        let task = tokio::spawn(async move {
            while let Ok((tcp, peer_addr)) = listener.accept().await {
                let _ = tcp.set_nodelay(true);
                let acceptor = acceptor.clone();
                let user = user.clone();
                let pass = pass.clone();
                tokio::spawn(async move {
                    let Ok(tls) = acceptor.accept(tcp).await else { return };
                    let local_addr = tls.get_ref().0.local_addr().unwrap();
                    let conn = turn_tls::TurnTlsConn::from_stream(tls, local_addr, peer_addr);
                    serve_mock_turn_conn(conn, peer_addr, user, pass).await;
                });
            }
        });

        MockTlsTurn { port, client_tls, _task: task }
    }

    async fn serve_mock_turn_conn(
        conn: Arc<turn_tls::TurnTlsConn>,
        peer_addr: SocketAddr,
        expected_user: String,
        expected_pass: String,
    ) {
        let realm = "pinnace-test".to_owned();
        let nonce = "test-nonce".to_owned();
        let relay_udp = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
        let relayed_addr = relay_udp.local_addr().unwrap();
        let permissions: Arc<Mutex<HashSet<IpAddr>>> = Arc::new(Mutex::new(HashSet::new()));
        let channels: Arc<Mutex<HashMap<u16, SocketAddr>>> = Arc::new(Mutex::new(HashMap::new()));
        let peer_channels: Arc<Mutex<HashMap<SocketAddr, u16>>> = Arc::new(Mutex::new(HashMap::new()));

        let udp_rx = Arc::clone(&relay_udp);
        let conn_tx = Arc::clone(&conn);
        let perms_rx = Arc::clone(&permissions);
        let pchan_rx = Arc::clone(&peer_channels);
        let udp_task = tokio::spawn(async move {
            let mut buf = vec![0u8; 65535];
            while let Ok((n, from)) = udp_rx.recv_from(&mut buf).await {
                if !perms_rx.lock().unwrap().contains(&from.ip()) {
                    continue;
                }
                let bound = pchan_rx.lock().unwrap().get(&from).copied();
                let wire = if let Some(ch) = bound {
                    let mut cd = ChannelData { number: ChannelNumber(ch), data: buf[..n].to_vec(), ..Default::default() };
                    cd.encode();
                    cd.raw
                } else {
                    let mut msg = Message::new();
                    msg.build(&[
                        Box::new(MessageType::new(METHOD_DATA, CLASS_INDICATION)),
                        Box::new(PeerAddress { ip: from.ip(), port: from.port() }),
                        Box::new(Data(buf[..n].to_vec())),
                    ])
                    .unwrap();
                    msg.raw
                };
                if conn_tx.send_to(&wire, peer_addr).await.is_err() {
                    break;
                }
            }
        });

        let integrity = MessageIntegrity::new_long_term_integrity(expected_user.clone(), realm.clone(), expected_pass);
        let mut buf = vec![0u8; 65535];
        while let Ok((n, _)) = conn.recv_from(&mut buf).await {
            let pkt = &buf[..n];
            if ChannelData::is_channel_data(pkt) {
                let mut cd = ChannelData { raw: pkt.to_vec(), ..Default::default() };
                if cd.decode().is_ok() {
                    let dest = channels.lock().unwrap().get(&cd.number.0).copied();
                    if let Some(dest) = dest {
                        let _ = relay_udp.send_to(&cd.data, dest).await;
                    }
                }
                continue;
            }
            let mut req = Message::new();
            req.raw = pkt.to_vec();
            if req.decode().is_err() {
                continue;
            }
            if req.typ == MessageType::new(METHOD_SEND, CLASS_INDICATION) {
                let (mut peer, mut data) = (PeerAddress::default(), Data::default());
                if peer.get_from(&req).is_ok() && data.get_from(&req).is_ok() {
                    let dest = SocketAddr::new(peer.ip, peer.port);
                    let permitted = permissions.lock().unwrap().contains(&dest.ip());
                    if permitted {
                        let _ = relay_udp.send_to(&data.0, dest).await;
                    }
                }
                continue;
            }
            if req.typ.class != CLASS_REQUEST {
                continue;
            }
            let mut reply = Message::new();
            match req.typ.method {
                METHOD_ALLOCATE => {
                    if !req.contains(stun::attributes::ATTR_MESSAGE_INTEGRITY) {
                        reply
                            .build(&[
                                Box::new(req.transaction_id),
                                Box::new(MessageType::new(METHOD_ALLOCATE, CLASS_ERROR_RESPONSE)),
                                Box::new(CODE_UNAUTHORIZED),
                                Box::new(Realm::new(stun::attributes::ATTR_REALM, realm.clone())),
                                Box::new(Nonce::new(stun::attributes::ATTR_NONCE, nonce.clone())),
                                Box::new(FINGERPRINT),
                            ])
                            .unwrap();
                    } else if Username::get_from_as(&req, ATTR_USERNAME).ok().is_some_and(|u| u.text == expected_user)
                        && integrity.check(&mut req).is_ok()
                    {
                        reply
                            .build(&[
                                Box::new(req.transaction_id),
                                Box::new(MessageType::new(METHOD_ALLOCATE, CLASS_SUCCESS_RESPONSE)),
                                Box::new(RelayedAddress { ip: relayed_addr.ip(), port: relayed_addr.port() }),
                                Box::new(XorMappedAddress { ip: peer_addr.ip(), port: peer_addr.port() }),
                                Box::new(Lifetime(Duration::from_secs(600))),
                                Box::new(integrity.clone()),
                                Box::new(FINGERPRINT),
                            ])
                            .unwrap();
                    }
                }
                METHOD_CREATE_PERMISSION => {
                    let mut peer = PeerAddress::default();
                    if integrity.check(&mut req).is_ok() && peer.get_from(&req).is_ok() {
                        permissions.lock().unwrap().insert(peer.ip);
                        reply
                            .build(&[
                                Box::new(req.transaction_id),
                                Box::new(MessageType::new(METHOD_CREATE_PERMISSION, CLASS_SUCCESS_RESPONSE)),
                                Box::new(integrity.clone()),
                                Box::new(FINGERPRINT),
                            ])
                            .unwrap();
                    }
                }
                METHOD_CHANNEL_BIND => {
                    let (mut peer, mut ch) = (PeerAddress::default(), ChannelNumber::default());
                    if integrity.check(&mut req).is_ok()
                        && peer.get_from(&req).is_ok()
                        && ch.get_from(&req).is_ok()
                    {
                        let dest = SocketAddr::new(peer.ip, peer.port);
                        permissions.lock().unwrap().insert(peer.ip);
                        channels.lock().unwrap().insert(ch.0, dest);
                        peer_channels.lock().unwrap().insert(dest, ch.0);
                        reply
                            .build(&[
                                Box::new(req.transaction_id),
                                Box::new(MessageType::new(METHOD_CHANNEL_BIND, CLASS_SUCCESS_RESPONSE)),
                                Box::new(integrity.clone()),
                                Box::new(FINGERPRINT),
                            ])
                            .unwrap();
                    }
                }
                METHOD_REFRESH => {
                    if integrity.check(&mut req).is_ok() {
                        reply
                            .build(&[
                                Box::new(req.transaction_id),
                                Box::new(MessageType::new(METHOD_REFRESH, CLASS_SUCCESS_RESPONSE)),
                                Box::new(Lifetime(Duration::from_secs(600))),
                                Box::new(integrity.clone()),
                                Box::new(FINGERPRINT),
                            ])
                            .unwrap();
                    }
                }
                _ => continue,
            }
            if !reply.raw.is_empty() && conn.send_to(&reply.raw, peer_addr).await.is_err() {
                break;
            }
        }
        udp_task.abort();
        let _ = conn.close().await;
    }

    async fn silent_udp_port() -> (UdpSocket, u16) {
        let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let port = socket.local_addr().unwrap().port();
        (socket, port)
    }

    #[tokio::test]
    async fn turns_gathers_relay_when_udp_is_unresponsive_and_falls_back_across_ports() {
        let (_stun_guard, silent_stun_port) = silent_udp_port().await;
        let (_turn_guard, silent_turn_port) = silent_udp_port().await;
        let closed_tcp = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_port = closed_tcp.local_addr().unwrap().port();
        drop(closed_tcp);

        let server = spawn_mock_tls_turn(vec!["localhost".into(), "127.0.0.1".into()], "user", "secret").await;
        let servers = [
            IceServer { url: format!("stun:127.0.0.1:{silent_stun_port}"), username: String::new(), credential: String::new() },
            IceServer { url: format!("turn:127.0.0.1:{silent_turn_port}?transport=udp"), username: "user".into(), credential: "secret".into() },
            IceServer { url: format!("turns:localhost:{closed_port}?transport=tcp"), username: "user".into(), credential: "secret".into() },
            IceServer { url: format!("turns:localhost:{}?transport=tcp", server.port), username: "user".into(), credential: "secret".into() },
        ];

        let mut agent = IceAgent::gather_inner(&servers, false, Arc::clone(&server.client_tls)).await.unwrap();
        assert_eq!(agent.mapping(), Mapping::Unknown);
        let candidates = agent.candidates().await;
        assert!(
            candidates.iter().any(|c| c.contains(" typ relay ")),
            "expected a relay candidate from turns fallback despite dead UDP, got {candidates:?}"
        );
    }

    #[tokio::test]
    async fn turns_rejects_mismatched_tls_certificate() {
        let server = spawn_mock_tls_turn(vec!["wrong.example.com".into()], "user", "secret").await;
        let servers = [IceServer {
            url: format!("turns:127.0.0.1:{}?transport=tcp", server.port),
            username: "user".into(),
            credential: "secret".into(),
        }];
        let mut agent = IceAgent::gather_inner(&servers, false, Arc::clone(&server.client_tls)).await.unwrap();
        let candidates = agent.candidates().await;
        assert!(
            !candidates.iter().any(|c| c.contains(" typ relay ")),
            "untrusted/wrong-SAN TLS cert must not yield a relay candidate: {candidates:?}"
        );
    }

    #[tokio::test]
    async fn turns_relays_ice_and_quic_frames_end_to_end() {
        let server = spawn_mock_tls_turn(vec!["localhost".into(), "127.0.0.1".into()], "user", "secret").await;
        let servers = [IceServer {
            url: format!("turns:127.0.0.1:{}?transport=tcp", server.port),
            username: "user".into(),
            credential: "secret".into(),
        }];

        let (host, client) = (Identity::generate().unwrap(), Identity::generate().unwrap());
        let mut host_agent = IceAgent::gather_inner(&servers, false, Arc::clone(&server.client_tls)).await.unwrap();
        let mut client_agent = IceAgent::gather_inner(&servers, false, Arc::clone(&server.client_tls)).await.unwrap();

        let host_relays: Vec<String> = host_agent.candidates().await.into_iter().filter(|c| c.contains(" typ relay ")).collect();
        let client_relays: Vec<String> = client_agent.candidates().await.into_iter().filter(|c| c.contains(" typ relay ")).collect();
        assert!(!host_relays.is_empty() && !client_relays.is_empty(), "host={host_relays:?} client={client_relays:?}");

        host_agent.add_remote(&client_relays, Mapping::Unknown).await.unwrap();
        client_agent.add_remote(&host_relays, Mapping::Unknown).await.unwrap();
        let host_creds = host_agent.credentials().await;
        let client_creds = client_agent.credentials().await;

        let mut listener = super::super::Listener::bind(
            "127.0.0.1:0".parse().unwrap(),
            Arc::new(server_config(&host, AcceptedKeys::only([client.key()])).unwrap()),
        )
        .await
        .unwrap();
        let client_side = Arc::new(client_config(&client, AcceptedKeys::only([host.key()])).unwrap());

        listener.answerer().answer(host_agent, client_creds.0, client_creds.1);
        let (accepted, connected) = tokio::join!(
            listener.accept(),
            client_agent.dial(host_creds.0, host_creds.1, client_side),
        );
        let (mut accepted, mut connected) = (accepted.unwrap(), connected.unwrap());

        assert_eq!((accepted.carrier(), connected.carrier()), (Carrier::Quic, Carrier::Quic));
        assert_eq!((accepted.path_kind(), connected.path_kind()), (PathKind::Relayed, PathKind::Relayed));

        let msg_up = Frame::new(Channel::Control, b"via turns".to_vec()).unwrap();
        let msg_down = Frame::new(Channel::Control, b"back via turns".to_vec()).unwrap();
        connected.send(msg_up.clone()).await.unwrap();
        assert_eq!(accepted.recv().await.unwrap(), msg_up);
        accepted.send(msg_down.clone()).await.unwrap();
        let received = loop {
            let f = connected.recv().await.unwrap();
            if f.channel != Channel::Bottle {
                break f;
            }
        };
        assert_eq!(received, msg_down);
    }
}
