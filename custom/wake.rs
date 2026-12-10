use default_net::interface::{Interface, InterfaceType};
use hbb_common::{
    config::{Config, LanPeers, DEFAULT_LOCAL_SETTINGS, OVERWRITE_LOCAL_SETTINGS},
    log, rand, throttled_log,
    tokio::{self, sync::watch, time},
    toml,
};
use reqwest::{header, Client, RequestBuilder, Response, StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeSet, HashMap, VecDeque},
    fs::{self, File, OpenOptions},
    io,
    net::{Ipv4Addr, UdpSocket},
    path::PathBuf,
    sync::Mutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[cfg(feature = "flutter")]
mod power {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/power.rs"));
}

#[cfg(feature = "flutter")]
mod remote_sessions {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/remote_sessions.rs"));
}

#[cfg(all(
    feature = "flutter",
    any(target_os = "windows", target_os = "macos", target_os = "linux")
))]
mod wallpaper_upload {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/wallpaper_upload.rs"
    ));
}

#[cfg(windows)]
mod windows {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/windows_wake.rs"
    ));
}

#[cfg(any(test, all(feature = "flutter", any(target_os = "macos", windows))))]
mod update_background {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/update_background.rs"));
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
    if !(8..=30).contains(&prefix) || addr.octets()[0] >= 240 {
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
                    if u32::from(ipv4.netmask) != u32::MAX << (32 - ipv4.prefix_len) {
                        continue;
                    }
                    rows.push(WakeInterface {
                        name: iface.name.clone(),
                        index: iface.index,
                        mac,
                        addr,
                        mask: ipv4.netmask,
                        broadcast,
                        wired: !is_wifi(source),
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
// lifetime so the GUI can finish its current poll before yielding the second.
const HOST_LOCK: &str = "mydesk-wake-host.lock";
const POLL_LOCK: &str = "mydesk-wake-poll.lock";
#[cfg(all(feature = "flutter", any(target_os = "macos", target_os = "windows")))]
pub(crate) const WALLPAPER_WRITE_LOCK: &str = "mydesk-wallpaper-write.lock";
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

pub(crate) fn try_lock(name: &str) -> io::Result<Option<File>> {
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

#[derive(Clone, Default, Serialize)]
struct AgentState {
    account_binding: Option<String>,
    running: bool,
    last_wake_ms: Option<u64>,
    error: Option<&'static str>,
}

#[derive(Default)]
struct AgentStatus {
    state: AgentState,
    publisher: Option<watch::Sender<AgentState>>,
}

impl AgentStatus {
    fn publish(&self) {
        if let Some(publisher) = &self.publisher {
            publisher.send_replace(self.state.clone());
        }
    }

    fn update(&mut self, running: bool, error: Option<&'static str>) {
        if self.state.running != running || self.state.error != error {
            self.state.running = running;
            self.state.error = error;
            self.publish();
        }
    }
}

fn write_status(path: &std::path::Path, state: &AgentState) -> hbb_common::ResultType<()> {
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
    let file = options.open(&temp)?;
    serde_json::to_writer(&file, state)?;
    drop(file);
    fs::rename(&temp, path)?;
    Ok(())
}

async fn publish_status(path: PathBuf, mut states: watch::Receiver<AgentState>) {
    loop {
        let state = states.borrow_and_update().clone();
        let path = path.clone();
        match tokio::task::spawn_blocking(move || write_status(&path, &state)).await {
            Ok(Ok(())) => {
                if states.changed().await.is_err() {
                    return;
                }
            }
            _ => {
                throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "MyDesk wake status unavailable"
                );
                time::sleep(CONFIG_INTERVAL).await;
                if states.has_changed().is_err() {
                    return;
                }
            }
        }
    }
}

pub(super) fn background_status() -> String {
    if !matches!(lock(HOST_LOCK), Ok(None)) {
        return String::new();
    }
    match fs::read_to_string(Config::path(STATUS_FILE)) {
        Ok(status) if !status.trim().is_empty() => status,
        Ok(_) => "{}".into(),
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

#[cfg(target_os = "macos")]
fn console_user() -> bool {
    use std::os::unix::fs::MetadataExt;
    fs::metadata("/dev/console")
        .is_ok_and(|metadata| metadata.uid() == unsafe { hbb_common::libc::geteuid() })
}

pub(super) fn foreground_allowed() -> bool {
    #[cfg(target_os = "macos")]
    return console_user();
    #[cfg(windows)]
    return windows::foreground_allowed();
    #[cfg(target_os = "linux")]
    true
}

pub(super) fn acquire_foreground() -> bool {
    if !foreground_allowed() {
        return false;
    }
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

#[cfg(all(feature = "flutter", any(target_os = "macos", target_os = "windows")))]
pub(crate) fn foreground_has_lock() -> bool {
    FOREGROUND.lock().unwrap().is_some()
}

/// A quitting host withdraws its reported remote sessions.
pub(super) async fn clear_remote_sessions_on_quit() {
    #[cfg(feature = "flutter")]
    remote_sessions::clear_on_quit().await;
}

pub(super) fn start_background() {
    #[cfg(all(feature = "flutter", windows))]
    if !crate::platform::is_root() {
        tokio::spawn(remote_sessions::run());
        relay_sync::start();
        tokio::spawn(wallpaper_upload::run());
        tokio::spawn(power::run());
    }
    #[cfg(all(feature = "flutter", unix))]
    if unsafe { hbb_common::libc::geteuid() } != 0 {
        tokio::spawn(remote_sessions::run());
        relay_sync::start();
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        tokio::spawn(wallpaper_upload::run());
        tokio::spawn(power::run());
    }
    if !crate::is_server() {
        return;
    }
    #[cfg(all(feature = "flutter", target_os = "macos"))]
    if unsafe { hbb_common::libc::geteuid() } != 0 {
        tokio::spawn(update_background::run());
    }
    #[cfg(windows)]
    if crate::platform::is_root() {
        tokio::spawn(windows::supervise());
    } else {
        #[cfg(feature = "flutter")]
        tokio::spawn(update_background::run());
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
    user: String,
    preference: String,
}

#[derive(Default, Deserialize)]
struct WakePreferences {
    #[serde(default)]
    options: HashMap<String, toml::Value>,
}

impl WakePreferences {
    async fn load() -> Option<Self> {
        blocking(|| {
            let path = Config::path(format!("{}_local.toml", crate::get_app_name()));
            match fs::read_to_string(path) {
                Ok(content) => match toml::from_str(&content) {
                    Ok(preferences) => Some(preferences),
                    Err(_) => {
                        throttled_log!(
                            Duration::from_secs(60),
                            warn,
                            "Could not parse MyDesk wake preferences"
                        );
                        None
                    }
                },
                Err(error) if error.kind() == io::ErrorKind::NotFound => None,
                Err(_) => {
                    throttled_log!(
                        Duration::from_secs(60),
                        warn,
                        "Could not read MyDesk wake preferences"
                    );
                    None
                }
            }
        })
        .await
        .ok()?
    }

    fn option(&self, key: &str) -> String {
        if let Some(value) = OVERWRITE_LOCAL_SETTINGS.read().unwrap().get(key) {
            return value.clone();
        }
        if let Some(value) = self.options.get(key).and_then(toml::Value::as_str) {
            return value.to_owned();
        }
        DEFAULT_LOCAL_SETTINGS
            .read()
            .unwrap()
            .get(key)
            .cloned()
            .unwrap_or_default()
    }

    fn binding(&self) -> Option<(String, String)> {
        serde_json::from_str::<(String, String)>(&self.option(ACCOUNT))
            .ok()
            .filter(|(_, user)| !user.is_empty())
    }
}

type HostIdentity = (String, String, String);

#[derive(Default)]
struct HostConfig {
    #[cfg(windows)]
    identity: Option<HostIdentity>,
    #[cfg(windows)]
    refresh_at: Option<Instant>,
}

impl HostConfig {
    async fn load(&mut self) -> Option<AgentConfig> {
        #[cfg(target_os = "macos")]
        if !blocking(console_user).await.ok()? {
            return None;
        }
        let preferences = WakePreferences::load().await?;
        let token = preferences.option("access_token");
        let (binding, user) = preferences.binding()?;
        if token.is_empty() {
            return None;
        }
        #[cfg(windows)]
        let (api, custom, device_id) = {
            if self.refresh_at.map_or(true, |at| Instant::now() >= at) {
                if let Some(identity) = windows::host_config().await {
                    self.identity = Some(identity);
                }
                let delay = if self.identity.is_some() { 30 } else { 3 };
                self.refresh_at = Some(Instant::now() + Duration::from_secs(delay));
            }
            self.identity.clone()?
        };
        #[cfg(unix)]
        let (api, custom, device_id): HostIdentity = blocking(|| {
            use base::config::keys::{OPTION_API_SERVER, OPTION_CUSTOM_RENDEZVOUS_SERVER};
            (
                Config::get_option(OPTION_API_SERVER),
                Config::get_option(OPTION_CUSTOM_RENDEZVOUS_SERVER),
                Config::get_id(),
            )
        })
        .await
        .ok()?;
        let api = crate::get_api_server(api, custom);
        let api = api.trim().trim_end_matches('/');
        if device_id.is_empty() || binding != account_token(api, &token) {
            return None;
        }
        let server = wake_server(api)?;
        let preference = account_scope(api, &user);
        Some(AgentConfig {
            server,
            token,
            device_id,
            enabled: preferences.option(&preference) == "Y",
            account_binding: binding,
            user,
            preference,
        })
    }
}

impl AgentConfig {
    async fn still_enabled(&self) -> bool {
        self.current_preferences()
            .await
            .is_some_and(|preferences| preferences.option(&self.preference) == "Y")
    }

    async fn current_preferences(&self) -> Option<WakePreferences> {
        #[cfg(target_os = "macos")]
        if !blocking(console_user).await.unwrap_or(false) {
            return None;
        }
        let preferences = WakePreferences::load().await?;
        let (binding, user) = preferences.binding()?;
        (binding == self.account_binding
            && user == self.user
            && preferences.option("access_token") == self.token)
            .then_some(preferences)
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

async fn wait_for_lock(name: &'static str) -> Option<File> {
    loop {
        match blocking(move || lock(name)).await.ok()? {
            Ok(Some(file)) => return Some(file),
            Ok(None) => time::sleep(CONFIG_INTERVAL).await,
            Err(_) => return None,
        }
    }
}

async fn host() {
    let Some(_host) = wait_for_lock(HOST_LOCK).await else {
        return;
    };
    let status_path = Config::path(STATUS_FILE);
    if let Err(error) = tokio::fs::remove_file(&status_path).await {
        if error.kind() != io::ErrorKind::NotFound {
            log::warn!("Could not clear the MyDesk wake status: {error}");
        }
    }
    let Some(_poll) = wait_for_lock(POLL_LOCK).await else {
        return;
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
    let mut host_config = HostConfig::default();
    let mut config = host_config.load().await;
    let (publisher, states) = watch::channel(AgentState::default());
    tokio::spawn(publish_status(status_path, states));
    let mut unauthorized = None;
    let mut handled = HandledJobs::default();
    let mut limited_until = None;
    loop {
        let mut status = AgentStatus {
            publisher: Some(publisher.clone()),
            state: AgentState {
                account_binding: config.as_ref().map(|config| config.account_binding.clone()),
                ..AgentState::default()
            },
        };
        status.publish();
        let changed = async {
            loop {
                let interval = if config.is_some() {
                    CONFIG_INTERVAL
                } else {
                    Duration::from_secs(10)
                };
                time::sleep(interval).await;
                let current = host_config.load().await;
                if current != config {
                    break current;
                }
            }
        };
        let next = tokio::select! {
            biased;
            next = changed => Some(next),
            _ = async {
                if let Some(config) = &config {
                    if unauthorized.as_ref() == Some(&config.token) {
                        status.update(false, Some("unauthorized"));
                    } else if run_agent(client(config), config, &mut status, &mut handled, &mut limited_until).await {
                        unauthorized = Some(config.token.clone());
                    } else {
                        return;
                    }
                }
                std::future::pending::<()>().await;
            } => None,
        };
        let next = match next {
            Some(next) => next,
            None => {
                time::sleep(CONFIG_INTERVAL).await;
                host_config.load().await
            }
        };
        if let Some(old) = &config {
            if old.enabled
                && unauthorized.as_ref() != Some(&old.token)
                && limited_until.map_or(true, |until| time::Instant::now() >= until)
                && next.as_ref().map_or(true, |new| {
                    new.token != old.token
                        || new.server != old.server
                        || new.device_id != old.device_id
                })
            {
                if let Err(error) = declare(client(old), old, false, Duration::from_secs(3)).await {
                    if !matches!(
                        error,
                        RequestError::Status(StatusCode::FORBIDDEN | StatusCode::NOT_FOUND)
                    ) {
                        throttled_log!(
                            Duration::from_secs(60),
                            warn,
                            "Could not unregister the MyDesk wake agent: {error:?}"
                        );
                    }
                }
            }
        }
        if next.as_ref().map(|new| &new.token) != unauthorized.as_ref() {
            unauthorized = None;
        }
        if config.as_ref().map(|old| &old.account_binding)
            != next.as_ref().map(|new| &new.account_binding)
        {
            handled = HandledJobs::default();
            limited_until = None;
        }
        config = next;
    }
}

#[derive(Debug)]
enum RequestError {
    Status(StatusCode),
    Limited {
        code: &'static str,
        retry_after: Duration,
    },
    Transport,
    InvalidResponse,
    LocalTask,
}

async fn blocking<T: Send + 'static>(
    task: impl FnOnce() -> T + Send + 'static,
) -> Result<T, RequestError> {
    tokio::task::spawn_blocking(task).await.map_err(|_| {
        throttled_log!(
            Duration::from_secs(60),
            warn,
            "MyDesk wake background task failed"
        );
        RequestError::LocalTask
    })
}

async fn request(config: &AgentConfig, builder: RequestBuilder) -> Result<Response, RequestError> {
    let response = builder
        .bearer_auth(&config.token)
        .send()
        .await
        .map_err(|_| RequestError::Transport)?;
    let status = response.status();
    if status == StatusCode::TOO_MANY_REQUESTS {
        let retry_after = response.headers().get(header::RETRY_AFTER).cloned();
        let body = response.json::<Value>().await.ok();
        let (code, retry_after) = rate_limit(retry_after.as_ref(), body.as_ref());
        return Err(RequestError::Limited { code, retry_after });
    }
    if status != StatusCode::OK {
        return Err(RequestError::Status(status));
    }
    Ok(response)
}

pub(crate) fn rate_limit(
    retry_after: Option<&header::HeaderValue>,
    body: Option<&Value>,
) -> (&'static str, Duration) {
    let retry_after = retry_after
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.trim().parse::<u32>().ok())
        .map(|seconds| Duration::from_secs(seconds.into()))
        .unwrap_or_default();
    let code = if body.and_then(|body| body["error"].as_str()) == Some("too_many_polls") {
        "too_many_polls"
    } else {
        "rate_limited"
    };
    (code, retry_after)
}

fn next_backoff(delay: Duration) -> Duration {
    (delay * 2).min(Duration::from_secs(300))
}

#[derive(Default)]
struct HandledJobs(VecDeque<(String, Instant, Option<SendResult>)>);

impl HandledJobs {
    fn result(&mut self, id: &str) -> Option<Option<SendResult>> {
        let now = Instant::now();
        while self.0.front().is_some_and(|(_, until, _)| *until <= now) {
            self.0.pop_front();
        }
        self.0
            .iter()
            .find(|(seen, _, _)| seen == id)
            .map(|(_, _, result)| *result)
    }

    fn remember(&mut self, id: String, result: SendResult) {
        if self.0.len() == 512 {
            self.0.pop_front();
        }
        self.0
            .push_back((id, Instant::now() + Duration::from_secs(150), Some(result)));
    }

    fn acknowledge(&mut self, id: &str) {
        if let Some((_, _, result)) = self.0.iter_mut().find(|(seen, _, _)| seen == id) {
            *result = None;
        }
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
    limited_until: &mut Option<time::Instant>,
) -> bool {
    #[cfg(target_os = "macos")]
    let _activity = config.enabled.then(AgentActivity::start);
    let mut declared = false;
    let mut report = None;
    let mut backoff = CONFIG_INTERVAL;
    loop {
        if let Some(until) = *limited_until {
            if time::Instant::now() < until {
                status.update(false, Some("rate_limited"));
                time::sleep_until(until).await;
            }
        }
        if config.enabled && !declared && !config.still_enabled().await {
            return false;
        }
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
                return true;
            }
            Err(error) => {
                let (detail, minimum) = match error {
                    RequestError::Limited { code, retry_after } => (code, retry_after),
                    RequestError::Status(StatusCode::CONFLICT) => {
                        ("limit_exceeded", Duration::from_secs(300))
                    }
                    RequestError::Status(StatusCode::FORBIDDEN) => ("forbidden", Duration::ZERO),
                    _ => ("poll_unavailable", Duration::ZERO),
                };
                status.update(false, Some(detail));
                throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "MyDesk wake request failed: {error:?}"
                );
                let jitter = Duration::from_millis(rand::random::<u64>() % 1_000);
                let until = time::Instant::now() + backoff.max(minimum) + jitter;
                if detail == "rate_limited" {
                    *limited_until = Some(until);
                }
                time::sleep_until(until).await;
                backoff = next_backoff(backoff);
            }
        }
    }
}

async fn agent_step(
    client: &Client,
    config: &AgentConfig,
    declared: &mut bool,
    report: &mut Option<(Value, Instant, Option<&'static str>)>,
    status: &mut AgentStatus,
    handled: &mut HandledJobs,
) -> Result<(), RequestError> {
    if !*declared {
        match declare(client, config, config.enabled, Duration::from_secs(35)).await {
            Ok(_) => {
                *declared = true;
                if config.enabled {
                    status.update(true, None);
                }
            }
            Err(RequestError::Status(StatusCode::FORBIDDEN)) if !config.enabled => {
                // A live owner can still reject disable. Report network metadata while waiting.
            }
            Err(error) => return Err(error),
        }
    }
    let (snapshot, hostname) = blocking(|| {
        (
            interface_snapshot(),
            crate::common::hostname()
                .chars()
                .take(150)
                .collect::<String>(),
        )
    })
    .await?;
    if snapshot.as_array().is_some_and(|rows| !rows.is_empty())
        && report.as_ref().map_or(true, |(last, at, error)| {
            let interval = if matches!(*error, Some("sync_unavailable" | "forbidden")) {
                30
            } else {
                1800
            };
            snapshot != *last || at.elapsed() >= Duration::from_secs(interval)
        })
    {
        let error = match request(
            config,
            client
                .put(config.url(&["devices", &config.device_id, "network"]))
                .timeout(Duration::from_secs(5))
                .json(&json!({
                    "device_id": config.device_id,
                    "name": hostname,
                    "interfaces": snapshot,
                })),
        )
        .await
        {
            Ok(_) | Err(RequestError::Status(StatusCode::NOT_FOUND)) => None,
            Err(RequestError::Status(StatusCode::FORBIDDEN)) => Some("forbidden"),
            Err(RequestError::Status(StatusCode::CONFLICT)) => Some("limit_exceeded"),
            Err(RequestError::Status(StatusCode::BAD_REQUEST)) => Some("invalid_interface"),
            Err(
                error @ (RequestError::Status(StatusCode::UNAUTHORIZED)
                | RequestError::Limited { .. }),
            ) => {
                return Err(error);
            }
            Err(error) => {
                throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "MyDesk network report failed: {error:?}"
                );
                Some("sync_unavailable")
            }
        };
        *report = Some((snapshot, Instant::now(), error));
    }
    let report_error = report.as_ref().and_then(|(_, _, error)| *error);
    if !config.enabled {
        status.update(false, report_error);
        return Ok(());
    }
    let send_error = status
        .state
        .error
        .filter(|error| matches!(*error, "local_network_denied" | "udp_send_failed"));
    status.update(true, send_error.or(report_error));
    let poll = request(
        config,
        client
            .get(config.url(&["wake-agent", "poll"]))
            .query(&[("device_id", &config.device_id)]),
    )
    .await;
    if matches!(
        poll,
        Err(RequestError::Status(
            StatusCode::NOT_FOUND | StatusCode::FORBIDDEN
        ))
    ) {
        *declared = false;
    }
    let response: Poll = poll?
        .json()
        .await
        .map_err(|_| RequestError::InvalidResponse)?;
    let received = Instant::now();
    for job in response.jobs {
        if !job.unexpired(received) {
            continue;
        }
        let result = match handled.result(&job.job_id) {
            Some(Some(result)) => result,
            Some(None) => continue,
            None => {
                let result = send_job(&job, received).await?;
                handled.remember(job.job_id.clone(), result);
                if result.sent {
                    if let Ok(at) = SystemTime::now().duration_since(UNIX_EPOCH) {
                        status.state.last_wake_ms = Some(at.as_millis() as u64);
                    }
                }
                status.state.error = if result.sent {
                    report_error
                } else {
                    Some(result.detail())
                };
                status.publish();
                result
            }
        };
        if !job.unexpired(received) {
            continue;
        }
        match request(
            config,
            client
                .post(config.url(&["wake", &job.job_id, "result"]))
                .timeout(Duration::from_secs(3))
                .json(&json!({"sent": result.sent, "detail": result.detail()})),
        )
        .await
        {
            Ok(_) | Err(RequestError::Status(StatusCode::NOT_FOUND)) => {
                handled.acknowledge(&job.job_id);
            }
            Err(
                error @ (RequestError::Status(StatusCode::UNAUTHORIZED)
                | RequestError::Limited { .. }),
            ) => {
                return Err(error);
            }
            Err(error) => {
                throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "MyDesk wake result could not be reported: {error:?}"
                );
            }
        }
    }
    Ok(())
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

#[derive(Clone, Copy, Default)]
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
) {
    if packets.is_empty() {
        return;
    }
    let mut routes = BTreeSet::new();
    for iface in interfaces {
        if !routes.insert((iface.index, iface.addr, iface.broadcast)) {
            continue;
        }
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

async fn send_job(job: &Job, received: Instant) -> Result<SendResult, RequestError> {
    let packets = magic_packets(
        job.packets
            .iter()
            .filter_map(|packet| packet.mac.parse().ok()),
    );
    let mut result = SendResult::default();
    if packets.is_empty() {
        return Ok(result);
    }
    let mut interfaces = blocking(wake_interfaces).await?;
    let mut packets = packets;
    let ttl = Duration::from_millis(job.ttl_ms);
    for round in 0..3 {
        if round != 0 {
            time::sleep(Duration::from_millis(300)).await;
        }
        (packets, interfaces, result) = blocking(move || {
            if received.elapsed() < ttl {
                send_round(&packets, &interfaces, &mut result);
            }
            (packets, interfaces, result)
        })
        .await?;
        if !job.unexpired(received) {
            break;
        }
    }
    Ok(result)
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
    send_round(&packets, &wake_interfaces(), &mut result);
    result.detail().into()
}

pub(super) fn send_local(id: &str) -> String {
    let peers = LanPeers::load();
    let Some(peer) = peers.peers.iter().find(|peer| peer.id == id) else {
        return "udp_send_failed".into();
    };
    let packets = magic_packets(peer.ip_mac.values().filter_map(|mac| mac.parse().ok()));
    let mut result = SendResult::default();
    send_round(&packets, &wake_interfaces(), &mut result);
    result.detail().into()
}

#[cfg(target_os = "macos")]
struct AgentActivity;

#[cfg(target_os = "macos")]
impl AgentActivity {
    fn start() -> Self {
        set_activity(true);
        Self
    }
}

#[cfg(target_os = "macos")]
impl Drop for AgentActivity {
    fn drop(&mut self) {
        set_activity(false);
    }
}

#[cfg(target_os = "macos")]
pub(super) fn set_activity(enabled: bool) {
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
                let options = 0x00ff_ffff_u64 & !(1_u64 << 20);
                let token: *mut objc::runtime::Object = msg_send![process,
                    beginActivityWithOptions: options reason: reason];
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
        assert_eq!(broadcast(addr, 7), None);
        assert!(broadcast(addr, 8).is_some());
        assert_eq!(broadcast(Ipv4Addr::new(240, 0, 0, 1), 24), None);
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
    async fn agent_redeclares_after_403_and_acknowledges_jobs_despite_network_quota() {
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
            user: String::new(),
            preference: String::new(),
        };
        let server = async {
            let network = (
                "PUT /api/mydesk/devices/123456/network",
                None,
                "409 Conflict",
                json!({"error": "limit_exceeded"}),
            );
            let declare = (
                "PUT /api/mydesk/wake-agent",
                Some(json!({"device_id": "123456", "enabled": true})),
                "200 OK",
                json!({}),
            );
            let poll = "GET /api/mydesk/wake-agent/poll?device_id=123456";
            let sent = json!({"sent": false, "detail": "udp_send_failed"});
            let jobs = json!({"jobs": [
                {"job_id": "expired", "ttl_ms": 0, "packets": []},
                {"job_id": "gone", "ttl_ms": 60000, "packets": []},
                {"job_id": "retry", "ttl_ms": 60000, "packets": []},
            ]});
            for (path, body, response_status, response_body) in [
                declare.clone(),
                (poll, None, "403 Forbidden", json!({})),
                declare,
                (poll, None, "200 OK", jobs.clone()),
                (
                    "POST /api/mydesk/wake/gone/result",
                    Some(sent.clone()),
                    "404 Not Found",
                    json!({}),
                ),
                (
                    "POST /api/mydesk/wake/retry/result",
                    Some(sent.clone()),
                    "503 Service Unavailable",
                    json!({}),
                ),
                (poll, None, "200 OK", jobs),
                (
                    "POST /api/mydesk/wake/retry/result",
                    Some(sent),
                    "200 OK",
                    json!({}),
                ),
                (
                    poll,
                    None,
                    "429 Too Many Requests",
                    json!({"error": "too_many_polls"}),
                ),
                (poll, None, "401 Unauthorized", json!({})),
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
                let retry_header = if response_status.starts_with("429") {
                    "retry-after: 37\r\n"
                } else {
                    ""
                };
                socket.write_all(format!(
                    "HTTP/1.1 {response_status}\r\n{retry_header}content-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{encoded}",
                    encoded.len(),
                ).as_bytes()).await.unwrap();
            }
        };
        let client = Client::builder().no_proxy().build().unwrap();
        let mut status = AgentStatus::default();
        let mut handled = HandledJobs::default();
        let exercise = async {
            let mut declared = false;
            let mut report = None;
            for expected in [403, 200, 200, 429, 401] {
                let result = agent_step(
                    &client,
                    &config,
                    &mut declared,
                    &mut report,
                    &mut status,
                    &mut handled,
                )
                .await;
                match (expected, result) {
                    (200, Ok(())) => assert!(status.state.running),
                    (429, Err(RequestError::Limited { code, retry_after })) => {
                        assert_eq!(code, "too_many_polls");
                        assert_eq!(retry_after, Duration::from_secs(37));
                    }
                    (code, Err(RequestError::Status(status))) => assert_eq!(status.as_u16(), code),
                    (code, result) => panic!("Expected HTTP {code}, got {result:?}"),
                }
            }
        };
        time::timeout(Duration::from_secs(20), async {
            tokio::join!(server, exercise);
        })
        .await
        .unwrap();
    }
}
