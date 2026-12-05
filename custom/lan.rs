use std::{
    collections::HashSet,
    io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4},
    path::PathBuf,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

use base::message_proto::{message, Message, PublicKey};
use hbb_common::{
    anyhow::{anyhow, bail},
    config::{self, Config, RENDEZVOUS_PORT},
    futures::{stream::FuturesUnordered, StreamExt},
    log,
    protobuf::{Message as _, MessageField},
    rendezvous_proto::{MydeskLanProbe, PeerDiscovery, RendezvousMessage},
    sha2::{Digest, Sha256},
    sodiumoxide::crypto::sign,
    tcp,
    tokio::{
        self,
        net::{TcpSocket, UdpSocket},
        sync::{mpsc, watch},
        task::JoinSet,
        time::{self, Instant},
    },
    ResultType, Stream,
};
use uuid::Uuid;

type PeerKey = [u8; sign::PUBLICKEYBYTES];

pub(crate) const PROBE: &str = "mydesk-id-probe";
const REPLY: &str = "mydesk-id-reply";
const DISCOVERY_PORT: u16 = (RENDEZVOUS_PORT + 3) as u16;
const DISCOVERY_TIME: Duration = Duration::from_millis(300);
const HBBS_IDENTITY_GRACE: Duration = Duration::from_secs(1);
const HBBS_GRANT_GRACE: Duration = Duration::from_secs(4);
pub(crate) const HANDSHAKE_TIME: Duration = Duration::from_secs(2);
const MAX_PROBE_BYTES: usize = 512;
const MAX_REPLY_FACTOR: usize = 2;
const MAX_CANDIDATES: usize = 8;
const NONCE_BYTES: usize = 16;
pub(crate) const READY: &[u8] = b"MyDesk LAN ready v1";
pub(crate) const VERIFIED: &str = "LAN";
pub(crate) const UNVERIFIED: &str = "LAN (unverified)";
pub(crate) const UNVERIFIED_EVENT: &str = "mydesk-lan-unverified";

#[derive(Clone, Copy)]
struct Link {
    addr: IpAddr,
    prefix: u8,
    index: u32,
}

fn ipv6_scope(ip: Ipv6Addr) -> Option<u8> {
    match ip.segments()[0] {
        n if n & 0xffc0 == 0xfe80 => Some(1),
        n if n & 0xfe00 == 0xfc00 => Some(2),
        _ => None,
    }
}

impl Link {
    fn accepts(self, source: SocketAddr) -> bool {
        let source = hbb_common::try_into_v4(source);
        match (self.addr, source) {
            (IpAddr::V4(local), SocketAddr::V4(remote))
                if local.is_private()
                    && remote.ip().is_private()
                    && (8..32).contains(&self.prefix) =>
            {
                let host_mask = u32::MAX >> self.prefix;
                let remote = u32::from(*remote.ip());
                let local = u32::from(local);
                (remote ^ local) & !host_mask == 0
                    && remote != local
                    && (self.prefix == 31
                        || remote & host_mask != 0 && remote & host_mask != host_mask)
            }
            (IpAddr::V6(local), SocketAddr::V6(remote))
                if ipv6_scope(local).is_some()
                    && ipv6_scope(local) == ipv6_scope(*remote.ip())
                    && (7..128).contains(&self.prefix) =>
            {
                let zone_matches = remote.scope_id() == 0 || remote.scope_id() == self.index;
                zone_matches
                    && local != *remote.ip()
                    && (u128::from(local) ^ u128::from(*remote.ip())) >> (128 - self.prefix) == 0
            }
            _ => false,
        }
    }

    fn broadcast(self) -> Option<(Ipv4Addr, Ipv4Addr)> {
        let IpAddr::V4(local) = self.addr else {
            return None;
        };
        if !(1..31).contains(&self.prefix) {
            return None;
        }
        let host_mask = u32::MAX >> self.prefix;
        Some((local, (u32::from(local) | host_mask).into()))
    }
}

#[cfg(not(target_os = "ios"))]
fn links() -> Vec<Link> {
    default_net::get_interfaces()
        .into_iter()
        .filter(|iface| {
            iface.is_up()
                && iface.is_broadcast()
                && !iface.is_loopback()
                && !iface.is_point_to_point()
        })
        .flat_map(|iface| {
            let index = iface.index;
            iface
                .ipv4
                .into_iter()
                .map(move |net| Link {
                    addr: net.addr.into(),
                    prefix: net.prefix_len,
                    index,
                })
                .chain(iface.ipv6.into_iter().map(move |net| Link {
                    addr: net.addr.into(),
                    prefix: net.prefix_len,
                    index,
                }))
        })
        .collect()
}

// default-net's iOS simulator build depends on unavailable system symbols. iOS only probes
// over IPv4 and doesn't host sessions, so it only needs the BSD broadcast interface addresses.
#[cfg(target_os = "ios")]
fn links() -> Vec<Link> {
    use hbb_common::libc;
    let mut head = std::ptr::null_mut();
    let mut result = Vec::new();
    // getifaddrs owns the linked list and sockaddr storage until freeifaddrs.
    unsafe {
        if libc::getifaddrs(&mut head) != 0 {
            log::trace!("LAN interfaces: {}", io::Error::last_os_error());
            return result;
        }
        let mut entry = head;
        while let Some(iface) = entry.as_ref() {
            let flags = iface.ifa_flags as libc::c_int;
            if flags & (libc::IFF_UP | libc::IFF_BROADCAST) == (libc::IFF_UP | libc::IFF_BROADCAST)
                && flags & (libc::IFF_LOOPBACK | libc::IFF_POINTOPOINT) == 0
                && !iface.ifa_addr.is_null()
                && !iface.ifa_netmask.is_null()
                && (*iface.ifa_addr).sa_family as libc::c_int == libc::AF_INET
            {
                let addr = &*iface.ifa_addr.cast::<libc::sockaddr_in>();
                let mask = &*iface.ifa_netmask.cast::<libc::sockaddr_in>();
                result.push(Link {
                    addr: Ipv4Addr::from(addr.sin_addr.s_addr.to_ne_bytes()).into(),
                    prefix: mask.sin_addr.s_addr.count_ones() as u8,
                    index: 0,
                });
            }
            entry = iface.ifa_next;
        }
        libc::freeifaddrs(head);
    }
    result
}

fn discovery(cmd: &str, id: &str, nonce: &[u8], port: u16, key: &[u8]) -> ResultType<Vec<u8>> {
    let mut message = RendezvousMessage::new();
    message.set_peer_discovery(PeerDiscovery {
        cmd: cmd.to_owned(),
        id: id.to_owned(),
        mydesk_lan: MessageField::some(MydeskLanProbe {
            nonce: nonce.to_vec().into(),
            port: port.into(),
            public_key: key.to_vec().into(),
            ..Default::default()
        }),
        ..Default::default()
    });
    Ok(message.write_to_bytes()?)
}

fn reply(
    query: &PeerDiscovery,
    request_size: usize,
    local_id: &str,
    port: u16,
    public_key: &PeerKey,
) -> ResultType<Option<Vec<u8>>> {
    if query.cmd != PROBE
        || query.id != local_id
        || request_size > MAX_PROBE_BYTES
        || !crate::common::is_valid_untrusted_peer_id(local_id)
        || port == 0
    {
        return Ok(None);
    }
    let Some(probe) = query.mydesk_lan.as_ref() else {
        return Ok(None);
    };
    if probe.nonce.len() != NONCE_BYTES || probe.port != 0 || !probe.public_key.is_empty() {
        return Ok(None);
    }
    let data = discovery(REPLY, local_id, &probe.nonce, port, public_key)?;
    Ok((data.len() <= request_size.saturating_mul(MAX_REPLY_FACTOR)).then_some(data))
}

fn decode_reply(
    data: &[u8],
    id: &str,
    nonce: &[u8],
    request_size: usize,
) -> Option<(u16, PeerKey)> {
    if data.len() > request_size.saturating_mul(MAX_REPLY_FACTOR) {
        return None;
    }
    let msg = RendezvousMessage::parse_from_bytes(data).ok()?;
    let peer = msg.peer_discovery();
    let probe = peer.mydesk_lan.as_ref()?;
    if peer.cmd != REPLY || peer.id != id || probe.nonce.as_ref() != nonce {
        return None;
    }
    let port = u16::try_from(probe.port).ok().filter(|port| *port != 0)?;
    Some((port, probe.public_key.as_ref().try_into().ok()?))
}

#[cfg(not(target_os = "ios"))]
mod host {
    use super::*;
    use hbb_common::tokio::{net::TcpListener, task::JoinHandle};
    use std::{
        collections::HashMap,
        net::UdpSocket,
        sync::{atomic::AtomicU16, Arc},
    };

    const DEFAULT_PORT: u16 = (RENDEZVOUS_PORT + 2) as u16;
    static ACTIVE_PORT: AtomicU16 = AtomicU16::new(0);

    pub(crate) fn hosting() -> bool {
        !config::is_outgoing_only()
            && !config::option2bool("stop-service", &Config::get_option("stop-service"))
            && !crate::platform::installing_service()
    }

    #[derive(Default)]
    struct OnLink {
        refreshed: Option<Instant>,
        links: Vec<Link>,
    }

    impl OnLink {
        fn accepts(&mut self, local: SocketAddr, peer: SocketAddr) -> bool {
            if self
                .refreshed
                .map_or(true, |time| time.elapsed() >= Duration::from_secs(1))
            {
                self.links = links();
                self.refreshed = Some(Instant::now());
            }
            let local = hbb_common::try_into_v4(local);
            self.links
                .iter()
                .any(|link| link.addr == local.ip() && link.accepts(peer))
        }
    }

    #[derive(Default)]
    struct RateBudget {
        window: Option<Instant>,
        sources: HashMap<IpAddr, usize>,
        total: usize,
    }

    impl RateBudget {
        fn admit(&mut self, source: IpAddr, per_source: usize, total: usize) -> bool {
            let now = Instant::now();
            if self.window.map_or(true, |start| {
                now.duration_since(start) >= Duration::from_secs(1)
            }) {
                self.sources.clear();
                self.total = 0;
                self.window = Some(now);
            }
            if self.total >= total {
                return false;
            }
            let count = self.sources.entry(source).or_default();
            if *count >= per_source {
                return false;
            }
            *count += 1;
            self.total += 1;
            true
        }
    }

    #[derive(Default)]
    pub(crate) struct Replies {
        on_link: OnLink,
        rate: RateBudget,
    }

    impl Replies {
        pub(crate) fn respond(
            &mut self,
            socket: &UdpSocket,
            source: SocketAddr,
            query: &PeerDiscovery,
            size: usize,
        ) -> ResultType<()> {
            let port = ACTIVE_PORT.load(Ordering::Acquire);
            if port == 0
                || size > MAX_PROBE_BYTES
                || !matches!(source.ip(), IpAddr::V4(ip) if ip.is_private())
                || !hosting()
            {
                return Ok(());
            }
            let id = Config::get_id();
            if query.id != id || !self.rate.admit(source.ip(), 2, 64) {
                return Ok(());
            }
            // Use the OS's return route to select the local interface to validate.
            let route = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))?;
            route.connect(source)?;
            if !self.on_link.accepts(route.local_addr()?, source) {
                return Ok(());
            }
            let (_, pk) = Config::get_key_pair();
            let Ok(pk) = pk.try_into() else { return Ok(()) };
            if let Some(response) = reply(query, size, &id, port, &pk)? {
                socket.send_to(&response, source)?;
            }
            Ok(())
        }
    }

    // The upstream direct-IP protocol starts without an identity exchange. Give LAN-by-ID an
    // OS-assigned port only while the unrestricted listener owns the default port.
    #[derive(Default)]
    pub(crate) struct Listener {
        task: Option<(u16, JoinHandle<()>)>,
        bind_failed: Option<Instant>,
    }

    struct Active;
    impl Drop for Active {
        fn drop(&mut self) {
            ACTIVE_PORT.store(0, Ordering::Release);
        }
    }

    impl Listener {
        pub(crate) async fn update(
            &mut self,
            server: &crate::ServerPtr,
            requested_direct: Option<u16>,
            bound_direct: Option<u16>,
        ) {
            let enabled = hosting();
            let port =
                if requested_direct == Some(DEFAULT_PORT) || bound_direct == Some(DEFAULT_PORT) {
                    0
                } else {
                    DEFAULT_PORT
                };
            if let Some((current, task)) = &self.task {
                if enabled && *current == port && !task.is_finished() {
                    return;
                }
            }
            if let Some((_, task)) = self.task.take() {
                task.abort();
                if let Err(err) = task.await {
                    if !err.is_cancelled() {
                        log::warn!("LAN listener terminated: {err}");
                    }
                }
            }
            if !enabled
                || self
                    .bind_failed
                    .is_some_and(|at| at.elapsed() < Duration::from_secs(1))
            {
                return;
            }
            match listen(port) {
                Ok(listener) => {
                    let actual = match listener.local_addr() {
                        Ok(addr) => addr,
                        Err(err) => {
                            self.bind_failed = Some(Instant::now());
                            log::warn!("LAN listener address unavailable: {err}");
                            return;
                        }
                    };
                    let server = Arc::clone(server);
                    ACTIVE_PORT.store(actual.port(), Ordering::Release);
                    let active = Active;
                    self.task = Some((
                        port,
                        tokio::spawn(async move {
                            let _active = active;
                            accept(listener, server).await;
                        }),
                    ));
                    self.bind_failed = None;
                }
                Err(err) => {
                    self.bind_failed = Some(Instant::now());
                    hbb_common::throttled_log!(
                        Duration::from_secs(60),
                        warn,
                        "LAN listen on {port}: {err}"
                    );
                }
            }
        }
    }

    impl Drop for Listener {
        fn drop(&mut self) {
            if let Some((_, task)) = self.task.take() {
                task.abort();
            }
        }
    }

    fn listen(port: u16) -> io::Result<TcpListener> {
        use hbb_common::socket2::{Domain, Protocol, Socket, Type};
        let bind = |addr: SocketAddr| {
            let domain = if addr.is_ipv6() {
                Domain::ipv6()
            } else {
                Domain::ipv4()
            };
            let socket = Socket::new(domain, Type::stream(), Some(Protocol::tcp()))?;
            if addr.is_ipv6() {
                socket.set_only_v6(false)?;
            }
            #[cfg(unix)]
            socket.set_reuse_address(true)?;
            socket.set_nonblocking(true)?;
            socket.bind(&addr.into())?;
            socket.listen(128)?;
            TcpListener::from_std(socket.into())
        };
        bind((Ipv6Addr::UNSPECIFIED, port).into()).or_else(|ipv6| {
            if ipv6.kind() == io::ErrorKind::AddrInUse {
                return Err(ipv6);
            }
            bind((Ipv4Addr::UNSPECIFIED, port).into())
        })
    }

    async fn accept(listener: TcpListener, server: crate::ServerPtr) {
        let mut on_link = OnLink::default();
        let mut rate = RateBudget::default();
        loop {
            let (stream, peer) = match listener.accept().await {
                Ok(connection) => connection,
                Err(err) => {
                    log::warn!("LAN accept failed: {err}");
                    return;
                }
            };
            let Ok(local) = stream.local_addr() else {
                continue;
            };
            if !hosting()
                || !on_link.accepts(local, peer)
                || !rate.admit(hbb_common::try_into_v4(peer).ip(), 8, 64)
            {
                continue;
            }
            if let Err(err) = stream.set_nodelay(true) {
                log::trace!("LAN TCP_NODELAY: {err}");
            }
            let stream = Stream::from(stream, local);
            let server = Arc::clone(&server);
            tokio::spawn(async move {
                if let Err(err) =
                    crate::server::create_mydesk_lan_connection(server, stream, peer).await
                {
                    log::trace!("LAN session from {peer}: {err}");
                }
            });
        }
    }
}

#[cfg(not(target_os = "ios"))]
pub(crate) use host::{hosting, Listener, Replies};

#[derive(Clone, Copy, Default)]
pub(crate) struct RendezvousIdentity {
    key: Option<PeerKey>,
    finished: bool,
    intranet: bool,
    pub(crate) https_key: Option<PeerKey>,
    pub(crate) https_pending: bool,
    pub(crate) https_requested: bool,
}

impl RendezvousIdentity {
    fn key(&self) -> Option<PeerKey> {
        self.key.or(self.https_key)
    }

    pub(crate) async fn https_key(tx: &watch::Sender<Self>) -> Option<PeerKey> {
        let mut rx = tx.subscribe();
        let status = rx.wait_for(|status| !status.https_pending).await.ok()?;
        status.https_key
    }

    pub(crate) fn record(
        tx: &watch::Sender<Self>,
        id: &str,
        root: &str,
        signed: &[u8],
        intranet: bool,
    ) {
        if signed.is_empty() {
            return;
        }
        let root = if root.is_empty() {
            config::RS_PUB_KEY
        } else {
            root
        };
        if let Some(key) = signed_key(id, root, signed) {
            tx.send_if_modified(|identity| {
                if identity.key.is_some_and(|current| current != key) {
                    return false;
                }
                let changed = identity.key.is_none() || intranet && !identity.intranet;
                identity.key = Some(key);
                identity.intranet |= intranet;
                changed
            });
        }
    }
}

fn signed_key(id: &str, root: &str, signed: &[u8]) -> Option<PeerKey> {
    let root = crate::get_rs_pk(root)?;
    let (signed_id, key) = crate::decode_id_pk(signed, &root).ok()?;
    (signed_id == id).then_some(key)
}

fn cache_path(id: &str, other_server: &str, key: &str) -> PathBuf {
    let mut servers = if other_server.is_empty() {
        Config::get_rendezvous_servers()
    } else {
        vec![other_server.to_owned()]
    };
    servers.sort();
    let server = servers.first().map_or("", String::as_str);
    let root = crate::md_account_gate::rendezvous_key(server, key.to_owned());
    let root = if root.is_empty() {
        config::RS_PUB_KEY
    } else {
        &root
    };
    let digest = Sha256::digest(format!("{}\0{root}\0{id}", servers.join(",")));
    Config::path(format!("mydesk-lan-keys/{digest:x}"))
}

async fn load_cache(path: PathBuf) -> Option<PeerKey> {
    match tokio::task::spawn_blocking(move || std::fs::read(path)).await {
        Ok(Ok(bytes)) => bytes.try_into().ok(),
        Ok(Err(err)) if err.kind() == io::ErrorKind::NotFound => None,
        Ok(Err(err)) => {
            log::warn!("Read LAN identity cache: {err}");
            None
        }
        Err(err) => {
            log::warn!("Read LAN identity cache: {err}");
            None
        }
    }
}

fn save_cache(path: PathBuf, key: PeerKey) {
    tokio::task::spawn_blocking(move || {
        let result = (|| -> io::Result<()> {
            if std::fs::read(&path).is_ok_and(|previous| previous == key) {
                return Ok(());
            }
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir)?;
            }
            let tmp = path.with_extension(Uuid::new_v4().to_string());
            std::fs::write(&tmp, key)?;
            if let Err(err) = std::fs::rename(&tmp, &path) {
                if let Err(cleanup) = std::fs::remove_file(&tmp) {
                    log::warn!("Remove temporary LAN identity cache entry: {cleanup}");
                }
                return Err(err);
            }
            Ok(())
        })();
        if let Err(err) = result {
            log::warn!("Store LAN identity cache: {err}");
        }
    });
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Trust {
    Verified,
    Unverified,
    Mismatch,
}

fn trust(key: PeerKey, current: Option<PeerKey>, cached: Option<PeerKey>) -> Trust {
    match current.or(cached) {
        Some(expected) if expected == key => Trust::Verified,
        Some(_) => Trust::Mismatch,
        None => Trust::Unverified,
    }
}

struct Endpoint {
    local: Ipv4Addr,
    addr: SocketAddr,
    key: PeerKey,
}

async fn probe_interface(
    link: Link,
    id: &str,
    nonce: &[u8],
    query: &[u8],
    endpoints: &mpsc::Sender<Endpoint>,
) -> ResultType<()> {
    let Some((local, broadcast)) = link.broadcast() else {
        return Ok(());
    };
    let socket = UdpSocket::bind((local, 0)).await?;
    socket.set_broadcast(true)?;
    socket.send_to(query, (broadcast, DISCOVERY_PORT)).await?;
    let mut buf = [0; MAX_PROBE_BYTES * MAX_REPLY_FACTOR + 1];
    loop {
        let (len, source) = socket.recv_from(&mut buf).await?;
        if source.port() != DISCOVERY_PORT || !link.accepts(source) {
            continue;
        }
        let Some((port, key)) = decode_reply(&buf[..len], id, nonce, query.len()) else {
            continue;
        };
        let addr = SocketAddr::new(source.ip(), port);
        if endpoints.send(Endpoint { local, addr, key }).await.is_err() {
            return Ok(());
        }
    }
}

async fn probe(id: String, endpoints: mpsc::Sender<Endpoint>) -> ResultType<()> {
    let started = Instant::now();
    let nonce = hbb_common::rand::random::<[u8; NONCE_BYTES]>();
    let query = discovery(PROBE, &id, &nonce, 0, &[])?;
    let links =
        time::timeout_at(started + DISCOVERY_TIME, tokio::task::spawn_blocking(links)).await??;
    let mut probes = FuturesUnordered::new();
    for link in links {
        probes.push(probe_interface(link, &id, &nonce, &query, &endpoints));
    }
    let _deadline = time::timeout_at(started + DISCOVERY_TIME, async {
        while let Some(result) = probes.next().await {
            if let Err(err) = result {
                log::trace!("LAN probe: {err}");
            }
        }
    })
    .await;
    Ok(())
}

fn signed_share(message: &[u8], peer: &str, key: &PeerKey) -> ResultType<([u8; 32], u32)> {
    let msg = Message::parse_from_bytes(message)?;
    let Some(message::Union::SignedId(signed)) = msg.union else {
        bail!("Expected signed LAN identity");
    };
    let (id, share, fingerprint, version) =
        crate::decode_id_pk_dtls(&signed.id, &sign::PublicKey(*key))?;
    if id != peer || !fingerprint.is_empty() || version == 0 {
        bail!("Invalid signed LAN identity");
    }
    Ok((share, version))
}

async fn dial(peer: &str, endpoint: Endpoint) -> ResultType<(Stream, PeerKey)> {
    let socket = TcpSocket::new_v4()?;
    socket.bind(SocketAddrV4::new(endpoint.local, 0).into())?;
    let stream = socket.connect(endpoint.addr).await?;
    stream.set_nodelay(true)?;
    let local = stream.local_addr()?;
    let mut stream = Stream::from(stream, local);
    stream.set_max_packet_length(4096);
    let message = stream
        .next()
        .await
        .ok_or_else(|| anyhow!("LAN peer closed during handshake"))??;
    let (share, advertised) = signed_share(&message, peer, &endpoint.key)?;
    let (asymmetric_value, symmetric_value, key) = crate::create_symmetric_key_msg(share);
    let picked = tcp::kx_version_for(advertised);
    let mut message = Message::new();
    message.set_public_key(PublicKey {
        asymmetric_value: asymmetric_value.clone(),
        symmetric_value,
        kx_version: picked,
        ..Default::default()
    });
    stream.send(&message).await?;
    stream.set_negotiated_key(
        key,
        true,
        &tcp::KxTranscript {
            initiator_pk: &asymmetric_value,
            responder_pk: &share,
            advertised,
            picked,
        },
    )?;
    let ready = stream
        .next()
        .await
        .ok_or_else(|| anyhow!("LAN peer closed before key confirmation"))??;
    if ready.as_ref() != READY {
        bail!("Invalid LAN key confirmation");
    }
    stream.set_max_packet_length(usize::MAX);
    Ok((stream, endpoint.key))
}

async fn lan_leg(
    id: &str,
    cache: PathBuf,
    mut identity: watch::Receiver<RendezvousIdentity>,
    dialing: &AtomicBool,
) -> Option<(Stream, PeerKey, Trust)> {
    let (tx, mut rx) = mpsc::channel(MAX_CANDIDATES);
    let mut probe_task = JoinSet::new();
    let peer = id.to_owned();
    probe_task.spawn(async move {
        if let Err(err) = probe(peer, tx).await {
            log::trace!("LAN probe: {err}");
        }
    });
    let cached = load_cache(cache).await;
    let mut seen = HashSet::new();
    let mut dials = FuturesUnordered::new();
    let mut candidates = Vec::new();
    let mut probing = true;
    let mut identity_deadline: Option<Instant> = None;
    loop {
        let status = *identity.borrow_and_update();
        let key = status.key();
        if let Some(index) = candidates
            .iter()
            .position(|(_, candidate)| trust(*candidate, key, cached) == Trust::Verified)
        {
            let (stream, key) = candidates.swap_remove(index);
            return Some((stream, key, Trust::Verified));
        }
        if key.is_some() || status.finished && cached.is_some() && !status.https_pending {
            candidates.clear();
        }
        if !candidates.is_empty()
            && cached.is_none()
            && key.is_none()
            && !status.https_pending
            && (status.finished
                || identity_deadline.is_some_and(|deadline| Instant::now() >= deadline))
        {
            let (stream, key) = candidates.swap_remove(0);
            return Some((stream, key, Trust::Unverified));
        }
        if !probing && dials.is_empty() && candidates.is_empty() {
            return None;
        }
        tokio::select! {
            _ = async {
                if let Some(deadline) = identity_deadline {
                    time::sleep_until(deadline).await;
                }
            }, if identity_deadline.is_some() && !candidates.is_empty() && !status.https_pending => {}
            change = identity.changed(), if !status.finished || status.https_pending => {
                if change.is_err() { return None }
            }
            endpoint = rx.recv(), if probing => {
                if let Some(endpoint) = endpoint {
                    if key.map_or(true, |key| key == endpoint.key)
                        && seen.insert(endpoint.addr.ip())
                    {
                        dialing.store(true, Ordering::Relaxed);
                        dials.push(time::timeout(HANDSHAKE_TIME, dial(id, endpoint)));
                    }
                    if seen.len() >= MAX_CANDIDATES {
                        probing = false;
                        probe_task.abort_all();
                    }
                } else {
                    probing = false;
                }
            }
            outcome = dials.next(), if !dials.is_empty() => {
                if let Some(Ok(Ok(candidate))) = outcome {
                    if cached.is_none() {
                        identity_deadline.get_or_insert_with(|| Instant::now() + HBBS_IDENTITY_GRACE);
                    }
                    candidates.push(candidate);
                }
            }
        }
    }
}

pub(crate) type StartResult = ResultType<(
    (
        Stream,
        bool,
        Option<Vec<u8>>,
        Option<crate::kcp_stream::KcpStream>,
        &'static str,
        crate::md_same_account::https::Grants,
    ),
    (i32, String),
    bool,
)>;

async fn wait_for_hbbs_grant(
    normal: impl std::future::Future<Output = StartResult>,
    identity: &watch::Sender<RendezvousIdentity>,
    key: PeerKey,
    trust: Trust,
) -> Option<StartResult> {
    let mut updates = identity.subscribe();
    let status = *updates.borrow();
    if status.https_key == Some(key)
        || !(status.intranet || status.https_requested && trust == Trust::Verified)
    {
        return None;
    }
    tokio::select! {
        biased;
        _ = updates.wait_for(|status| status.https_key == Some(key)) => None,
        _ = time::sleep(HBBS_GRANT_GRACE) => None,
        result = normal => Some(result),
    }
}

pub(crate) async fn race(
    id: &str,
    other_server: &str,
    key: &str,
    identity: &watch::Sender<RendezvousIdentity>,
    normal: impl std::future::Future<Output = StartResult>,
) -> StartResult {
    if !crate::common::is_valid_untrusted_peer_id(id) {
        return normal.await;
    }
    let cache = cache_path(id, other_server, key);
    let dialing = AtomicBool::new(false);
    let lan = lan_leg(id, cache.clone(), identity.subscribe(), &dialing);
    tokio::pin!(lan, normal);
    let mut fallback = None;
    loop {
        tokio::select! {
            biased;
            candidate = &mut lan => {
                if let Some((stream, key, trust)) = candidate {
                    if fallback.is_none() {
                        if let Some(result) =
                            wait_for_hbbs_grant(normal.as_mut(), identity, key, trust).await
                        {
                            if result.as_ref().is_ok_and(|((stream, _, _, _, _, grants), _, _)| {
                                grants.has_legacy(stream)
                            }) {
                                return cache_normal(result, identity, cache);
                            }
                            if let Err(err) = &result {
                                log::trace!("Rendezvous setup during LAN grant wait failed: {err}");
                            }
                            fallback = Some(result);
                        }
                    }
                    // The cache can start the grace period while HTTPS is pending.
                    // Recheck the authoritative key before committing to the LAN stream.
                    let https_key = RendezvousIdentity::https_key(identity).await;
                    let current = identity.borrow().key.or(https_key);
                    if !current.is_some_and(|current| current != key) {
                        let (pk, kind) = if trust == Trust::Verified {
                            if current == Some(key) {
                                save_cache(cache, key);
                            }
                            (Some(key.to_vec()), VERIFIED)
                        } else {
                            (None, UNVERIFIED)
                        };
                        return Ok((
                            (stream, true, pk, None, kind, Default::default()),
                            (0, String::new()),
                            false,
                        ));
                    }
                }
                let result = match fallback {
                    Some(result) => result,
                    None => normal.await,
                };
                return cache_normal(result, identity, cache);
            }
            result = &mut normal, if fallback.is_none() => {
                // A legacy plaintext result can be returned immediately when there is no
                // LAN candidate. Let an already-dialing LAN peer finish its secure handshake.
                if result.as_ref().is_ok_and(|((stream, _, _, _, _, _), _, _)| {
                    stream.is_secured() || !dialing.load(Ordering::Relaxed)
                }) {
                    return cache_normal(result, identity, cache);
                }
                fallback = Some(result);
                identity.send_modify(|status| status.finished = true);
            }
        }
    }
}

fn cache_normal(
    result: StartResult,
    identity: &watch::Sender<RendezvousIdentity>,
    cache: PathBuf,
) -> StartResult {
    if let Ok(connection) = &result {
        let ((stream, _, pk, _, _, _), _, _) = connection;
        if let Some(key) = identity.borrow().key() {
            if stream.is_secured() && pk.as_deref() == Some(key.as_slice()) {
                save_cache(cache, key);
            }
        }
    }
    result
}

pub(crate) async fn confirm_unverified(
    interface: &impl crate::client::Interface,
    receiver: &mut mpsc::UnboundedReceiver<crate::client::Data>,
) -> bool {
    use crate::client::Data;
    let request = Uuid::new_v4();
    if !interface.mydesk_lan_unverified(request) {
        return false;
    }
    while let Some(data) = receiver.recv().await {
        match data {
            Data::MydeskLanDecision(id, allow) if id == request => return allow,
            Data::Close => return false,
            _ => {}
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::rendezvous_proto::IdPk;

    #[test]
    fn on_link_sources_require_an_eligible_prefix_and_address_scope() {
        let ipv4 = Link {
            addr: "192.168.42.10".parse().unwrap(),
            prefix: 24,
            index: 2,
        };
        assert!(ipv4.accepts("192.168.42.11:5000".parse().unwrap()));
        assert!(ipv4.accepts("[::ffff:192.168.42.11]:5000".parse().unwrap()));
        for rejected in [
            "192.168.42.255",
            "192.168.42.0",
            "192.168.42.10",
            "192.168.43.11",
            "10.9.0.5",
            "100.64.1.2",
            "172.32.1.2",
            "8.8.8.8",
            "127.0.0.1",
        ] {
            assert!(
                !ipv4.accepts(SocketAddr::new(rejected.parse().unwrap(), 5000)),
                "{rejected}"
            );
        }
        for (local, peer) in [("100.64.0.5", "100.64.0.6"), ("8.8.8.8", "8.8.8.9")] {
            let external = Link {
                addr: local.parse().unwrap(),
                ..ipv4
            };
            assert!(!external.accepts(SocketAddr::new(peer.parse().unwrap(), 5000)));
        }

        let ula = Link {
            addr: "fd12:3456:789a:1::1".parse().unwrap(),
            prefix: 64,
            index: 2,
        };
        assert!(ula.accepts("[fd12:3456:789a:1::2]:5000".parse().unwrap()));
        assert!(!ula.accepts("[fd12:3456:789a:2::2]:5000".parse().unwrap()));
        assert!(!ula.accepts("[2001:db8::2]:5000".parse().unwrap()));
        let global = Link {
            addr: "2001:db8::1".parse().unwrap(),
            ..ula
        };
        assert!(!global.accepts("[2001:db8::2]:5000".parse().unwrap()));
        let link_local = Link {
            addr: "fe80::1".parse().unwrap(),
            ..ula
        };
        assert!(link_local.accepts("[fe80::2%2]:5000".parse().unwrap()));
        assert!(!link_local.accepts("[fe80::2%3]:5000".parse().unwrap()));
        assert!(!link_local.accepts("[fe80:0:0:1::2%2]:5000".parse().unwrap()));
    }

    #[test]
    fn probe_round_trip_matches_exact_id_and_limits_reply_size() {
        let nonce = [41; NONCE_BYTES];
        let key = [17; sign::PUBLICKEYBYTES];
        let query = discovery(PROBE, "a", &nonce, 0, &[]).unwrap();
        let msg = RendezvousMessage::parse_from_bytes(&query).unwrap();
        let probe = msg.peer_discovery();
        let reply_bytes = reply(probe, query.len(), "a", 21118, &key)
            .unwrap()
            .unwrap();
        assert!(reply_bytes.len() <= query.len() * 2);
        assert_eq!(
            decode_reply(&reply_bytes, "a", &nonce, query.len()),
            Some((21118, key))
        );
        assert_eq!(decode_reply(&reply_bytes, "b", &nonce, query.len()), None);
        assert_eq!(
            decode_reply(&reply_bytes, "a", &[42; NONCE_BYTES], query.len()),
            None
        );
        assert_eq!(
            decode_reply(&reply_bytes, "a", &nonce, query.len() / 2),
            None
        );
        assert_eq!(reply(probe, query.len(), "b", 21118, &key).unwrap(), None);
        assert_eq!(
            reply(probe, query.len() / 2, "a", 21118, &key).unwrap(),
            None
        );
        let legacy = PeerDiscovery {
            cmd: "ping".into(),
            id: "a".into(),
            ..Default::default()
        };
        assert_eq!(reply(&legacy, query.len(), "a", 21118, &key).unwrap(), None);
    }

    #[tokio::test(start_paused = true)]
    async fn cached_lan_without_https_waits_for_a_legacy_grant() {
        use crate::md_same_account::https::Grants;
        use hbb_common::{bytes::Bytes, sodiumoxide::crypto::secretbox};

        let (identity, _) = watch::channel(RendezvousIdentity {
            https_requested: true,
            ..Default::default()
        });
        let normal = async {
            time::sleep(Duration::from_secs(2)).await;
            let (io, _peer) = tokio::io::duplex(64);
            let mut stream = Stream::Tcp(tcp::FramedStream::from(io, ([127, 0, 0, 1], 0).into()));
            stream.set_key(secretbox::Key([0; 32]));
            let grants = Grants::legacy(Bytes::from_static(&[7; 32]));
            Ok((
                (stream, false, None, None, "Relay", grants),
                (0, String::new()),
                false,
            ))
        };
        let ((stream, _, _, _, _, grants), _, _) =
            wait_for_hbbs_grant(normal, &identity, [3; 32], Trust::Verified)
                .await
                .unwrap()
                .unwrap();
        assert!(grants.has_legacy(&stream));
    }

    #[tokio::test(start_paused = true)]
    async fn cached_lan_grant_wait_is_bounded_even_while_https_is_pending() {
        let (identity, _) = watch::channel(RendezvousIdentity {
            https_pending: true,
            https_requested: true,
            ..Default::default()
        });
        let started = Instant::now();
        let wait = wait_for_hbbs_grant(
            std::future::pending(),
            &identity,
            [3; 32],
            Trust::Verified,
        );
        assert!(time::timeout(HBBS_GRANT_GRACE + Duration::from_secs(1), wait)
            .await
            .unwrap()
            .is_none());
        assert!(started.elapsed() >= HBBS_GRANT_GRACE);
    }

    #[test]
    fn identity_uses_signed_hbbs_then_cache_and_never_downgrades_a_mismatch() {
        hbb_common::sodiumoxide::init().unwrap();
        let (root, root_secret) = sign::gen_keypair();
        let (peer_key, peer_secret) = sign::gen_keypair();
        let (impostor, impostor_secret) = sign::gen_keypair();
        let signed = |key: &PeerKey, secret: &sign::SecretKey| {
            sign::sign(
                &IdPk {
                    id: "peer42".into(),
                    pk: key.to_vec().into(),
                    kx_version: 1,
                    ..Default::default()
                }
                .write_to_bytes()
                .unwrap(),
                secret,
            )
        };
        let root = crate::encode64(root.0);
        let certified = signed(&peer_key.0, &root_secret);
        let (tx, rx) = watch::channel(RendezvousIdentity::default());
        RendezvousIdentity::record(&tx, "wrong-id", &root, &certified, false);
        RendezvousIdentity::record(
            &tx,
            "peer42",
            &root,
            &signed(&impostor.0, &impostor_secret),
            false,
        );
        assert_eq!(rx.borrow().key, None);
        RendezvousIdentity::record(&tx, "peer42", &root, &certified, false);
        let current = rx.borrow().key;
        assert_eq!(current, Some(peer_key.0));
        assert_eq!(
            trust(peer_key.0, current, Some(impostor.0)),
            Trust::Verified
        );
        assert_eq!(
            trust(impostor.0, current, Some(impostor.0)),
            Trust::Mismatch
        );
        assert_eq!(trust(peer_key.0, None, Some(peer_key.0)), Trust::Verified);
        assert_eq!(trust(impostor.0, None, Some(peer_key.0)), Trust::Mismatch);
        assert_eq!(trust(peer_key.0, None, None), Trust::Unverified);

        let mut greeting = Message::new();
        greeting.set_signed_id(base::message_proto::SignedId {
            id: signed(&peer_key.0, &peer_secret).into(),
            ..Default::default()
        });
        let greeting = greeting.write_to_bytes().unwrap();
        assert_eq!(
            signed_share(&greeting, "peer42", &peer_key.0).unwrap(),
            (peer_key.0, 1)
        );
        assert!(signed_share(&greeting, "peer42", &impostor.0).is_err());
        assert!(signed_share(&greeting, "another", &peer_key.0).is_err());
    }
}
