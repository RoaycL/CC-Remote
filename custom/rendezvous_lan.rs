use std::net::{IpAddr, Ipv4Addr, SocketAddr};

use default_net::{interface::InterfaceType, Interface};
use hbb_common::{
    anyhow::Context,
    log,
    tcp::new_listener,
    tokio::{self, net::TcpListener},
    ResultType,
};

fn tunnel_name(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.starts_with("utun") || name.starts_with("tun") || name.contains("wintun")
}

fn is_tunnel_or_loopback(interface: &Interface) -> bool {
    interface.is_point_to_point()
        || interface.is_loopback()
        || matches!(
            interface.if_type,
            InterfaceType::Ppp | InterfaceType::Tunnel | InterfaceType::Loopback
        )
        || [
            Some(interface.name.as_str()),
            interface.friendly_name.as_deref(),
            interface.description.as_deref(),
        ]
        .into_iter()
        .flatten()
        .any(tunnel_name)
}

fn owns_ip(interface: &Interface, ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => interface.ipv4.iter().any(|net| net.addr == ip),
        IpAddr::V6(ip) => interface.ipv6.iter().any(|net| net.addr == ip),
    }
}

fn usable(ip: IpAddr, interfaces: &[Interface]) -> bool {
    let ip = match ip {
        IpAddr::V6(ip) => ip.to_ipv4_mapped().map_or(IpAddr::V6(ip), IpAddr::V4),
        ip => ip,
    };
    if ip.is_loopback() || ip.is_unspecified() {
        return false;
    }
    if let IpAddr::V4(ip) = ip {
        match ip.octets() {
            [198, 18 | 19, _, _] => return false,
            // Tailscale's routed addresses remain usable even on a tunnel interface.
            [100, 64..=127, _, _] => return true,
            _ => {}
        }
    }
    let mut owners = interfaces.iter().filter(|interface| owns_ip(interface, ip));
    match owners.next() {
        Some(interface) => !is_tunnel_or_loopback(interface) && !owners.any(is_tunnel_or_loopback),
        // netdev skips Windows interface types it doesn't recognize, including Wintun (type 53).
        None => !cfg!(windows),
    }
}

fn is_physical_lan(interface: &Interface) -> bool {
    interface.is_up()
        && !is_tunnel_or_loopback(interface)
        && if cfg!(windows) {
            matches!(
                interface.if_type,
                InterfaceType::Ethernet
                    | InterfaceType::Ethernet3Megabit
                    | InterfaceType::FastEthernetT
                    | InterfaceType::FastEthernetFx
                    | InterfaceType::GigabitEthernet
                    | InterfaceType::Wireless80211
            ) && !interface.description.as_deref().is_some_and(|name| {
                let name = name.to_ascii_lowercase();
                name.contains("virtual") || name.contains("hyper-v") || name.contains("vmware")
            })
        } else {
            ["en", "eth", "wl"]
                .iter()
                .any(|p| interface.name.starts_with(p))
        }
}

fn primary_ipv4(interfaces: &[Interface], default_ip: Option<IpAddr>) -> Option<Ipv4Addr> {
    interfaces
        .iter()
        .filter(|interface| is_physical_lan(interface))
        .filter_map(|interface| {
            let ip = interface
                .ipv4
                .iter()
                .map(|net| net.addr)
                .find(|ip| ip.is_private())?;
            let is_default = default_ip.is_some_and(|ip| owns_ip(interface, ip));
            Some((
                (!is_default, interface.gateway.is_none(), interface.index),
                ip,
            ))
        })
        .min_by_key(|(priority, _)| *priority)
        .map(|(_, ip)| ip)
}

pub(crate) async fn bind_addr(local: SocketAddr) -> ResultType<SocketAddr> {
    tokio::task::spawn_blocking(move || {
        let interfaces = default_net::get_interfaces();
        if usable(local.ip(), &interfaces) {
            return Ok(local);
        }
        // This is the route probe netdev uses to identify its default interface.
        let default = default_net::interface::get_local_ipaddr();
        let ip = primary_ipv4(&interfaces, default).context("No physical private IPv4 for LAN")?;
        Ok(SocketAddr::from((ip, 0)))
    })
    .await?
}

pub(crate) async fn usable_ipv6_candidate(ip: IpAddr) -> bool {
    match tokio::task::spawn_blocking(move || usable(ip, &default_net::get_interfaces())).await {
        Ok(usable) => usable,
        Err(err) => {
            log::trace!("Could not check IPv6 punch address: {err}");
            false
        }
    }
}

pub(crate) async fn replacement_listener(local: SocketAddr) -> ResultType<Option<TcpListener>> {
    let bind = bind_addr(local).await?;
    if bind == local {
        return Ok(None);
    }
    Ok(Some(new_listener(bind, false).await?))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn adapter(name: &str, ip: Ipv4Addr, index: u32) -> Interface {
        Interface {
            name: name.to_owned(),
            index,
            if_type: InterfaceType::Ethernet,
            flags: 1, // IFF_UP on Unix and Windows.
            ipv4: vec![default_net::ip::Ipv4Net::new(ip, 24)],
            ..Interface::dummy()
        }
    }

    #[test]
    fn rejects_unusable_addresses() {
        for ip in [
            "198.18.0.1",
            "198.19.255.254",
            "::ffff:198.18.0.1",
            "127.0.0.1",
            "0.0.0.0",
            "::1",
            "::",
        ] {
            assert!(!usable(ip.parse().unwrap(), &[]), "{ip}");
        }
    }

    #[test]
    fn classifies_physical_and_tunnel_addresses() {
        let lan = Ipv4Addr::new(192, 168, 1, 167);
        let tunnel = Ipv4Addr::new(10, 8, 0, 2);
        let tailscale = Ipv4Addr::new(100, 64, 0, 10);
        let mut windows_tunnel = adapter("{adapter-guid}", [10, 9, 0, 1].into(), 7);
        windows_tunnel.description = Some("Wintun Userspace Tunnel".to_owned());
        let interfaces = [
            adapter("en0", lan, 1),
            adapter("utun6", tunnel, 5),
            adapter("utun7", tailscale, 6),
            windows_tunnel,
        ];
        assert!(usable(lan.into(), &interfaces));
        assert!(!usable(tunnel.into(), &interfaces));
        assert!(!usable(Ipv4Addr::new(10, 9, 0, 1).into(), &interfaces));
        assert!(usable(tailscale.into(), &interfaces));
        #[cfg(windows)]
        assert!(!usable(tunnel.into(), &interfaces[..1]));
    }

    #[test]
    fn selects_a_physical_address_when_the_default_is_a_tunnel() {
        let first = Ipv4Addr::new(192, 168, 1, 167);
        let second = Ipv4Addr::new(192, 168, 2, 167);
        let tunnel = Ipv4Addr::new(198, 18, 0, 1);
        let interfaces = [
            adapter("utun6", tunnel, 1),
            adapter("en1", second, 3),
            adapter("en0", first, 2),
        ];
        assert_eq!(primary_ipv4(&interfaces, Some(tunnel.into())), Some(first));
        assert_eq!(primary_ipv4(&interfaces, Some(second.into())), Some(second));
        assert_eq!(primary_ipv4(&interfaces[..1], Some(tunnel.into())), None);
    }
}
