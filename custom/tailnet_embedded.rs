// MyDesk: built-in Tailscale, for machines without the official app. Mounted
// in custom/lan.rs as `md_lan::embedded`.
//
// The node is custom/tailnet-go (tsnet: user space, no virtual network card,
// no admin rights), loaded from the app bundle only once the user turns it
// on. One node per machine, in the server process (always up, owns the LAN
// listener), named `ccremote-<device id>` so a controlling device finds a peer
// by its ID. The UI process reaches it over the existing IPC (`Data::Config`
// names starting with `md-tailnet:`).
//
// The tailnet only carries packets; discovery and sessions are the LAN path's,
// verified by the peer's key from hbbs or the cache, exactly as on a LAN:
//   - controlled side: tsnet forwards its tailnet ports to a loopback bridge
//     here. Each connection/datagram starts with the bridge's random token and
//     the tailnet source, so no other local program can pose as a peer;
//   - controlling side: the probe goes through the node (`probe`), and the
//     session's TCP through a one-shot loopback port the node pipes (`connect`).
//
// Login: the web link the node reports, or an auth key passed once (typed, or
// from the account's end-to-end vault); the node keeps its own key in its
// state directory, so the auth key itself is not stored here.

use super::*;
use hbb_common::{
    base64::{engine::general_purpose::STANDARD as B64, Engine as _},
    libloading::{Library, Symbol},
    tokio::{io::AsyncReadExt, net::TcpListener},
};
use serde_json::{json, Value};
use std::{
    ffi::{c_char, c_int, c_void, CStr, CString},
    sync::{Mutex, OnceLock},
    time::Instant,
};

pub(crate) const OPTION_ENABLED: &str = "md-tailnet-embedded";
pub(crate) const OPTION_CONTROL: &str = "md-tailnet-control";
pub(crate) const IPC_PREFIX: &str = "md-tailnet:";
const VAULT_ITEM: &str = "tailscale-auth-key";
/// The node's ports on the tailnet; forwarded to the loopback bridge.
const TAILNET_TCP: u16 = 21118;
const TAILNET_UDP: u16 = 21119;
const TOKEN: usize = 16;
const HEAD: usize = TOKEN + 4;

pub(crate) fn hostname_for(id: &str) -> String {
    format!("ccremote-{}", id.to_ascii_lowercase())
}

pub(crate) fn enabled() -> bool {
    Config::get_option(OPTION_ENABLED) == "Y"
}

/// MagicDNS adds `-1`, `-2`… when a name is taken (a reinstall's old node).
fn named(name: &str, want: &str) -> bool {
    name == want
        || name.strip_prefix(want).and_then(|rest| rest.strip_prefix('-')).is_some_and(|n| {
            !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())
        })
}

fn tailnet_ip(ip: IpAddr) -> Option<Ipv4Addr> {
    match ip {
        IpAddr::V4(ip) if matches!(ip.octets(), [100, 64..=127, _, _]) => Some(ip),
        _ => None,
    }
}

// ---- Library ----

struct Lib(Library);

type FreeFn = unsafe extern "C" fn(*mut c_char);
type StartFn =
    unsafe extern "C" fn(*mut c_char, *mut c_char, *mut c_char, *mut c_char) -> *mut c_char;
type VoidFn = unsafe extern "C" fn();
type StrFn = unsafe extern "C" fn() -> *mut c_char;
type ServeFn = unsafe extern "C" fn(c_int, c_int, c_int, c_int, *const c_void) -> *mut c_char;
type ExchangeFn =
    unsafe extern "C" fn(*mut c_char, *mut c_void, c_int, c_int, *mut c_int) -> *mut c_char;
type DialFn = unsafe extern "C" fn(*mut c_char, c_int) -> c_int;

fn library_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    #[cfg(target_os = "macos")]
    return Some(dir.join("../Frameworks/libmd_tailnet.dylib"));
    #[cfg(windows)]
    return Some(dir.join("md_tailnet.dll"));
    #[cfg(not(any(target_os = "macos", windows)))]
    return Some(dir.join("lib/libmd_tailnet.so"));
}

/// Whether this build ships the node at all.
pub(crate) fn available() -> bool {
    library_path().is_some_and(|path| path.exists())
}

fn lib() -> Option<&'static Lib> {
    static LIB: OnceLock<Option<Lib>> = OnceLock::new();
    LIB.get_or_init(|| {
        let path = library_path()?;
        if !path.exists() {
            log::info!("Built-in Tailscale is not part of this build");
            return None;
        }
        match unsafe { Library::new(&path) } {
            Ok(lib) => Some(Lib(lib)),
            Err(err) => {
                log::warn!("Could not load built-in Tailscale: {err}");
                None
            }
        }
    })
    .as_ref()
}

fn cstring(s: &str) -> CString {
    CString::new(s.replace('\0', "")).unwrap_or_default()
}

impl Lib {
    fn sym<T>(&self, name: &[u8]) -> Option<Symbol<'_, T>> {
        unsafe { self.0.get(name).ok() }
    }

    fn free(&self, p: *mut c_char) {
        if let Some(free) = self.sym::<FreeFn>(b"mdts_free\0") {
            unsafe { free(p) };
        }
    }

    /// A string the library returned, freed.
    fn take(&self, p: *mut c_char) -> String {
        if p.is_null() {
            return String::new();
        }
        let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
        self.free(p);
        s
    }

    fn start(&self, dir: &str, host: &str, control: &str, key: &str) -> String {
        let Some(f) = self.sym::<StartFn>(b"mdts_start\0") else { return "missing".into() };
        let (dir, host, control, key) = (cstring(dir), cstring(host), cstring(control), cstring(key));
        let out = unsafe {
            f(dir.as_ptr() as _, host.as_ptr() as _, control.as_ptr() as _, key.as_ptr() as _)
        };
        self.take(out)
    }

    fn stop(&self) {
        if let Some(f) = self.sym::<VoidFn>(b"mdts_stop\0") {
            unsafe { f() };
        }
    }

    fn str_call(&self, name: &[u8]) -> String {
        match self.sym::<StrFn>(name) {
            Some(f) => {
                let p = unsafe { f() };
                self.take(p)
            }
            None => String::new(),
        }
    }

    fn status(&self) -> Value {
        serde_json::from_str(&self.str_call(b"mdts_status\0"))
            .unwrap_or(json!({"state": "error"}))
    }

    fn serve(&self, bridge: &Bridge) -> String {
        let Some(f) = self.sym::<ServeFn>(b"mdts_serve\0") else { return "missing".into() };
        let out = unsafe {
            f(
                TAILNET_TCP as c_int,
                bridge.tcp as c_int,
                TAILNET_UDP as c_int,
                bridge.udp as c_int,
                bridge.token.as_ptr() as *const c_void,
            )
        };
        self.take(out)
    }

    fn exchange(&self, addr: SocketAddr, payload: &[u8], timeout: Duration) -> Option<Vec<u8>> {
        let f = self.sym::<ExchangeFn>(b"mdts_udp_exchange\0")?;
        let addr = cstring(&addr.to_string());
        let mut len: c_int = 0;
        let p = unsafe {
            f(
                addr.as_ptr() as _,
                payload.as_ptr() as *mut c_void,
                payload.len() as c_int,
                timeout.as_millis() as c_int,
                &mut len,
            )
        };
        if p.is_null() {
            return None;
        }
        let bytes =
            unsafe { std::slice::from_raw_parts(p as *const u8, len.max(0) as usize) }.to_vec();
        self.free(p);
        Some(bytes)
    }

    fn dial(&self, addr: SocketAddr, timeout: Duration) -> Option<u16> {
        let f = self.sym::<DialFn>(b"mdts_dial\0")?;
        let addr = cstring(&addr.to_string());
        let port = unsafe { f(addr.as_ptr() as _, timeout.as_millis() as c_int) };
        u16::try_from(port).ok().filter(|port| *port != 0)
    }
}

// ---- Server process: the node ----

#[derive(Clone, Copy)]
struct Bridge {
    tcp: u16,
    udp: u16,
    token: [u8; TOKEN],
}

static BRIDGE: OnceLock<Bridge> = OnceLock::new();

struct Node {
    /// (control url, device id) the running node was started with.
    started: Option<(String, String)>,
    serving: bool,
}

static NODE: Mutex<Node> = Mutex::new(Node { started: None, serving: false });

fn state_dir() -> PathBuf {
    Config::path("tailnet")
}

/// Keeps the node in line with the settings. `auth_key`: Some on a login
/// request (empty: restart for a fresh login link).
fn reconcile(auth_key: Option<&str>) {
    let mut node = NODE.lock().unwrap();
    if !enabled() {
        if node.started.take().is_some() {
            if let Some(lib) = lib() {
                lib.stop();
            }
            node.serving = false;
            log::info!("Built-in Tailscale stopped");
        }
        return;
    }
    let Some(lib) = lib() else { return };
    let want = (Config::get_option(OPTION_CONTROL).trim().to_owned(), Config::get_id());
    if node.started.as_ref() != Some(&want) || auth_key.is_some() {
        let err = lib.start(
            &state_dir().to_string_lossy(),
            &hostname_for(&want.1),
            &want.0,
            auth_key.unwrap_or(""),
        );
        if !err.is_empty() {
            log::warn!("Built-in Tailscale did not start: {err}");
            return;
        }
        log::info!("Built-in Tailscale started");
        node.started = Some(want);
        node.serving = false;
    }
    if let Some(bridge) = BRIDGE.get() {
        if !node.serving && lib.status()["state"] == "running" {
            let err = lib.serve(bridge);
            if err.is_empty() {
                node.serving = true;
            } else {
                log::debug!("Built-in Tailscale serve: {err}");
            }
        }
    }
}

/// From the LAN listener's loop: starts the bridge once and keeps the node
/// in line with the settings, at most every few seconds, off the async thread.
pub(crate) fn tick(server: &crate::ServerPtr) {
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    static BUSY: AtomicBool = AtomicBool::new(false);
    let on = enabled() && host::hosting();
    if !on && NODE.lock().unwrap().started.is_none() {
        return;
    }
    {
        let mut last = LAST.lock().unwrap();
        if last.is_some_and(|at| at.elapsed() < Duration::from_secs(5)) {
            return;
        }
        *last = Some(Instant::now());
    }
    if on && BRIDGE.get().is_none() && available() {
        match start_bridge(server) {
            Ok(bridge) => {
                let _ = BRIDGE.set(bridge);
            }
            Err(err) => log::warn!("Built-in Tailscale bridge: {err}"),
        }
    }
    if !BUSY.swap(true, Ordering::AcqRel) {
        tokio::task::spawn_blocking(|| {
            reconcile(None);
            BUSY.store(false, Ordering::Release);
        });
    }
}

fn start_bridge(server: &crate::ServerPtr) -> ResultType<Bridge> {
    let tcp = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
    tcp.set_nonblocking(true)?;
    let udp = std::net::UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))?;
    udp.set_nonblocking(true)?;
    let bridge = Bridge {
        tcp: tcp.local_addr()?.port(),
        udp: udp.local_addr()?.port(),
        token: hbb_common::rand::random(),
    };
    let tcp = TcpListener::from_std(tcp)?;
    let udp = UdpSocket::from_std(udp)?;
    let server = server.clone();
    tokio::spawn(async move {
        tokio::join!(bridge_tcp(tcp, server, bridge.token), bridge_udp(udp, bridge.token));
    });
    Ok(bridge)
}

/// The tailnet source of a bridge prefix carrying the right token.
fn source(head: &[u8], token: &[u8; TOKEN]) -> Option<Ipv4Addr> {
    let (got, ip) = head.split_at(TOKEN);
    // Constant time: a local program must not learn the token byte by byte.
    let same = got.iter().zip(token).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0;
    let ip = Ipv4Addr::new(ip[0], ip[1], ip[2], ip[3]);
    (same && tailnet_ip(ip.into()).is_some()).then_some(ip)
}

async fn bridge_tcp(listener: TcpListener, server: crate::ServerPtr, token: [u8; TOKEN]) {
    let rate = std::sync::Arc::new(Mutex::new(host::RateBudget::default()));
    loop {
        let Ok((mut stream, _)) = listener.accept().await else { return };
        if !enabled() || !host::hosting() {
            continue;
        }
        let server = server.clone();
        let rate = rate.clone();
        tokio::spawn(async move {
            let mut head = [0u8; HEAD];
            let read = time::timeout(Duration::from_secs(5), stream.read_exact(&mut head)).await;
            if !matches!(read, Ok(Ok(_))) {
                return;
            }
            let Some(ip) = source(&head, &token) else { return };
            if !rate.lock().unwrap().admit(ip.into(), 8, 64) {
                return;
            }
            let _ = stream.set_nodelay(true);
            let Ok(local) = stream.local_addr() else { return };
            let stream = Stream::from(stream, local);
            let peer = SocketAddr::new(ip.into(), 0);
            if let Err(err) =
                crate::server::create_mydesk_lan_connection(server, stream, peer).await
            {
                log::trace!("Built-in Tailscale session from {ip}: {err}");
            }
        });
    }
}

async fn bridge_udp(socket: UdpSocket, token: [u8; TOKEN]) {
    let mut rate = host::RateBudget::default();
    let mut buf = [0u8; HEAD + MAX_PROBE_BYTES + 1];
    loop {
        let Ok((size, from)) = socket.recv_from(&mut buf).await else { return };
        if size < HEAD || size > HEAD + MAX_PROBE_BYTES || !enabled() || !host::hosting() {
            continue;
        }
        let Some(ip) = source(&buf[..HEAD], &token) else { continue };
        let Ok(message) = RendezvousMessage::parse_from_bytes(&buf[HEAD..size]) else {
            continue;
        };
        let query = message.peer_discovery();
        let id = Config::get_id();
        if query.cmd != PROBE || query.id != id || !rate.admit(ip.into(), 2, 64) {
            continue;
        }
        let (_, pk) = Config::get_key_pair();
        let Ok(pk) = pk.try_into() else { continue };
        if let Ok(Some(response)) = reply(query, size - HEAD, &id, TAILNET_TCP, &pk) {
            let _ = socket.send_to(&response, from).await;
        }
    }
}

/// One IPC command from the UI process; JSON or a plain value.
///   status | login [auth key] | logout | probe <ip:port> <base64> | dial <ip:port>
pub(crate) fn ipc(command: &str) -> String {
    let (verb, rest) = command.split_once(' ').unwrap_or((command, ""));
    let Some(lib) = lib() else {
        return json!({"state": "unavailable"}).to_string();
    };
    match verb {
        "status" => {
            if !enabled() {
                return json!({"state": "off"}).to_string();
            }
            reconcile(None);
            lib.status().to_string()
        }
        "login" => {
            if !enabled() {
                return json!({"state": "off"}).to_string();
            }
            reconcile(Some(rest.trim()));
            lib.status().to_string()
        }
        "logout" => {
            let err = lib.str_call(b"mdts_logout\0");
            let mut node = NODE.lock().unwrap();
            node.started = None;
            node.serving = false;
            drop(node);
            let _ = std::fs::remove_dir_all(state_dir());
            json!({"state": "logged_out", "error": err}).to_string()
        }
        "probe" => {
            let mut parts = rest.split_whitespace();
            let (Some(addr), Some(data)) = (parts.next(), parts.next()) else {
                return String::new();
            };
            let (Ok(addr), Ok(data)) = (addr.parse::<SocketAddr>(), B64.decode(data)) else {
                return String::new();
            };
            if tailnet_ip(addr.ip()).is_none() || data.len() > MAX_PROBE_BYTES {
                return String::new();
            }
            lib.exchange(addr, &data, Duration::from_millis(1200))
                .map(|reply| B64.encode(reply))
                .unwrap_or_default()
        }
        "dial" => {
            let Ok(addr) = rest.trim().parse::<SocketAddr>() else { return String::new() };
            if tailnet_ip(addr.ip()).is_none() {
                return String::new();
            }
            lib.dial(addr, Duration::from_secs(5)).map(|p| p.to_string()).unwrap_or_default()
        }
        _ => String::new(),
    }
}

// ---- UI process ----

/// Sends `command` to the server's node; None when the server is not there.
pub(crate) async fn request(command: &str, timeout_ms: u64) -> Option<String> {
    use crate::ipc::Data;
    let name = format!("{IPC_PREFIX}{command}");
    let mut c = crate::ipc::connect(1000, "").await.ok()?;
    c.send(&Data::Config((name.clone(), None))).await.ok()?;
    match c.next_timeout(timeout_ms).await.ok()? {
        Some(Data::Config((reply, value))) if reply == name => value,
        _ => None,
    }
}

/// The tailnet address of `id`'s built-in node, when it is online.
async fn peer_addr(id: &str) -> Option<Ipv4Addr> {
    let status: Value = serde_json::from_str(&request("status", 4000).await?).ok()?;
    if status["state"] != "running" {
        return None;
    }
    let want = hostname_for(id);
    status["peers"].as_array()?.iter().find_map(|peer| {
        if !named(peer["name"].as_str()?, &want) || peer["online"] != true {
            return None;
        }
        peer["ips"].as_array()?.iter().find_map(|ip| tailnet_ip(ip.as_str()?.parse().ok()?))
    })
}

/// The LAN probe through this machine's node to `id`'s node.
pub(super) async fn probe(
    id: &str,
    nonce: &[u8],
    query: &[u8],
    endpoints: &mpsc::Sender<Endpoint>,
) -> ResultType<()> {
    if !enabled() {
        return Ok(());
    }
    let Some(ip) = peer_addr(id).await else { return Ok(()) };
    let reply = request(&format!("probe {ip}:{TAILNET_UDP} {}", B64.encode(query)), 2500)
        .await
        .and_then(|reply| B64.decode(reply).ok())
        .unwrap_or_default();
    if let Some((_, key)) = decode_reply(&reply, id, nonce, query.len()) {
        let endpoint = Endpoint {
            local: (Ipv4Addr::LOCALHOST, 0).into(),
            addr: (ip, TAILNET_TCP).into(),
            key,
            embedded: true,
        };
        let _ = endpoints.send(endpoint).await;
    }
    Ok(())
}

/// The session's TCP to a peer found by `probe`: a loopback port the node pipes.
pub(super) async fn connect(addr: SocketAddr) -> ResultType<tokio::net::TcpStream> {
    if tailnet_ip(addr.ip()).is_none() {
        bail!("Not a tailnet address");
    }
    let port: u16 = request(&format!("dial {addr}"), 2500)
        .await
        .and_then(|port| port.parse().ok())
        .ok_or_else(|| anyhow!("Built-in Tailscale could not reach the peer"))?;
    Ok(tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await?)
}

/// The settings page: `status`, `login {key, save}`, `login_vault`, `logout`.
/// Returns {"ok": status} or {"error": code}.
pub fn ui_call(method: &str, args: &str) -> String {
    let args: Value = serde_json::from_str(args).unwrap_or(Value::Null);
    let run = |command: String| -> Value {
        let reply = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .ok()
            .and_then(|rt| rt.block_on(request(&command, 20_000)));
        match reply {
            Some(text) => serde_json::from_str(&text).unwrap_or(json!({"state": "error"})),
            None => json!({"state": "no_service"}),
        }
    };
    let value = match method {
        "status" if !available() => json!({"state": "unavailable"}),
        "status" => run("status".into()),
        "login" => {
            let key = args["key"].as_str().unwrap_or("").trim().to_owned();
            if key.contains(char::is_whitespace) {
                return json!({"error": "bad_key"}).to_string();
            }
            if !key.is_empty() && args["save"] == true {
                let saved = crate::md_vault::client::call(
                    "put_item",
                    json!({"name": VAULT_ITEM, "value": key}),
                );
                if let Err(err) = saved {
                    return json!({"error": format!("vault_{err}")}).to_string();
                }
            }
            run(format!("login {key}"))
        }
        "login_vault" => {
            match crate::md_vault::client::call("get_item", json!({"name": VAULT_ITEM})) {
                Ok(Value::String(key)) if !key.is_empty() && !key.contains(char::is_whitespace) => {
                    run(format!("login {key}"))
                }
                Ok(_) => return json!({"error": "vault_not_found"}).to_string(),
                Err(err) => return json!({"error": format!("vault_{err}")}).to_string(),
            }
        }
        "logout" => run("logout".into()),
        _ => return json!({"error": "unknown"}).to_string(),
    };
    json!({"ok": value}).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_tokens_and_addresses() {
        assert_eq!(hostname_for("123456789"), "ccremote-123456789");
        assert!(named("ccremote-12", "ccremote-12"));
        assert!(named("ccremote-12-1", "ccremote-12"));
        assert!(!named("ccremote-123", "ccremote-12"));
        assert!(!named("ccremote-12-x", "ccremote-12"));
        assert!(tailnet_ip("100.100.1.2".parse().unwrap()).is_some());
        assert!(tailnet_ip("192.168.1.2".parse().unwrap()).is_none());
        let token = [7u8; TOKEN];
        let mut head = [7u8; HEAD];
        head[TOKEN..].copy_from_slice(&[100, 101, 2, 3]);
        assert_eq!(source(&head, &token), Some(Ipv4Addr::new(100, 101, 2, 3)));
        head[0] = 8;
        assert_eq!(source(&head, &token), None);
        head[0] = 7;
        head[TOKEN..].copy_from_slice(&[127, 0, 0, 1]);
        assert_eq!(source(&head, &token), None);
    }
}
