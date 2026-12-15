use default_net::interface::{Interface, InterfaceType};
use hbb_common::{
    config::{Config, LanPeers, LocalConfig},
    log, throttled_log,
    tokio::{self, time},
};
use reqwest::{Client, RequestBuilder, Response, StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeSet, VecDeque},
    fs::{self, File, OpenOptions},
    io,
    net::{Ipv4Addr, UdpSocket},
    path::PathBuf,
    sync::Mutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[cfg(windows)]
mod windows {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/windows_wake.rs"
    ));
}

#[cfg(windows)]
pub(super) fn dispatch_worker(args: &[String]) -> bool {
    if args.len() == 1 && args[0] == windows::ARG {
        windows::run();
        return true;
    }
    false
}

pub(super) fn interfaces() -> String {
    interface_snapshot().to_string()
}

fn broadcast(addr: Ipv4Addr, prefix: u8) -> Option<Ipv4Addr> {
    if !(1..=30).contains(&prefix) {
        return None;
    }
    Some(Ipv4Addr::from(u32::from(addr) | (u32::MAX >> prefix)))
}

struct WakeInterface {
    name: String,
    index: u32,
    mac: default_net::mac::MacAddr,
    addr: Ipv4Addr,
    mask: Ipv4Addr,
    broadcast: Ipv4Addr,
    wired: bool,
    direct: bool,
}

fn valid_mac(mac: &default_net::mac::MacAddr) -> bool {
    let default_net::mac::MacAddr(a, b, c, d, e, f) = *mac;
    a & 1 == 0 && [a, b, c, d, e, f] != [0; 6]
}

fn wake_interfaces() -> Vec<WakeInterface> {
    let mut rows = Vec::new();
    let interfaces = default_net::get_interfaces();
    for iface in &interfaces {
        let direct = physical(iface);
        let mut sources = Vec::new();
        if direct {
            sources.push(iface);
        }
        #[cfg(target_os = "linux")]
        if !direct && iface.is_up() && linux_aggregate(&iface.name) {
            sources.extend(
                interfaces
                    .iter()
                    .filter(|lower| physical(lower) && has_lower(&iface.name, &lower.name, 0)),
            );
        }
        for source in sources {
            let Some(mac) = source.mac_addr.filter(valid_mac) else {
                continue;
            };
            for ipv4 in &iface.ipv4 {
                let addr = ipv4.addr;
                if addr.is_unspecified()
                    || addr.is_loopback()
                    || addr.is_multicast()
                    || addr.is_link_local()
                    || addr.is_broadcast()
                {
                    continue;
                }
                if let Some(broadcast) = broadcast(addr, ipv4.prefix_len) {
                    rows.push(WakeInterface {
                        name: iface.name.clone(),
                        index: iface.index,
                        mac,
                        addr,
                        mask: ipv4.netmask,
                        broadcast,
                        wired: !is_wifi(source),
                        direct,
                    });
                }
            }
        }
    }
    rows
}

fn interface_snapshot() -> Value {
    let mut rows: Vec<_> = wake_interfaces()
        .into_iter()
        .map(|iface| {
            json!({
                "name": iface.name.chars().take(150).collect::<String>(),
                "mac": iface.mac.to_string(),
                "ipv4": iface.addr.to_string(),
                "netmask": iface.mask.to_string(),
                "broadcast": iface.broadcast.to_string(),
                "kind": if iface.wired { "wired" } else { "wifi" },
            })
        })
        .collect();
    rows.sort_unstable_by_key(Value::to_string);
    rows.dedup();
    rows.truncate(32);
    Value::Array(rows)
}

fn is_wifi(iface: &Interface) -> bool {
    #[cfg(target_os = "linux")]
    {
        let path = std::path::Path::new("/sys/class/net").join(&iface.name);
        path.join("wireless").exists() || path.join("phy80211").exists()
    }
    #[cfg(not(target_os = "linux"))]
    {
        iface.if_type == InterfaceType::Wireless80211
    }
}

#[cfg(target_os = "linux")]
fn linux_aggregate(name: &str) -> bool {
    let link = std::path::Path::new("/sys/class/net").join(name);
    link.join("bridge").is_dir()
        || link.join("bonding").is_dir()
        || std::path::Path::new("/proc/net/vlan").join(name).is_file()
}

#[cfg(target_os = "linux")]
fn has_lower(name: &str, physical: &str, depth: u8) -> bool {
    if depth == 8 {
        return false;
    }
    let path = std::path::Path::new("/sys/class/net").join(name);
    let Ok(entries) = fs::read_dir(path) else {
        return false;
    };
    entries.flatten().any(|entry| {
        let name = entry.file_name();
        name.to_str()
            .and_then(|name| name.strip_prefix("lower_"))
            .is_some_and(|lower| lower == physical || has_lower(lower, physical, depth + 1))
    })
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
    #[cfg(not(target_os = "linux"))]
    if !matches!(
        iface.if_type,
        InterfaceType::Ethernet
            | InterfaceType::FastEthernetT
            | InterfaceType::FastEthernetFx
            | InterfaceType::GigabitEthernet
            | InterfaceType::Wireless80211
    ) {
        return false;
    }
    #[cfg(windows)]
    if !windows_hardware(iface.index) {
        return false;
    }
    let name = iface.name.to_ascii_lowercase();
    #[cfg(target_os = "macos")]
    if ["anpi", "feth", "ap"]
        .iter()
        .any(|prefix| name.starts_with(prefix))
    {
        return false;
    }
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
    if !std::path::Path::new("/sys/class/net")
        .join(&iface.name)
        .join("device")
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
            "npcap",
            "hamachi",
            "radmin",
            "wintun",
            "mihomo",
            "clash",
            "surge",
            "teredo",
            "pseudo",
            "tap adapter",
        ]
        .iter()
        .any(|word| label.contains(word))
        {
            return false;
        }
    }
    true
}

#[cfg(windows)]
fn windows_hardware(index: u32) -> bool {
    use winapi::shared::netioapi::{GetIfEntry2, MIB_IF_ROW2};
    let mut row: MIB_IF_ROW2 = unsafe { std::mem::zeroed() };
    row.InterfaceIndex = index;
    unsafe {
        GetIfEntry2(&mut row) == 0 && row.InterfaceAndOperStatusFlags.HardwareInterface() != 0
    }
}

pub(super) fn has_lan_mac(id: &str) -> bool {
    LanPeers::load().peers.iter().any(|peer| {
        peer.id == id
            && peer
                .ip_mac
                .values()
                .any(|mac| mac.parse().is_ok_and(|mac| valid_mac(&mac)))
    })
}

// The per-user files carry no data. The host holds the first lock for its
// lifetime so the GUI can drain any in-flight request before yielding the second.
const HOST_LOCK: &str = "mydesk-wake-host.lock";
const POLL_LOCK: &str = "mydesk-wake-poll.lock";
const ACCOUNT: &str = "mydesk-wake-account";

fn account_scope(server: &str, user: &str) -> String {
    format!(
        "mydesk-wake-agent-{:x}",
        Sha256::digest(format!("{server}\n{user}"))
    )
}

fn account_token(server: &str, token: &str) -> String {
    format!("{:x}", Sha256::digest(format!("{server}\n{token}")))
}

fn wake_server(api: &str) -> Option<Url> {
    let server = Url::parse(api).ok()?;
    let local = match server.host()? {
        url::Host::Domain(name) => name == "localhost",
        url::Host::Ipv4(addr) => addr.is_loopback(),
        url::Host::Ipv6(addr) => addr.is_loopback(),
    };
    if (server.scheme() == "https" || (server.scheme() == "http" && local))
        && server.host_str() != Some("admin.rustdesk.com")
        && server.username().is_empty()
        && server.password().is_none()
        && server.query().is_none()
        && server.fragment().is_none()
    {
        Some(server)
    } else {
        None
    }
}
const CONFIG_INTERVAL: Duration = Duration::from_secs(3);

fn try_lock(name: &str) -> io::Result<Option<File>> {
    let path = Config::path(name);
    let parent = path
        .parent()
        .filter(|path| path.is_absolute())
        .ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::NotFound,
                "missing user configuration directory",
            )
        })?;
    fs::create_dir_all(parent)?;
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.share_mode(0);
        match options.open(path) {
            Ok(file) => Ok(Some(file)),
            Err(error) if error.raw_os_error() == Some(32) => Ok(None), // ERROR_SHARING_VIOLATION
            Err(error) => Err(error),
        }
    }
    #[cfg(unix)]
    {
        use hbb_common::libc;
        use std::os::{fd::AsRawFd, unix::fs::OpenOptionsExt};
        let file = options
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)?;
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            return Ok(Some(file));
        }
        let error = io::Error::last_os_error();
        if error.kind() == io::ErrorKind::WouldBlock {
            Ok(None)
        } else {
            Err(error)
        }
    }
}

fn lock(name: &str) -> io::Result<Option<File>> {
    try_lock(name).map_err(|error| {
        throttled_log!(
            Duration::from_secs(60),
            warn,
            "MyDesk wake lock unavailable: {error}"
        );
        error
    })
}

static FOREGROUND: Mutex<Option<File>> = Mutex::new(None);

const STATUS_FILE: &str = "mydesk-wake-status.json";

#[derive(Default, Serialize)]
struct AgentStatus {
    #[serde(skip)]
    path: Option<PathBuf>,
    account_binding: Option<String>,
    running: bool,
    last_wake_ms: Option<u64>,
    error: Option<&'static str>,
}

impl AgentStatus {
    fn publish(&self) {
        let Some(path) = &self.path else {
            return;
        };
        let temp = path.with_extension("tmp");
        let mut options = OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options
                .mode(0o600)
                .custom_flags(hbb_common::libc::O_NOFOLLOW);
        }
        let result = (|| -> hbb_common::ResultType<()> {
            let file = options.open(&temp)?;
            serde_json::to_writer(file, self)?;
            fs::rename(&temp, path)?;
            Ok(())
        })();
        if let Err(error) = result {
            throttled_log!(
                Duration::from_secs(60),
                warn,
                "MyDesk wake status unavailable: {error}"
            );
        }
    }

    fn update(&mut self, running: bool, error: Option<&'static str>) {
        if self.running != running || self.error != error {
            self.running = running;
            self.error = error;
            self.publish();
        }
    }
}

pub(super) fn background_status() -> String {
    if !matches!(lock(HOST_LOCK), Ok(None)) {
        return String::new();
    }
    match fs::read_to_string(Config::path(STATUS_FILE)) {
        Ok(status) => status,
        Err(error) => {
            if error.kind() != io::ErrorKind::NotFound {
                throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "MyDesk wake status unavailable: {error}"
                );
            }
            "{}".into()
        }
    }
}

pub(super) fn acquire_foreground() -> bool {
    let mut foreground = FOREGROUND.lock().unwrap();
    if foreground.is_some() || !matches!(lock(HOST_LOCK), Ok(Some(_))) {
        return false;
    }
    if let Ok(Some(file)) = lock(POLL_LOCK) {
        *foreground = Some(file);
        return true;
    }
    false
}

pub(super) fn release_foreground() {
    *FOREGROUND.lock().unwrap() = None;
}

pub(super) fn start_background() {
    if !crate::is_server() {
        return;
    }
    #[cfg(windows)]
    if crate::platform::is_root() && crate::platform::is_self_service_running() {
        tokio::spawn(windows::supervise());
    }
    #[cfg(unix)]
    if unsafe { hbb_common::libc::geteuid() } != 0 {
        tokio::spawn(host());
    }
}

#[derive(Clone, PartialEq, Eq)]
struct AgentConfig {
    server: Url,
    token: String,
    device_id: String,
    enabled: bool,
    account_binding: String,
    #[cfg(windows)]
    user: String,
    #[cfg(windows)]
    preference: String,
}

impl AgentConfig {
    async fn load(_previous: Option<&Self>) -> Option<Self> {
        let (token, account) = tokio::task::spawn_blocking(|| {
            (
                LocalConfig::get_option_from_file("access_token"),
                LocalConfig::get_option_from_file(ACCOUNT),
            )
        })
        .await
        .map_err(|_| log::warn!("Could not read MyDesk wake preferences"))
        .ok()?;
        if token.is_empty() {
            return None;
        }
        let (binding, user): (String, String) = serde_json::from_str(&account).ok()?;
        if user.is_empty() {
            return None;
        }
        #[cfg(windows)]
        let (api, custom, device_id) = match windows::host_config().await {
            Some(config) => config,
            // IPC can time out during a server restart. Preserve a stable session
            // (including its 401 state) while still honoring a local toggle or logout.
            None => {
                return _previous
                    .filter(|previous| {
                        previous.token == token
                            && previous.account_binding == binding
                            && previous.user == user
                    })
                    .cloned()
                    .map(|mut previous| {
                        previous.enabled =
                            LocalConfig::get_option_from_file(&previous.preference) == "Y";
                        previous
                    })
            }
        };
        #[cfg(unix)]
        let (api, custom, device_id) = {
            use base::config::keys::{OPTION_API_SERVER, OPTION_CUSTOM_RENDEZVOUS_SERVER};
            (
                Config::get_option(OPTION_API_SERVER),
                Config::get_option(OPTION_CUSTOM_RENDEZVOUS_SERVER),
                Config::get_id(),
            )
        };
        let api = crate::get_api_server(api, custom);
        let api = api.trim().trim_end_matches('/');
        if device_id.is_empty() || binding != account_token(api, &token) {
            return None;
        }
        let server = wake_server(api)?;
        let preference = account_scope(api, &user);
        let enabled = LocalConfig::get_option_from_file(&preference) == "Y";
        Some(Self {
            server,
            token,
            device_id,
            enabled,
            account_binding: binding,
            #[cfg(windows)]
            user,
            #[cfg(windows)]
            preference,
        })
    }

    fn url(&self, segments: &[&str]) -> Url {
        let mut url = self.server.clone();
        if let Ok(mut path) = url.path_segments_mut() {
            path.pop_if_empty()
                .extend(["api", "mydesk"])
                .extend(segments);
        }
        url
    }
}

async fn host() {
    let _host = loop {
        match lock(HOST_LOCK) {
            Ok(Some(file)) => break file,
            Ok(None) => time::sleep(CONFIG_INTERVAL).await,
            Err(_) => return,
        }
    };
    let status_path = Config::path(STATUS_FILE);
    if let Err(error) = fs::remove_file(&status_path) {
        if error.kind() != io::ErrorKind::NotFound {
            log::warn!("Could not clear the MyDesk wake status: {error}");
        }
    }
    let _poll = loop {
        match lock(POLL_LOCK) {
            Ok(Some(file)) => break file,
            Ok(None) => time::sleep(CONFIG_INTERVAL).await,
            Err(_) => return,
        }
    };
    let builder = || {
        Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(35))
    };
    let (Ok(tls), Ok(loopback)) = (builder().build(), builder().no_proxy().build()) else {
        log::warn!("Could not initialize the MyDesk wake HTTP client");
        return;
    };
    let client = |config: &AgentConfig| {
        if config.server.scheme() == "http" {
            &loopback
        } else {
            &tls
        }
    };
    let mut config = AgentConfig::load(None).await;
    let mut unauthorized = None;
    let mut handled = HandledJobs::default();
    loop {
        let mut status = AgentStatus {
            path: Some(status_path.clone()),
            account_binding: config.as_ref().map(|config| config.account_binding.clone()),
            ..AgentStatus::default()
        };
        status.publish();
        let changed = async {
            loop {
                time::sleep(CONFIG_INTERVAL).await;
                let current = AgentConfig::load(config.as_ref()).await;
                if current != config {
                    break current;
                }
            }
        };
        let next = tokio::select! {
            biased;
            next = changed => next,
            _ = async {
                if let Some(config) = &config {
                    if unauthorized.as_ref() == Some(&config.token) {
                        status.update(false, Some("unauthorized"));
                    } else {
                        run_agent(client(config), config, &mut status, &mut handled).await;
                        unauthorized = Some(config.token.clone());
                    }
                }
                std::future::pending::<()>().await;
            } => return,
        };
        if let Some(old) = &config {
            if old.enabled
                && unauthorized.as_ref() != Some(&old.token)
                && next.as_ref().map_or(true, |new| {
                    new.token != old.token
                        || new.server != old.server
                        || new.device_id != old.device_id
                })
            {
                if let Err(error) = declare(client(old), old, false, Duration::from_secs(3)).await {
                    throttled_log!(
                        Duration::from_secs(60),
                        warn,
                        "Could not unregister the MyDesk wake agent: {error:?}"
                    );
                }
            }
        }
        if let Some(new) = &next {
            if unauthorized.as_ref() != Some(&new.token) {
                unauthorized = None;
            }
        }
        config = next;
    }
}

#[derive(Debug)]
enum RequestError {
    Status(StatusCode),
    Transport,
    InvalidResponse,
    DroppedJob,
}

async fn request(config: &AgentConfig, builder: RequestBuilder) -> Result<Response, RequestError> {
    let response = builder
        .bearer_auth(&config.token)
        .send()
        .await
        .map_err(|_| RequestError::Transport)?;
    if response.status() != StatusCode::OK {
        return Err(RequestError::Status(response.status()));
    }
    Ok(response)
}

fn next_backoff(delay: Duration) -> Duration {
    (delay * 2).min(Duration::from_secs(300))
}

#[derive(Default)]
struct HandledJobs(VecDeque<(String, Instant)>);

impl HandledJobs {
    fn remember(&mut self, id: &str) -> bool {
        let now = Instant::now();
        while self.0.front().is_some_and(|(_, until)| *until <= now) {
            self.0.pop_front();
        }
        if self.0.iter().any(|(seen, _)| seen == id) {
            return false;
        }
        if self.0.len() == 512 {
            self.0.pop_front();
        }
        self.0
            .push_back((id.to_owned(), now + Duration::from_secs(150)));
        true
    }
}

async fn declare(
    client: &Client,
    config: &AgentConfig,
    enabled: bool,
    timeout: Duration,
) -> Result<Response, RequestError> {
    request(
        config,
        client
            .put(config.url(&["wake-agent"]))
            .timeout(timeout)
            .json(&json!({"device_id": config.device_id, "enabled": enabled})),
    )
    .await
}

async fn run_agent(
    client: &Client,
    config: &AgentConfig,
    status: &mut AgentStatus,
    handled: &mut HandledJobs,
) {
    let mut declared = false;
    let mut report = None;
    let mut backoff = CONFIG_INTERVAL;
    loop {
        let started = time::Instant::now();
        let result = agent_step(client, config, &mut declared, &mut report, status, handled).await;
        match result {
            Ok(()) => {
                backoff = CONFIG_INTERVAL;
                // A proxy or server can return an empty poll immediately.
                time::sleep_until(
                    started
                        + if config.enabled {
                            Duration::from_secs(1)
                        } else {
                            Duration::from_secs(30)
                        },
                )
                .await;
            }
            Err(RequestError::Status(StatusCode::UNAUTHORIZED)) => {
                status.update(false, Some("unauthorized"));
                return;
            }
            Err(error) => {
                let detail = status
                    .error
                    .filter(|error| *error == "local_network_denied")
                    .unwrap_or("poll_unavailable");
                status.update(false, Some(detail));
                throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "MyDesk wake request failed: {error:?}"
                );
                time::sleep(backoff).await;
                backoff = next_backoff(backoff);
            }
        }
    }
}

async fn agent_step(
    client: &Client,
    config: &AgentConfig,
    declared: &mut bool,
    report: &mut Option<(Value, Instant)>,
    status: &mut AgentStatus,
    handled: &mut HandledJobs,
) -> Result<(), RequestError> {
    if !*declared {
        declare(client, config, config.enabled, Duration::from_secs(35)).await?;
        *declared = true;
    }
    let snapshot = interface_snapshot();
    if snapshot.as_array().is_some_and(|rows| !rows.is_empty())
        && report.as_ref().map_or(true, |(last, at)| {
            snapshot != *last || at.elapsed() >= Duration::from_secs(1800)
        })
    {
        match request(
            config,
            client
                .put(config.url(&["devices", &config.device_id, "network"]))
                .json(&json!({
                    "device_id": config.device_id,
                    "name": crate::common::hostname().chars().take(150).collect::<String>(),
                    "interfaces": snapshot,
                })),
        )
        .await
        {
            Ok(_) | Err(RequestError::Status(StatusCode::NOT_FOUND)) => {}
            Err(error) => return Err(error),
        }
        *report = Some((snapshot.clone(), Instant::now()));
    }
    if !config.enabled {
        return Ok(());
    }
    let poll = request(
        config,
        client
            .get(config.url(&["wake-agent", "poll"]))
            .query(&[("device_id", &config.device_id)]),
    )
    .await;
    if matches!(poll, Err(RequestError::Status(StatusCode::NOT_FOUND))) {
        *declared = false;
    }
    let response: Poll = poll?
        .json()
        .await
        .map_err(|_| RequestError::InvalidResponse)?;
    let received = Instant::now();
    let error = status.error.filter(|error| *error != "poll_unavailable");
    status.update(true, error);
    let mut dropped = false;
    for job in response.jobs {
        if !handled.remember(&job.job_id) || !job.unexpired(received) {
            dropped = true;
            continue;
        }
        let result = send_job(&job, received).await;
        if result.sent {
            if let Ok(at) = SystemTime::now().duration_since(UNIX_EPOCH) {
                status.last_wake_ms = Some(at.as_millis() as u64);
            }
        }
        status.error = if result.sent {
            None
        } else {
            Some(result.detail())
        };
        status.publish();
        if !job.unexpired(received) {
            dropped = true;
            continue;
        }
        request(
            config,
            client
                .post(config.url(&["wake", &job.job_id, "result"]))
                .json(&json!({"sent": result.sent, "detail": result.detail()})),
        )
        .await?;
    }
    if dropped {
        Err(RequestError::DroppedJob)
    } else {
        Ok(())
    }
}

#[derive(Deserialize)]
struct Poll {
    jobs: Vec<Job>,
}

#[derive(Deserialize)]
struct Job {
    job_id: String,
    ttl_ms: u64,
    packets: Vec<JobPacket>,
}

#[derive(Deserialize)]
struct JobPacket {
    mac: String,
}

impl Job {
    fn unexpired(&self, received: Instant) -> bool {
        received.elapsed() < Duration::from_millis(self.ttl_ms)
    }
}

fn magic_packets(macs: impl Iterator<Item = default_net::mac::MacAddr>) -> BTreeSet<[u8; 102]> {
    macs.filter(valid_mac)
        .map(|default_net::mac::MacAddr(a, b, c, d, e, f)| {
            let mut magic = [0xff; 102];
            for chunk in magic[6..].chunks_exact_mut(6) {
                chunk.copy_from_slice(&[a, b, c, d, e, f]);
            }
            magic
        })
        .collect()
}

#[derive(Default)]
struct SendResult {
    sent: bool,
    denied: bool,
}

impl SendResult {
    fn record(&mut self, result: io::Result<usize>, length: usize) {
        match result {
            Ok(n) => self.sent |= n == length,
            Err(error) => self.denied |= error.kind() == io::ErrorKind::PermissionDenied,
        }
    }

    fn detail(&self) -> &'static str {
        if self.sent {
            "udp_sent"
        } else if self.denied {
            "local_network_denied"
        } else {
            "udp_send_failed"
        }
    }
}

fn send_round(
    packets: &BTreeSet<[u8; 102]>,
    interfaces: &[WakeInterface],
    result: &mut SendResult,
    wired_only: bool,
) {
    if packets.is_empty() {
        return;
    }
    for iface in interfaces
        .iter()
        .filter(|iface| iface.direct && (!wired_only || iface.wired))
    {
        let socket = UdpSocket::bind((iface.addr, 0)).and_then(|socket| {
            socket.set_nonblocking(true)?;
            socket.set_broadcast(true)?;
            bind_outgoing_interface(&socket, iface.index)?;
            Ok(socket)
        });
        match socket {
            Ok(socket) => {
                for packet in packets {
                    for address in [iface.broadcast, Ipv4Addr::BROADCAST] {
                        for port in [9, 7] {
                            result.record(socket.send_to(packet, (address, port)), packet.len());
                        }
                    }
                }
            }
            Err(error) => result.record(Err(error), 102),
        }
    }
}

#[cfg(unix)]
fn bind_outgoing_interface(socket: &UdpSocket, index: u32) -> io::Result<()> {
    use hbb_common::libc;
    use std::os::fd::AsRawFd;
    if index == 0 {
        return Err(io::ErrorKind::AddrNotAvailable.into());
    }
    #[cfg(target_os = "macos")]
    let (option, value) = (libc::IP_BOUND_IF, index);
    #[cfg(target_os = "linux")]
    let (option, value) = (libc::IP_UNICAST_IF, index.to_be());
    if unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::IPPROTO_IP,
            option,
            (&value as *const u32).cast(),
            std::mem::size_of_val(&value) as libc::socklen_t,
        )
    } == 0
    {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(windows)]
fn bind_outgoing_interface(socket: &UdpSocket, index: u32) -> io::Result<()> {
    use std::os::windows::io::AsRawSocket;
    use winapi::{
        shared::ws2def::IPPROTO_IP,
        um::winsock2::{setsockopt, WSAGetLastError},
    };
    const IP_UNICAST_IF: i32 = 31;
    if index == 0 {
        return Err(io::ErrorKind::AddrNotAvailable.into());
    }
    let value = index.to_be();
    if unsafe {
        setsockopt(
            socket.as_raw_socket() as _,
            IPPROTO_IP,
            IP_UNICAST_IF,
            (&value as *const u32).cast(),
            std::mem::size_of_val(&value) as i32,
        )
    } == 0
    {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(unsafe { WSAGetLastError() }))
    }
}

async fn send_job(job: &Job, received: Instant) -> SendResult {
    let packets = magic_packets(
        job.packets
            .iter()
            .filter_map(|packet| packet.mac.parse().ok()),
    );
    let mut result = SendResult::default();
    if packets.is_empty() {
        return result;
    }
    let interfaces = wake_interfaces();
    for round in 0..3 {
        if round != 0 {
            time::sleep(Duration::from_millis(300)).await;
        }
        if !job.unexpired(received) {
            break;
        }
        send_round(&packets, &interfaces, &mut result, true);
    }
    result
}

pub(super) fn send_agent_round(payload: &str) -> String {
    if FOREGROUND.lock().unwrap().is_none() {
        return "udp_send_failed".into();
    }
    let Ok(packets) = serde_json::from_str::<Vec<JobPacket>>(payload) else {
        return "udp_send_failed".into();
    };
    let packets = magic_packets(packets.iter().filter_map(|packet| packet.mac.parse().ok()));
    let mut result = SendResult::default();
    send_round(&packets, &wake_interfaces(), &mut result, true);
    result.detail().into()
}

pub(super) fn send_local(id: &str) -> String {
    let peers = LanPeers::load();
    let Some(peer) = peers.peers.iter().find(|peer| peer.id == id) else {
        return "udp_send_failed".into();
    };
    let packets = magic_packets(peer.ip_mac.values().filter_map(|mac| mac.parse().ok()));
    let mut result = SendResult::default();
    send_round(&packets, &wake_interfaces(), &mut result, false);
    result.detail().into()
}

#[cfg(target_os = "macos")]
pub(super) fn foreground_activity(enabled: bool) {
    use objc::{class, msg_send, rc::autoreleasepool, sel, sel_impl};
    static ACTIVITY: Mutex<Option<usize>> = Mutex::new(None);
    let mut activity = ACTIVITY.lock().unwrap();
    autoreleasepool(|| unsafe {
        let process: *mut objc::runtime::Object = msg_send![class!(NSProcessInfo), processInfo];
        match (enabled, *activity) {
            (true, None) => {
                let reason: *mut objc::runtime::Object = msg_send![class!(NSString),
                    stringWithUTF8String: b"MyDesk Wake-on-LAN\0".as_ptr()];
                // NSActivityUserInitiatedAllowingIdleSystemSleep
                let token: *mut objc::runtime::Object = msg_send![process,
                    beginActivityWithOptions: 0x00ff_ffff_u64 reason: reason];
                if !token.is_null() {
                    let retained: *mut objc::runtime::Object = msg_send![token, retain];
                    *activity = Some(retained as usize);
                }
            }
            (false, Some(token)) => {
                let token = token as *mut objc::runtime::Object;
                let _: () = msg_send![process, endActivity: token];
                let _: () = msg_send![token, release];
                *activity = None;
            }
            _ => {}
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_doubles_and_caps_at_five_minutes() {
        let mut delay = CONFIG_INTERVAL;
        let actual: Vec<_> = (0..10)
            .map(|_| {
                let seconds = delay.as_secs();
                delay = next_backoff(delay);
                seconds
            })
            .collect();
        assert_eq!(actual, [3, 6, 12, 24, 48, 96, 192, 300, 300, 300]);
    }

    #[test]
    fn credentials_require_tls_except_on_loopback() {
        assert!(wake_server("https://desk.example.com").is_some());
        assert!(wake_server("http://localhost:8080").is_some());
        assert!(wake_server("http://127.0.0.1").is_some());
        assert!(wake_server("http://[::1]").is_some());
        assert!(wake_server("http://desk.example.com").is_none());
        assert!(wake_server("http://localhost@desk.example.com").is_none());
    }

    #[test]
    fn broadcasts_use_the_interface_prefix_and_exclude_point_to_point_ranges() {
        let addr = Ipv4Addr::new(192, 168, 42, 67);
        assert_eq!(broadcast(addr, 26), Some(Ipv4Addr::new(192, 168, 42, 127)));
        assert_eq!(broadcast(addr, 24), Some(Ipv4Addr::new(192, 168, 42, 255)));
        assert_eq!(broadcast(addr, 31), None);
        assert_eq!(broadcast(addr, 32), None);
    }

    #[test]
    fn one_full_send_wins_over_partial_sends_and_permission_errors() {
        let mut result = SendResult::default();
        result.record(Ok(0), 102);
        assert_eq!(result.detail(), "udp_send_failed");
        result.record(Err(io::ErrorKind::PermissionDenied.into()), 102);
        assert_eq!(result.detail(), "local_network_denied");
        result.record(Ok(102), 102);
        result.record(Err(io::ErrorKind::PermissionDenied.into()), 102);
        assert_eq!(result.detail(), "udp_sent");
    }

    #[tokio::test]
    async fn fake_server_declares_polls_posts_result_and_stops_on_401() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
            net::TcpListener,
        };
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let address = listener.local_addr().unwrap();
        let config = AgentConfig {
            server: Url::parse(&format!("http://{address}")).unwrap(),
            token: "fake-test-token".into(),
            device_id: "123456".into(),
            enabled: true,
            account_binding: String::new(),
            #[cfg(windows)]
            user: String::new(),
            #[cfg(windows)]
            preference: String::new(),
        };
        let server = async {
            let network = (
                "PUT /api/mydesk/devices/123456/network",
                None,
                "200 OK",
                json!({}),
            );
            for (path, body, response_status, response_body) in [
                (
                    "PUT /api/mydesk/wake-agent",
                    Some(json!({"device_id": "123456", "enabled": true})),
                    "200 OK",
                    json!({}),
                ),
                (
                    "GET /api/mydesk/wake-agent/poll?device_id=123456",
                    None,
                    "200 OK",
                    json!({"jobs": [
                        {"job_id": "expired", "ttl_ms": 0, "packets": []},
                        {"job_id": "unusable", "ttl_ms": 60000, "packets": []},
                    ]}),
                ),
                (
                    "POST /api/mydesk/wake/unusable/result",
                    Some(json!({"sent": false, "detail": "udp_send_failed"})),
                    "404 Not Found",
                    json!({}),
                ),
                (
                    "GET /api/mydesk/wake-agent/poll?device_id=123456",
                    None,
                    "200 OK",
                    json!({"jobs": [{"job_id": "unusable", "ttl_ms": 60000, "packets": []}]}),
                ),
                (
                    "GET /api/mydesk/wake-agent/poll?device_id=123456",
                    None,
                    "401 Unauthorized",
                    json!({}),
                ),
            ]
            .into_iter()
            .enumerate()
            .flat_map(|(i, exchange)| {
                let network = (i == 0
                    && interface_snapshot()
                        .as_array()
                        .is_some_and(|rows| !rows.is_empty()))
                .then(|| network.clone());
                std::iter::once(exchange).chain(network)
            }) {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut reader = BufReader::new(&mut socket);
                let mut line = String::new();
                reader.read_line(&mut line).await.unwrap();
                assert_eq!(line.trim_end(), format!("{path} HTTP/1.1"));
                let mut length = 0usize;
                let mut authenticated = false;
                loop {
                    line.clear();
                    reader.read_line(&mut line).await.unwrap();
                    if line.trim().is_empty() {
                        break;
                    }
                    if let Some(value) = line.strip_prefix("content-length:") {
                        length = value.trim().parse().unwrap();
                    }
                    authenticated |= line.trim() == "authorization: Bearer fake-test-token";
                }
                assert!(authenticated);
                let mut data = vec![0; length];
                reader.read_exact(&mut data).await.unwrap();
                if let Some(expected) = body {
                    assert_eq!(serde_json::from_slice::<Value>(&data).unwrap(), expected);
                }
                let encoded = response_body.to_string();
                socket.write_all(format!(
                    "HTTP/1.1 {response_status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{encoded}",
                    encoded.len(),
                ).as_bytes()).await.unwrap();
            }
        };
        let client = Client::builder().no_proxy().build().unwrap();
        let mut status = AgentStatus::default();
        let mut handled = HandledJobs::default();
        time::timeout(Duration::from_secs(20), async {
            tokio::join!(
                server,
                run_agent(&client, &config, &mut status, &mut handled)
            );
        })
        .await
        .unwrap();
        assert_eq!(status.error, Some("unauthorized"));
    }
}
