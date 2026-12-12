// MyDesk: UDP past a proxy's TUN (included into hbb_common as `md_egress`).
//
// A proxy in TUN mode (Surge enhanced mode, Clash/sing-box TUN) takes the
// default route, so every UDP socket bound to 0.0.0.0 leaves through it: the
// NAT test reaches hbbs from the proxy's exit, STUN reports that exit as this
// machine's public address, and no punch can succeed (log of 2026-12-09:
// "UDP NAT test ... success=false", srflx = the proxy's exit). The system
// resolver hands out fake addresses (198.18.0.0/15) on top.
//
// When the default route is such a tunnel, the sockets that discover and
// carry a punch are pinned to the physical network card instead (macOS
// IP_BOUND_IF, Windows IP_UNICAST_IF), as WireGuard and Tailscale do, and a
// fake address is resolved again through that card. Measured on a Mac with
// Surge enhanced mode: STUN through the TUN answered with the proxy's exit,
// pinned to en0 with the real public address. A proxy whose "strict route"
// firewalls everything outside the tunnel defeats this; the punch then fails
// as before. Without a tunnel on the default route nothing changes.

use std::{
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket},
    sync::Mutex,
    time::{Duration, Instant},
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
}

static CACHE: Mutex<Option<(Instant, Option<Physical>)>> = Mutex::new(None);
const CACHE_FOR: Duration = Duration::from_secs(10);

/// The physical card to send through, when the default route is a tunnel
/// and the bypass is on. Cached briefly: it is asked once per socket.
#[cfg(any(target_os = "macos", windows))]
pub fn bypass() -> Option<Physical> {
    if crate::config::Config::get_option(OPTION) == "N" {
        return None;
    }
    let mut cache = CACHE.lock().unwrap();
    if let Some((at, found)) = *cache {
        if at.elapsed() < CACHE_FOR {
            return found;
        }
    }
    let found = detect();
    if let Some(found) = found {
        log::debug!("TUN on the default route; UDP punches go through {found:?}");
    }
    *cache = Some((Instant::now(), found));
    found
}

#[cfg(not(any(target_os = "macos", windows)))]
pub fn bypass() -> Option<Physical> {
    None
}

#[cfg(any(target_os = "macos", windows))]
fn detect() -> Option<Physical> {
    use md_netdev::interface::{get_default_interface, get_interfaces};
    match get_default_interface() {
        Ok(default) => {
            if is_physical(&default)
                || default.ipv4.iter().any(|n| matches!(n.addr.octets(), [100, 64..=127, _, _]))
            {
                return None;
            }
        }
        // On Windows netdev can omit the active TUN. Only
        // fall back when the route itself selects a known fake-IP address.
        #[cfg(windows)]
        Err(_) if md_netdev::interface::get_local_ipaddr().is_some_and(is_fake_ip) => {}
        Err(_) => return None,
    }
    get_interfaces()
        .into_iter()
        // netdev fills `gateway` only for the default route's card (here the
        // tunnel), so a physical card is not required to have one.
        .filter(|i| is_physical(i))
        .filter_map(|i| {
            let ipv4 = i.ipv4.iter().map(|n| n.addr).find(|ip| ip.is_private())?;
            let gateway = i.gateway.as_ref().and_then(|g| match g.ip_addr {
                IpAddr::V4(ip) => Some(ip),
                _ => None,
            });
            let wireless = !matches!(i.if_type, md_netdev::interface::InterfaceType::Ethernet);
            Some(((i.gateway.is_none(), wireless, i.index), Physical {
                index: i.index,
                ipv4,
                gateway,
            }))
        })
        // One with a known gateway first, wired before wireless, then the
        // lower index.
        .min_by_key(|(key, _)| *key)
        .map(|(_, p)| p)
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

/// A STUN endpoint and its socket must use the same route. A proxy's
/// synthetic address has no meaning on the physical interface.
pub fn srflx_socket(
    host: String,
    addr: SocketAddr,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = Option<(UdpSocket, SocketAddr)>> + Send>> {
    Box::pin(async move { punch_socket(&host, addr).await })
}

/// The NAT classification comes from TCP. A measured UDP mapping is
/// independent, but explicit relay and proxy policies still take priority.
pub fn relay_v4(forced: bool, symmetric: bool, tcp_disabled: bool, udp_port: i32) -> bool {
    forced || ((symmetric || tcp_disabled) && !(1..=65535).contains(&udp_port))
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
    servers.extend([Ipv4Addr::new(1, 1, 1, 1), Ipv4Addr::new(8, 8, 8, 8)]);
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
            if !servers.iter().any(|s| IpAddr::V4(*s) == from.ip()) {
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

/// `addr` resolved for `host`; a fake address is replaced by the real one
/// when the bypass is on. Port kept.
pub async fn real_addr(host: &str, addr: SocketAddr) -> SocketAddr {
    if !is_fake_ip(addr.ip()) {
        return addr;
    }
    let Some(card) = bypass() else {
        return addr;
    };
    let name = host_only(host);
    match resolve_v4(name, &card).await {
        Some(ip) => SocketAddr::new(IpAddr::V4(ip), addr.port()),
        None => addr,
    }
}

/// For the NAT test and the punch: under a proxy's TUN, a socket pinned to the
/// physical card and the real address of `target` (resolved by the caller as
/// `resolved`). None leaves the caller to bind as upstream does.
pub async fn punch_socket(target: &str, resolved: SocketAddr) -> Option<(UdpSocket, SocketAddr)> {
    let card = bypass()?;
    let real = real_addr(target, resolved).await;
    if !real.is_ipv4() || is_fake_ip(real.ip()) {
        return None;
    }
    let socket = udp_v4(&card).map_err(|err| {
        log::trace!("Could not bind the UDP socket to the physical card: {err}");
    }).ok()?;
    Some((socket, real))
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
        if card.is_some() {
            let fake: std::net::SocketAddr = "198.18.51.193:21116".parse().unwrap();
            println!("real: {}", super::real_addr("hbbs.roayc.com:21116", fake).await);
        }
    }
}
