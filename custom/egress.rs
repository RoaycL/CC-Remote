// MyDesk: UDP past a proxy's TUN (included into hbb_common as `md_egress`).
//
// A proxy in TUN mode (Surge enhanced mode, Clash/sing-box TUN) takes the
// default route, so every UDP socket bound to 0.0.0.0 leaves through it: the
// NAT test reaches hbbs from the proxy's exit, STUN reports that exit as this
// machine's public address, and no punch can succeed (log of 2026-12-09:
// "UDP NAT test ... success=false", srflx = the proxy's exit). The system
// resolver hands out fake addresses (198.18.0.0/15) on top.
//
// ICE measures the system route alongside the eligible physical interfaces.
// Each mapping stays on the socket that obtained it. A failed physical route
// must not discard a working system route, including a LAN gateway with DNS
// interception. Explicit proxy and tunnel-only policies take precedence.

use std::{
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket},
    time::Duration,
};

/// 'N' turns the bypass off (a VPN whose policy must carry every packet).
pub const OPTION: &str = "mydesk-bypass-tun";

/// Fake-IP range handed out by proxy resolvers (RFC 2544 benchmark block).
pub fn is_fake_ip(ip: IpAddr) -> bool {
    let ip = match ip {
        IpAddr::V6(ip) => match ip.to_ipv4_mapped() {
            Some(ip) => ip,
            None => return false,
        },
        IpAddr::V4(ip) => ip,
    };
    matches!(ip.octets(), [198, 18 | 19, _, _])
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Physical {
    pub index: u32,
    pub ipv4: Ipv4Addr,
    pub gateway: Option<Ipv4Addr>,
    default_path: bool,
}

// Bound extra sockets per STUN server, even on hosts with many adapters.
const MAX_PHYSICAL_ROUTES: usize = 2;

#[cfg(any(target_os = "macos", windows))]
fn physical_routes(include_gateway: bool) -> Vec<Physical> {
    use md_netdev::interface::{get_interfaces, get_local_ipaddr, InterfaceType};

    if crate::config::Config::get_option(OPTION) == "N" || crate::config::Config::is_proxy() {
        return vec![];
    }
    // Take one snapshot per gathering round, including ICE restarts. The OS
    // may reuse a previously selected interface index after a network change.
    let Some(IpAddr::V4(source)) = get_local_ipaddr() else {
        return vec![];
    };
    let interfaces = get_interfaces();
    let default_index = match interfaces.iter().find(|i| i.ipv4.iter().any(|n| n.addr == source)) {
        Some(i) if i.ipv4.iter().any(|n| matches!(n.addr.octets(), [100, 64..=127, _, _])) => return vec![],
        Some(i) if is_physical(i) && include_gateway => Some(i.index),
        Some(i) if is_physical(i) => return vec![],
        Some(_) => None,
        // Windows can omit the active TUN from adapter enumeration.
        None if cfg!(windows) && is_fake_ip(source.into()) => None,
        None => return vec![],
    };
    let mut cards = Vec::new();
    for i in interfaces.iter().filter(|i| is_physical(i)) {
        if default_index.is_some_and(|index| index != i.index) {
            continue;
        }
        let Some(ipv4) = i.ipv4.iter().map(|n| n.addr).find(|ip| ip.is_private()) else {
            continue;
        };
        let gateway = i.gateway.as_ref().and_then(|g| match g.ip_addr {
            IpAddr::V4(ip) if !ip.is_unspecified() => Some(ip),
            _ => None,
        });
        let wireless = !matches!(i.if_type, InterfaceType::Ethernet | InterfaceType::Ethernet3Megabit
            | InterfaceType::FastEthernetT | InterfaceType::FastEthernetFx | InterfaceType::GigabitEthernet);
        cards.push(((gateway.is_none(), wireless, i.index), Physical { index: i.index, ipv4, gateway, default_path: default_index.is_some() }));
    }
    cards.sort_by_key(|(rank, _)| *rank);
    cards.dedup_by_key(|(_, card)| card.index);
    cards.into_iter().take(MAX_PHYSICAL_ROUTES).map(|(_, card)| card).collect()
}

#[cfg(not(any(target_os = "macos", windows)))]
fn physical_routes(_include_gateway: bool) -> Vec<Physical> {
    vec![]
}

pub fn bypass() -> Option<Physical> {
    physical_routes(false).into_iter().next()
}

#[cfg(any(target_os = "macos", windows))]
fn is_physical(i: &md_netdev::interface::Interface) -> bool {
    use md_netdev::interface::InterfaceType::*;
    let names = [
        Some(i.name.as_str()),
        i.friendly_name.as_deref(),
        i.description.as_deref(),
    ];
    let tunnel = i.is_point_to_point()
        || i.is_loopback()
        || matches!(i.if_type, Ppp | Tunnel | Loopback)
        || names.iter().flatten().any(|n| {
            let n = n.to_ascii_lowercase();
            n.starts_with("utun")
                || n.starts_with("tun")
                || ["wintun", "tunnel", "tap-", "virtual", "hyper-v", "vmware", "meta", "clash", "sing"]
                    .iter()
                    .any(|w| n.contains(w))
        });
    i.is_up()
        && !tunnel
        && if cfg!(windows) {
            matches!(
                i.if_type,
                Ethernet | Ethernet3Megabit | FastEthernetT | FastEthernetFx | GigabitEthernet
                    | Wireless80211
            )
        } else {
            ["en", "eth", "wl"].iter().any(|p| i.name.starts_with(p))
        }
}

/// Pins an IPv4 UDP socket to `card`.
pub fn pin_v4(socket: &UdpSocket, card: &Physical) -> io::Result<()> {
    pin_v4_raw(socket, card.index)
}

#[cfg(target_os = "macos")]
fn pin_v4_raw(socket: &UdpSocket, index: u32) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    let value = index as libc::c_int;
    let rc = unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::IPPROTO_IP,
            libc::IP_BOUND_IF,
            &value as *const _ as *const libc::c_void,
            std::mem::size_of_val(&value) as libc::socklen_t,
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(windows)]
fn pin_v4_raw(socket: &UdpSocket, index: u32) -> io::Result<()> {
    use std::os::windows::io::AsRawSocket;
    const IPPROTO_IP: i32 = 0;
    const IP_UNICAST_IF: i32 = 31;
    #[link(name = "ws2_32")]
    extern "system" {
        fn setsockopt(s: usize, level: i32, name: i32, value: *const u8, len: i32) -> i32;
        fn WSAGetLastError() -> i32;
    }
    // IPv4 takes the index in network byte order.
    let value = index.to_be();
    let rc = unsafe {
        setsockopt(
            socket.as_raw_socket() as usize,
            IPPROTO_IP,
            IP_UNICAST_IF,
            &value as *const u32 as *const u8,
            4,
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(unsafe { WSAGetLastError() }))
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn pin_v4_raw(_: &UdpSocket, _: u32) -> io::Result<()> {
    Ok(())
}

/// An IPv4 UDP socket on any port, pinned to `card`, non-blocking.
pub fn udp_v4(card: &Physical) -> io::Result<UdpSocket> {
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))?;
    pin_v4(&socket, card)?;
    socket.set_nonblocking(true)?;
    Ok(socket)
}

#[cfg(feature = "webrtc")]
pub fn srflx_routes() -> Vec<webrtc::ice::agent::agent_gather::StunRoute> {
    use webrtc::ice::agent::agent_gather::StunRoute;
    physical_routes(true)
        .into_iter()
        .map(|card| -> StunRoute {
            std::sync::Arc::new(move |host, addr| {
                if card.default_path && (!is_fake_ip(addr.ip()) || card.gateway.is_none()) {
                    return None;
                }
                Some(Box::pin(async move { route_socket(card, &host, addr).await }))
            })
        })
        .collect()
}

/// The NAT classification comes from TCP. A measured UDP mapping is
/// independent, but explicit relay and proxy policies still take priority.
pub fn relay_v4(forced: bool, symmetric: bool, tcp_disabled: bool, udp_port: i32) -> bool {
    forced || !(0..=65535).contains(&udp_port) || ((symmetric || tcp_disabled) && udp_port == 0)
}

/// The real IPv4 address of `host`, asked through `card` (the system
/// resolver answers with a fake one under the proxy): the router first, then
/// two public resolvers, all at once; the first answer wins.
pub async fn resolve_v4(host: &str, card: &Physical) -> Option<Ipv4Addr> {
    let query = dns_query(host)?;
    let mut servers = vec![];
    if let Some(gateway) = card.gateway {
        servers.push(gateway);
    }
    // On a physical default route a LAN gateway can itself supply Fake-IP.
    // Keep this additional lookup on that gateway, including on Windows.
    if !card.default_path {
        servers.extend([Ipv4Addr::new(1, 1, 1, 1), Ipv4Addr::new(8, 8, 8, 8)]);
    }
    if servers.is_empty() {
        return None;
    }
    let socket = tokio::net::UdpSocket::from_std(udp_v4(card).ok()?).ok()?;
    for server in &servers {
        let _ = socket.send_to(&query, (*server, 53)).await;
    }
    let mut buf = [0u8; 1500];
    let answer = tokio::time::timeout(Duration::from_millis(1500), async {
        loop {
            let Ok((n, from)) = socket.recv_from(&mut buf).await else {
                return None;
            };
            if from.port() != 53 || !servers.iter().any(|s| IpAddr::V4(*s) == from.ip()) {
                continue;
            }
            if let Some(ip) = dns_answer(&buf[..n], &query[..2]) {
                if !is_fake_ip(IpAddr::V4(ip)) {
                    return Some(ip);
                }
            }
        }
    })
    .await
    .ok()
    .flatten();
    if answer.is_none() {
        log::debug!("No direct DNS answer for {host}");
    }
    answer
}

// Resolve and bind using exactly the same snapshot. A synthetic address is
// still valid for the system route, never for a socket pinned past its TUN.
async fn route_socket(
    card: Physical,
    target: &str,
    resolved: SocketAddr,
) -> Option<(UdpSocket, SocketAddr)> {
    if !resolved.is_ipv4() {
        return None;
    }
    let addr = if is_fake_ip(resolved.ip()) {
        let ip = resolve_v4(host_only(target), &card).await?;
        SocketAddr::new(ip.into(), resolved.port())
    } else {
        resolved
    };
    let socket = udp_v4(&card).map_err(|err| {
        log::trace!("Could not bind UDP interface {}: {err}", card.index);
    }).ok()?;
    Some((socket, addr))
}

pub type PunchRoute<'a> =
    futures::future::BoxFuture<'a, Option<(tokio::net::UdpSocket, SocketAddr)>>;

/// Extra UDP routes only where the physical path or its DNS can differ.
pub fn punch_routes(host: &str, server: SocketAddr) -> Vec<PunchRoute<'_>> {
    if !server.is_ipv4() {
        return vec![];
    }
    physical_routes(true)
        .into_iter()
        .filter(|card| !card.default_path || (is_fake_ip(server.ip()) && card.gateway.is_some()))
        .map(|card| -> PunchRoute<'_> {
            Box::pin(async move {
                let (socket, addr) = route_socket(card, host, server).await?;
                Some((tokio::net::UdpSocket::from_std(socket).ok()?, addr))
            })
        })
        .collect()
}

/// A successful heartbeat resets the missed count. It must not permanently
/// disable recovery after a later network change.
pub fn registration_retry(missed: i64) -> Option<usize> {
    match missed {
        2 => Some(0),
        4 => Some(1),
        6 => Some(MAX_PHYSICAL_ROUTES),
        _ => None,
    }
}

/// Retry one route at a time: parallel registrations could overwrite each
/// other's lease. A fresh system socket also handles a changed DHCP gateway.
pub async fn retry_registration(
    host: &str,
    current: &crate::TargetAddr<'_>,
    rank: usize,
) -> crate::ResultType<Option<(crate::udp::FramedSocket, crate::TargetAddr<'static>)>> {
    use tokio_util::{codec::BytesCodec, udp::UdpFramed};

    if let crate::TargetAddr::Ip(addr) = current {
        if let Some(card) = physical_routes(is_fake_ip(addr.ip())).get(rank).copied() {
            if let Some((socket, target)) = route_socket(card, host, *addr).await {
                let socket = tokio::net::UdpSocket::from_std(socket)?;
                return Ok(Some((
                    crate::udp::FramedSocket::Direct(UdpFramed::new(socket, BytesCodec::new())),
                    crate::TargetAddr::Ip(target),
                )));
            }
        }
    }
    crate::socket_client::rebind_udp_for(host).await
}

fn host_only(target: &str) -> &str {
    let target = target.trim();
    if let Some(rest) = target.strip_prefix('[') {
        return rest.split(']').next().unwrap_or(rest);
    }
    match target.rsplit_once(':') {
        Some((host, port)) if !host.contains(':') && port.parse::<u16>().is_ok() => host,
        _ => target,
    }
}

fn dns_query(host: &str) -> Option<Vec<u8>> {
    let mut q = Vec::with_capacity(32 + host.len());
    let id: [u8; 2] = rand::random();
    q.extend_from_slice(&id);
    q.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for label in host.trim_end_matches('.').split('.') {
        if label.is_empty() || label.len() > 63 {
            return None;
        }
        q.push(label.len() as u8);
        q.extend_from_slice(label.as_bytes());
    }
    q.extend_from_slice(&[0, 0, 1, 0, 1]);
    Some(q)
}

/// The first A record of a response to the query with `id`.
fn dns_answer(msg: &[u8], id: &[u8]) -> Option<Ipv4Addr> {
    if msg.len() < 12 || &msg[..2] != id || msg[3] & 0x0f != 0 {
        return None;
    }
    let questions = u16::from_be_bytes([msg[4], msg[5]]);
    let answers = u16::from_be_bytes([msg[6], msg[7]]);
    let mut at = 12;
    let skip_name = |mut at: usize| -> Option<usize> {
        loop {
            let len = *msg.get(at)? as usize;
            if len & 0xc0 == 0xc0 {
                return Some(at + 2);
            }
            at += 1;
            if len == 0 {
                return Some(at);
            }
            at += len;
        }
    };
    for _ in 0..questions {
        at = skip_name(at)? + 4;
    }
    for _ in 0..answers {
        at = skip_name(at)?;
        let head = msg.get(at..at + 10)?;
        let kind = u16::from_be_bytes([head[0], head[1]]);
        let len = u16::from_be_bytes([head[8], head[9]]) as usize;
        at += 10;
        let data = msg.get(at..at + len)?;
        if kind == 1 && len == 4 {
            return Some(Ipv4Addr::new(data[0], data[1], data[2], data[3]));
        }
        at += len;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn udp_mapping_survives_symmetric_tcp_nat() {
        assert!(!relay_v4(false, true, false, 32100));
        assert!(relay_v4(true, true, false, 32100));
        assert!(relay_v4(false, true, false, 0));
        assert!(relay_v4(false, false, false, 65536));
        assert!(!relay_v4(false, false, false, 0));
    }

    #[test]
    fn registration_recovers_again_after_a_success() {
        let retries: Vec<_> = [0, 1, 2, 0, 1, 2, 3, 4, 5, 6]
            .iter().copied()
            .filter_map(registration_retry)
            .collect();
        assert_eq!(retries, vec![0, 0, 1, MAX_PHYSICAL_ROUTES]);
    }

    #[test]
    fn fake_ips() {
        assert!(is_fake_ip("198.18.51.193".parse().unwrap()));
        assert!(is_fake_ip("198.19.255.1".parse().unwrap()));
        assert!(is_fake_ip("::ffff:198.18.0.1".parse().unwrap()));
        assert!(!is_fake_ip("198.20.0.1".parse().unwrap()));
        assert!(!is_fake_ip("140.245.75.231".parse().unwrap()));
    }

    #[test]
    fn host_of_targets() {
        assert_eq!(host_only("hbbs.example.com:21116"), "hbbs.example.com");
        assert_eq!(host_only("hbbs.example.com"), "hbbs.example.com");
        assert_eq!(host_only("[2001:db8::1]:21116"), "2001:db8::1");
    }

    #[test]
    fn parses_an_a_record_after_a_cname() {
        let q = dns_query("a.example").unwrap();
        let mut r = q.clone();
        r[2] = 0x81;
        r[3] = 0x80;
        r[7] = 2; // two answers
        // CNAME pointing elsewhere, then the A record.
        r.extend_from_slice(&[0xc0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 2, 0xc0, 12]);
        r.extend_from_slice(&[0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 140, 245, 75, 231]);
        assert_eq!(dns_answer(&r, &q[..2]), Some(Ipv4Addr::new(140, 245, 75, 231)));
        let mut wrong_id = r.clone();
        wrong_id[0] ^= 1;
        assert_eq!(dns_answer(&wrong_id, &q[..2]), None);
    }
}

#[cfg(test)]
mod live {
    /// Manual: `cargo test --lib md_egress::live -- --ignored --nocapture`
    /// on a machine with a proxy's TUN on the default route.
    #[tokio::test]
    #[ignore]
    async fn on_this_machine() {
        let card = super::bypass();
        println!("bypass: {card:?}");
        #[cfg(windows)]
        if md_netdev::interface::get_local_ipaddr().is_some_and(super::is_fake_ip)
            && crate::config::Config::get_option(super::OPTION) != "N"
        {
            assert!(card.is_some(), "missing physical interface under TUN");
        }
        if let Some(card) = card {
            let fake: std::net::SocketAddr = "198.18.51.193:21116".parse().unwrap();
            let (_, addr) = super::route_socket(card, "hbbs.roayc.com:21116", fake).await.unwrap();
            assert!(!super::is_fake_ip(addr.ip()));
            assert_eq!(addr.port(), fake.port());
        }
    }
}
