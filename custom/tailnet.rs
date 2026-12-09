// MyDesk: an official Tailscale install as one more LAN (included into
// custom/lan.rs as `tailnet`).
//
// When this machine is on a tailnet (an address in 100.64.0.0/10 on a tunnel
// interface), the LAN-by-ID probe also goes, unicast, to every online peer the
// local Tailscale reports, and the controlled side answers and accepts a
// tailnet source the way it does an on-link one. The connection itself is the
// LAN path's: the peer proves its ID with the key hbbs (or the cache) vouches
// for, so Tailscale only carries the packets. Nothing to log in to here; with
// no Tailscale, or Tailscale off, none of this runs.

use std::{
    net::{IpAddr, Ipv4Addr},
    sync::Mutex,
    time::{Duration, Instant},
};

use hbb_common::log;

/// 100.64.0.0/10, the range Tailscale assigns from.
pub(crate) fn in_range(ip: IpAddr) -> bool {
    match hbb_common::try_into_v4((ip, 0).into()).ip() {
        IpAddr::V4(ip) => matches!(ip.octets(), [100, 64..=127, _, _]),
        IpAddr::V6(_) => false,
    }
}

fn tunnel(interface: &default_net::Interface) -> bool {
    use default_net::interface::InterfaceType::*;
    interface.is_point_to_point()
        || matches!(interface.if_type, Tunnel | Ppp)
        || [
            Some(interface.name.as_str()),
            interface.friendly_name.as_deref(),
            interface.description.as_deref(),
        ]
        .iter()
        .flatten()
        .any(|name| {
            let name = name.to_ascii_lowercase();
            name.starts_with("utun") || name.starts_with("tailscale") || name.contains("wintun")
        })
}

/// This machine's own tailnet addresses: 100.64/10 on a tunnel interface (a
/// carrier's CGNAT address sits on the physical card and is not one).
pub(crate) fn own() -> Vec<Ipv4Addr> {
    default_net::get_interfaces()
        .into_iter()
        .filter(|i| i.is_up() && tunnel(i))
        .flat_map(|i| i.ipv4.into_iter().map(|net| net.addr))
        .filter(|ip| in_range(IpAddr::V4(*ip)))
        .collect()
}

const MAX_PEERS: usize = 32;
const PEERS_FOR: Duration = Duration::from_secs(30);
static PEERS: Mutex<Option<(Instant, Vec<Ipv4Addr>)>> = Mutex::new(None);

/// Online peers' tailnet IPv4 addresses, from the local Tailscale's CLI
/// (`status --json`), cached briefly. Blocking.
pub(crate) fn peers() -> Vec<Ipv4Addr> {
    if let Some((at, peers)) = &*PEERS.lock().unwrap() {
        if at.elapsed() < PEERS_FOR {
            return peers.clone();
        }
    }
    let peers = status_json().map(|json| parse_peers(&json)).unwrap_or_default();
    *PEERS.lock().unwrap() = Some((Instant::now(), peers.clone()));
    peers
}

fn cli() -> Vec<std::path::PathBuf> {
    let mut paths: Vec<std::path::PathBuf> = vec![];
    #[cfg(target_os = "macos")]
    paths.extend(
        [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
        ]
        .map(Into::into),
    );
    #[cfg(windows)]
    for var in ["ProgramFiles", "ProgramW6432"] {
        if let Some(dir) = std::env::var_os(var) {
            paths.push(std::path::Path::new(&dir).join("Tailscale").join("tailscale.exe"));
        }
    }
    #[cfg(target_os = "linux")]
    paths.extend(["/usr/bin/tailscale", "/usr/local/bin/tailscale"].map(Into::into));
    paths.retain(|p| p.is_file());
    paths.dedup();
    paths
}

fn status_json() -> Option<String> {
    for path in cli() {
        let mut command = std::process::Command::new(&path);
        command
            .args(["status", "--json"])
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        }
        match command.output() {
            Ok(out) if out.status.success() => {
                return String::from_utf8(out.stdout).ok();
            }
            Ok(out) => log::debug!("{} status: {}", path.display(), out.status),
            Err(err) => log::debug!("{} status: {err}", path.display()),
        }
    }
    None
}

fn parse_peers(json: &str) -> Vec<Ipv4Addr> {
    let Ok(status) = serde_json::from_str::<serde_json::Value>(json) else {
        return vec![];
    };
    let Some(peers) = status.get("Peer").and_then(|p| p.as_object()) else {
        return vec![];
    };
    let mut out: Vec<Ipv4Addr> = peers
        .values()
        .filter(|peer| peer.get("Online").and_then(|o| o.as_bool()) == Some(true))
        .filter_map(|peer| {
            peer.get("TailscaleIPs")?
                .as_array()?
                .iter()
                .filter_map(|ip| ip.as_str()?.parse::<Ipv4Addr>().ok())
                .find(|ip| in_range(IpAddr::V4(*ip)))
        })
        .collect();
    out.sort();
    out.dedup();
    out.truncate(MAX_PEERS);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn range() {
        assert!(in_range("100.64.0.1".parse().unwrap()));
        assert!(in_range("100.127.255.254".parse().unwrap()));
        assert!(in_range("::ffff:100.100.1.2".parse().unwrap()));
        assert!(!in_range("100.128.0.1".parse().unwrap()));
        assert!(!in_range("192.168.1.2".parse().unwrap()));
    }

    #[test]
    fn online_peers_only() {
        let json = r#"{"Self":{"TailscaleIPs":["100.64.0.1"]},"Peer":{
            "a":{"Online":true,"TailscaleIPs":["fd7a:115c:a1e0::2","100.101.2.3"]},
            "b":{"Online":false,"TailscaleIPs":["100.101.2.4"]},
            "c":{"Online":true,"TailscaleIPs":["100.101.2.5"]}}}"#;
        assert_eq!(
            parse_peers(json),
            vec![Ipv4Addr::new(100, 101, 2, 3), Ipv4Addr::new(100, 101, 2, 5)]
        );
        assert!(parse_peers("not json").is_empty());
    }
}
