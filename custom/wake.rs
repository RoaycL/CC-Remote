use default_net::interface::{Interface, InterfaceType};
use hbb_common::config::LanPeers;
use std::net::Ipv4Addr;

pub(super) fn interfaces() -> String {
    let mut rows = Vec::new();
    for iface in default_net::get_interfaces() {
        if !physical(&iface) {
            continue;
        }
        let Some(mac) = iface.mac_addr else {
            continue;
        };
        if mac.0 & 1 != 0 {
            continue;
        }
        let mac = mac.to_string();
        if mac == "00:00:00:00:00:00" {
            continue;
        }
        let kind = match iface.if_type {
            InterfaceType::Wireless80211 => Some("wifi"),
            InterfaceType::Ethernet
            | InterfaceType::FastEthernetT
            | InterfaceType::FastEthernetFx
            | InterfaceType::GigabitEthernet => Some("wired"),
            _ => None,
        };
        for ipv4 in iface.ipv4 {
            if ipv4.addr.is_unspecified()
                || ipv4.addr.is_loopback()
                || ipv4.addr.is_multicast()
                || !(1..=30).contains(&ipv4.prefix_len)
            {
                continue;
            }
            let broadcast = Ipv4Addr::from(u32::from(ipv4.addr) | !u32::from(ipv4.netmask));
            rows.push(
                serde_json::json!({
                    "name": iface.name,
                    "mac": mac,
                    "ipv4": ipv4.addr.to_string(),
                    "netmask": ipv4.netmask.to_string(),
                    "broadcast": broadcast.to_string(),
                    "kind": kind,
                })
                .to_string(),
            );
        }
    }
    rows.sort_unstable();
    rows.dedup();
    rows.truncate(32);
    format!("[{}]", rows.join(","))
}

fn physical(iface: &Interface) -> bool {
    if !iface.is_up()
        || iface.is_loopback()
        || iface.is_point_to_point()
        || matches!(
            iface.if_type,
            InterfaceType::Tunnel | InterfaceType::Loopback
        )
    {
        return false;
    }
    let name = iface.name.to_ascii_lowercase();
    if [
        "awdl",
        "llw",
        "utun",
        "tap",
        "tun",
        "bridge",
        "br-",
        "docker",
        "veth",
        "virbr",
        "vbox",
        "vmnet",
        "vnic",
        "vethernet",
        "tailscale",
        "zt",
        "wg",
        "gif",
        "stf",
        "ipsec",
        "dummy",
        "bond",
        "vlan",
        "ham",
        "p2p",
    ]
    .iter()
    .any(|prefix| name.starts_with(prefix))
        || name.strip_prefix("br").is_some_and(|suffix| {
            !suffix.is_empty() && suffix.bytes().all(|byte| byte.is_ascii_digit())
        })
    {
        return false;
    }
    #[cfg(target_os = "linux")]
    if std::path::Path::new("/sys/devices/virtual/net")
        .join(&iface.name)
        .exists()
    {
        return false;
    }
    for label in [&iface.friendly_name, &iface.description]
        .into_iter()
        .flatten()
    {
        let label = label.to_ascii_lowercase();
        if [
            "virtual",
            "vmware",
            "virtualbox",
            "hyper-v",
            "vethernet",
            "loopback",
            "docker",
            "vpn",
            "wireguard",
            "tailscale",
            "zerotier",
            "tunnel",
            "tap-windows",
        ]
        .iter()
        .any(|word| label.contains(word))
        {
            return false;
        }
    }
    true
}

pub(super) fn has_lan_mac(id: &str) -> bool {
    LanPeers::load().peers.iter().any(|peer| {
        peer.id == id
            && peer
                .ip_mac
                .values()
                .any(|mac| mac.parse::<default_net::mac::MacAddr>().is_ok())
    })
}
