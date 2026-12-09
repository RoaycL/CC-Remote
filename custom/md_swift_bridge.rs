//! C-ABI prototype bridge for a future native macOS (SwiftUI) main window.
//!
//! This module is compiled on macOS only (`#[cfg(target_os = "macos")]`) and is
//! intentionally not wired into any UI yet. It exposes a small JSON RPC surface
//! (`md_bridge_version`, `md_bridge_call`, `md_bridge_free`) and a quiescent
//! event callback registration hook (`md_bridge_set_callback`).
//!
//! Blocking & panic behavior:
//! - Release builds use `panic = 'abort'`, so `catch_unwind` only protects
//!   unwind profiles (debug/test). Calls that may enter `#[tokio::main]` IPC
//!   wrappers (`my_id`) execute on a dedicated non-Tokio worker thread with a
//!   5s timeout so calling from inside an existing Tokio runtime never panics.
//! - `app_version` and `online_state` are non-blocking in-memory reads;
//!   `get_option` / `get_local_option` are in-memory reads (first call loads
//!   local config from disk); `peers`, `set_local_option`, `set_alias`,
//!   `set_favorite`, and `remove_peer` perform synchronous local config disk
//!   I/O.
//! - `set_local_option` persists via `LocalConfig::refresh_from_file` and reads
//!   back the stored value, returning `{"error": ...}` if the key is fixed /
//!   overridden, persistence fails, or the stored value differs.
//!
//! Security boundary:
//! - Read/write option methods block any key containing sensitive substrings
//!   (`password`, `passwd`, `token`, `key`, `secret`, `pk`, `salt`, `2fa`,
//!   `totp`, case-insensitive).
//! - `set_local_option` additionally restricts writes to non-secret `md-*` keys
//!   plus an explicit UI-only allow-list so the shell cannot mutate transport,
//!   security-policy, filesystem-path, or rendering configuration.
//! - `peers` returns only `{id, alias, platform, hostname, username, favorite,
//!   online?}` and never includes password hashes or raw peer option maps.
//!   (`PeerConfig` does not store a last-connected timestamp; `recent` is
//!   already ordered newest-first by peer config mtime, matching
//!   `flutter_ffi::main_load_recent_peers`.)
//! - Peer write methods (`set_alias`, `set_favorite`, `remove_peer`) validate
//!   peer IDs using upstream's `crate::common::is_valid_untrusted_peer_id` rule
//!   (plus rejecting `.` / `..`), use fallible `PeerConfig` / `LocalConfig`
//!   storage paths, return `{"error": ...}` on persistence failure (and
//!   `"peer has no local config"` when renaming a peer without a persisted
//!   local config / platform), and emit `peers_changed` only after success.
//! - Connection-starting operations are intentionally excluded from this
//!   prototype.
//!
//! Event delivery hooks (not wired into upstream code yet to keep the diff
//! confined to `src/lib.rs`):
//! - `online_state`: hook `emit_online_state(status_num)` in
//!   `src/ui_interface.rs` inside `check_connect_status_` when `UI_STATUS`
//!   transitions (`ipc::Data::OnlineStatus` and IPC disconnect), only when
//!   `status_num` changes.
//! - `peers_changed`: hook `emit_peers_changed()` when favorites or stored peer
//!   metadata mutate (`src/ui_interface.rs::store_fav`, peer removal / alias
//!   writes in `src/flutter_ffi.rs`, or polling/observing
//!   `hbb_common::config::NEW_STORED_PEER_CONFIG`).

#[cfg(feature = "flutter")]
#[path = "md_bridge_file_transfer.rs"]
mod file_transfer;

use hbb_common::config::{LanPeers, LocalConfig, PeerConfig, OVERWRITE_LOCAL_SETTINGS};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    cell::Cell,
    collections::{HashMap, HashSet},
    ffi::{CStr, CString},
    os::raw::{c_char, c_void},
    panic::{catch_unwind, AssertUnwindSafe},
    sync::{mpsc, Condvar, Mutex, OnceLock},
    time::Duration,
};

pub const MD_BRIDGE_ABI_VERSION: u32 = 1;

/// Upper bound for IPC-backed bridge calls (e.g. `my_id`, which runs up to two
/// 2s internal IPC requests before falling back to local config).
const BRIDGE_IPC_TIMEOUT: Duration = Duration::from_secs(5);
const BRIDGE_WORKER_QUEUE_CAPACITY: usize = 16;
/// Maximum character length for a peer alias (covers the 40-char remark counter
/// and 64-char text field cap in `flutter/lib/mydesk/pages/favorites_page.dart`).
const MAX_PEER_ALIAS_CHARS: usize = 64;

const BLOCKED_OPTION_SUBSTRINGS: &[&str] = &[
    "password",
    "passwd",
    "token",
    "key",
    "secret",
    "pk",
    "salt",
    "2fa",
    "totp",
];

/// Non-`md-` local options that a macOS main window may safely write.
///
/// Restricting writes to `md-*` keys plus this UI-only allow-list (after secret
/// filtering) prevents the bridge from mutating transport, security-policy,
/// recording-path, or rendering settings in `LocalConfig`.
const LOCKED_LOCAL_OPTION_KEYS: &[&str] = &["md-virtual-display"];

const ALLOWED_LOCAL_OPTION_KEYS: &[&str] = &[
    "lang",
    "theme",
    "peer-sorting",
    "peer-tab-index",
    "peer-tab-order",
    "peer-tab-visible",
    "peer-card-ui-type",
    "enable-confirm-closing-tabs",
    "enable-open-new-connections-in-tabs",
    "enable-check-update",
];

pub type MdBridgeEventCallback = extern "C" fn(*const c_char, *mut c_void);

#[derive(Clone, Copy)]
struct EventSlot {
    cb: MdBridgeEventCallback,
    ctx: usize,
}

struct CallbackState {
    slot: Option<EventSlot>,
    generation: u64,
    in_flight: Vec<(u64, usize)>,
}

struct CallbackRegistry {
    state: Mutex<CallbackState>,
    drained: Condvar,
}

thread_local! {
    static IN_EVENT_CALLBACK_DEPTH: Cell<usize> = const { Cell::new(0) };
}

impl CallbackRegistry {
    fn new() -> Self {
        Self {
            state: Mutex::new(CallbackState {
                slot: None,
                generation: 0,
                in_flight: Vec::new(),
            }),
            drained: Condvar::new(),
        }
    }

    fn lock_state(&self) -> std::sync::MutexGuard<'_, CallbackState> {
        match self.state.lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        }
    }

    fn set_callback(&self, slot: Option<EventSlot>) {
        let mut guard = self.lock_state();
        guard.generation = guard.generation.saturating_add(1);
        let new_generation = guard.generation;
        guard.slot = slot;

        // Avoid self-deadlock when called re-entrantly from an event callback thread.
        if IN_EVENT_CALLBACK_DEPTH.with(|depth| depth.get() > 0) {
            return;
        }

        while guard
            .in_flight
            .iter()
            .any(|&(gen, count)| gen < new_generation && count > 0)
        {
            guard = match self.drained.wait(guard) {
                Ok(guard) => guard,
                Err(poisoned) => poisoned.into_inner(),
            };
        }
    }

    fn begin_delivery(&self) -> Option<(EventSlot, InFlightGuard<'_>)> {
        let mut guard = self.lock_state();
        let slot = guard.slot?;
        let generation = guard.generation;
        if let Some((_, count)) = guard.in_flight.iter_mut().find(|(g, _)| *g == generation) {
            *count += 1;
        } else {
            guard.in_flight.push((generation, 1));
        }
        drop(guard);
        Some((slot, InFlightGuard::new(self, generation)))
    }
}

struct InFlightGuard<'a> {
    registry: &'a CallbackRegistry,
    generation: u64,
}

impl<'a> InFlightGuard<'a> {
    fn new(registry: &'a CallbackRegistry, generation: u64) -> Self {
        IN_EVENT_CALLBACK_DEPTH.with(|depth| depth.set(depth.get() + 1));
        Self {
            registry,
            generation,
        }
    }
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        IN_EVENT_CALLBACK_DEPTH.with(|depth| depth.set(depth.get().saturating_sub(1)));
        let mut guard = self.registry.lock_state();
        let mut drained_generation = false;
        if let Some(pos) = guard
            .in_flight
            .iter()
            .position(|&(g, _)| g == self.generation)
        {
            if guard.in_flight[pos].1 <= 1 {
                guard.in_flight.swap_remove(pos);
                drained_generation = true;
            } else {
                guard.in_flight[pos].1 -= 1;
            }
        }
        drop(guard);
        if drained_generation {
            self.registry.drained.notify_all();
        }
    }
}

static EVENT_CALLBACK: OnceLock<CallbackRegistry> = OnceLock::new();

fn event_callback_registry() -> &'static CallbackRegistry {
    EVENT_CALLBACK.get_or_init(CallbackRegistry::new)
}

type WorkerJob = Box<dyn FnOnce() + Send + 'static>;

/// Dedicated non-Tokio worker thread for bridge calls that may enter
/// `#[tokio::main]` IPC helpers (e.g. `ipc::get_id()`). Running them off the
/// caller's thread prevents nested-runtime panics, which cannot be caught when
/// the release profile compiles with `panic = 'abort'`.
#[derive(Clone)]
struct BridgeWorker {
    tx: mpsc::SyncSender<WorkerJob>,
}

impl BridgeWorker {
    fn spawn(name: &str) -> Result<Self, String> {
        let (tx, rx) = mpsc::sync_channel::<WorkerJob>(BRIDGE_WORKER_QUEUE_CAPACITY);
        std::thread::Builder::new()
            .name(name.to_owned())
            .spawn(move || {
                while let Ok(job) = rx.recv() {
                    let _ = catch_unwind(AssertUnwindSafe(job));
                }
            })
            .map_err(|err| format!("failed to start bridge worker: {err}"))?;
        Ok(Self { tx })
    }

    fn run<T, F>(&self, timeout: Duration, work: F) -> Result<T, String>
    where
        T: Send + 'static,
        F: FnOnce() -> T + Send + 'static,
    {
        let (reply_tx, reply_rx) = mpsc::sync_channel::<Result<T, String>>(1);
        let job: WorkerJob = Box::new(move || {
            let outcome = match catch_unwind(AssertUnwindSafe(work)) {
                Ok(value) => Ok(value),
                Err(_) => Err("internal panic".to_owned()),
            };
            let _ = reply_tx.send(outcome);
        });
        self.tx.try_send(job).map_err(|err| match err {
            mpsc::TrySendError::Full(_) => "bridge worker queue is full".to_owned(),
            mpsc::TrySendError::Disconnected(_) => "bridge worker is unavailable".to_owned(),
        })?;
        match reply_rx.recv_timeout(timeout) {
            Ok(outcome) => outcome,
            Err(mpsc::RecvTimeoutError::Timeout) => Err(format!(
                "bridge call timed out after {}ms",
                timeout.as_millis()
            )),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                Err("bridge worker terminated unexpectedly".to_owned())
            }
        }
    }
}

static BRIDGE_WORKER: Mutex<Option<BridgeWorker>> = Mutex::new(None);

fn run_on_bridge_worker<T, F>(timeout: Duration, work: F) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce() -> T + Send + 'static,
{
    let worker = {
        let mut guard = match BRIDGE_WORKER.lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        if let Some(worker) = guard.as_ref() {
            worker.clone()
        } else {
            let spawned = BridgeWorker::spawn("md-bridge-worker")?;
            *guard = Some(spawned.clone());
            spawned
        }
    };
    worker.run(timeout, work)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
struct PeerSummary {
    id: String,
    alias: String,
    platform: String,
    hostname: String,
    username: String,
    favorite: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    online: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
struct PeersSnapshot {
    recent: Vec<PeerSummary>,
    favorites: Vec<PeerSummary>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
struct OnlineState {
    status_num: i32,
    online: bool,
}

impl OnlineState {
    fn from_status_num(status_num: i32) -> Self {
        Self {
            status_num,
            online: status_num == 1,
        }
    }
}

#[derive(Deserialize)]
struct KeyArgs {
    key: String,
}

#[derive(Deserialize)]
struct SetLocalOptionArgs {
    key: String,
    value: String,
}

#[derive(Deserialize)]
struct PeerIdArgs {
    id: String,
}

#[derive(Deserialize)]
struct QueryOnlinesArgs {
    ids: Vec<String>,
}

#[derive(Deserialize)]
struct SetAliasArgs {
    id: String,
    alias: String,
}

#[derive(Deserialize)]
struct SetFavoriteArgs {
    id: String,
    favorite: bool,
}

trait BridgeBackend {
    fn my_id(&self) -> Result<String, String>;
    fn get_option(&self, key: &str) -> String;
    fn get_local_option(&self, key: &str) -> String;
    fn set_local_option(&self, key: &str, value: &str) -> Result<(), String>;
    fn peers(&self) -> PeersSnapshot;
    fn set_alias(&self, id: &str, alias: &str) -> Result<(), String>;
    fn set_favorite(&self, id: &str, favorite: bool) -> Result<(), String>;
    fn remove_peer(&self, id: &str) -> Result<(), String>;
    /// Starts an online-state query; the result arrives as a `peers_online`
    /// event. Test backends keep the default.
    fn query_onlines(&self, _ids: Vec<String>) -> Result<(), String> {
        Err("query_onlines is not supported by this backend".to_owned())
    }
    /// Returns the signed-in account summary (never tokens or headers).
    /// Test backends keep the default.
    fn account(&self) -> Result<crate::md_bridge_account::AccountState, String> {
        Err("account is not supported by this backend".to_owned())
    }
    /// Starts an account-devices query; the result arrives as an
    /// `account_devices` event. Test backends keep the default.
    fn query_account_devices(&self) -> Result<(), String> {
        Err("query_account_devices is not supported by this backend".to_owned())
    }
    fn app_version(&self) -> String;
    /// Returns the current rendezvous online status snapshot (`UI_STATUS`).
    fn online_state(&self) -> OnlineState {
        OnlineState::from_status_num(0)
    }
}

fn is_fixed_local_option_key(key: &str) -> bool {
    match OVERWRITE_LOCAL_SETTINGS.read() {
        Ok(map) => map.contains_key(key),
        Err(poisoned) => poisoned.into_inner().contains_key(key),
    }
}

fn expected_local_option_readback<'a>(key: &str, value: &'a str) -> &'a str {
    // `crate::get_local_option` normalizes legacy Portuguese codes to "pt-br".
    if key == "lang" && (value == "pt" || value == "br") {
        "pt-br"
    } else {
        value
    }
}

struct RuntimeBackend;

impl BridgeBackend for RuntimeBackend {
    fn my_id(&self) -> Result<String, String> {
        run_on_bridge_worker(BRIDGE_IPC_TIMEOUT, || {
            #[cfg(feature = "flutter")]
            {
                crate::ui_interface::get_id()
            }
            #[cfg(not(feature = "flutter"))]
            {
                crate::ipc::get_id()
            }
        })
    }

    fn get_option(&self, key: &str) -> String {
        crate::ui_interface::get_option(key)
    }

    fn get_local_option(&self, key: &str) -> String {
        crate::ui_interface::get_local_option(key.to_owned())
    }

    fn set_local_option(&self, key: &str, value: &str) -> Result<(), String> {
        if is_fixed_local_option_key(key) {
            return Err(format!("local option '{key}' is fixed and cannot be modified"));
        }
        LocalConfig::refresh_from_file(Some((key, value)))
            .map_err(|err| format!("failed to persist local option '{key}': {err}"))
    }

    fn peers(&self) -> PeersSnapshot {
        let fav_ids = crate::ui_interface::get_fav();
        let fav_set: HashSet<&str> = fav_ids.iter().map(String::as_str).collect();

        let recent_raw = PeerConfig::peers(None);
        let mut by_id: HashMap<String, PeerSummary> = HashMap::with_capacity(recent_raw.len());
        let mut recent = Vec::with_capacity(recent_raw.len());
        for (id, _, peer) in recent_raw {
            let favorite = fav_set.contains(id.as_str());
            let summary = PeerSummary {
                id: id.clone(),
                alias: peer.options.get("alias").cloned().unwrap_or_default(),
                platform: peer.info.platform,
                hostname: peer.info.hostname,
                username: peer.info.username,
                favorite,
                online: None,
            };
            by_id.entry(id).or_insert_with(|| summary.clone());
            recent.push(summary);
        }

        let mut lan_by_id: Option<HashMap<String, (String, String, String)>> = None;
        let mut seen_favs = HashSet::with_capacity(fav_ids.len());
        let mut favorites = Vec::with_capacity(fav_ids.len());
        for fav_id in fav_ids {
            if !seen_favs.insert(fav_id.clone()) {
                continue;
            }
            if let Some(summary) = by_id.get(&fav_id) {
                favorites.push(summary.clone());
                continue;
            }
            let lan = lan_by_id.get_or_insert_with(|| {
                LanPeers::load()
                    .peers
                    .into_iter()
                    .map(|p| (p.id, (p.platform, p.hostname, p.username)))
                    .collect()
            });
            if let Some((platform, hostname, username)) = lan.get(&fav_id) {
                favorites.push(PeerSummary {
                    id: fav_id,
                    alias: String::new(),
                    platform: platform.clone(),
                    hostname: hostname.clone(),
                    username: username.clone(),
                    favorite: true,
                    online: None,
                });
            }
        }

        PeersSnapshot { recent, favorites }
    }

    fn set_alias(&self, id: &str, alias: &str) -> Result<(), String> {
        PeerConfig::try_set_alias(id, alias).map_err(|err| err.to_string())
    }

    fn set_favorite(&self, id: &str, favorite: bool) -> Result<(), String> {
        LocalConfig::try_update_fav(id, favorite)
            .map(|_| ())
            .map_err(|err| format!("failed to persist favorite: {err}"))
    }

    fn query_onlines(&self, ids: Vec<String>) -> Result<(), String> {
        crate::md_bridge_onlines::query(ids)
    }

    fn account(&self) -> Result<crate::md_bridge_account::AccountState, String> {
        Ok(crate::md_bridge_account::account_state())
    }

    fn query_account_devices(&self) -> Result<(), String> {
        crate::md_bridge_account::query_devices()
    }

    fn remove_peer(&self, id: &str) -> Result<(), String> {
        PeerConfig::try_remove(id).map_err(|err| format!("failed to remove peer: {err}"))
    }

    fn app_version(&self) -> String {
        if crate::updater::cc::enabled() {
            crate::updater::cc::current_version().to_owned()
        } else {
            crate::ui_interface::get_version()
        }
    }

    fn online_state(&self) -> OnlineState {
        OnlineState::from_status_num(crate::ui_interface::get_connect_status().status_num)
    }
}

fn is_valid_peer_id(id: &str) -> bool {
    crate::common::is_valid_untrusted_peer_id(id) && id != "." && id != ".."
}

#[cfg(test)]
fn update_favorites_list(favs: &mut Vec<String>, id: &str, favorite: bool) -> bool {
    if favorite {
        if favs.iter().any(|existing| existing == id) {
            false
        } else {
            favs.push(id.to_owned());
            true
        }
    } else {
        let before = favs.len();
        favs.retain(|existing| existing != id);
        favs.len() != before
    }
}

fn validate_and_trim_alias(raw: &str) -> Result<&str, String> {
    let trimmed = raw.trim();
    if trimmed.chars().any(char::is_control) {
        return Err("alias must not contain control characters".to_owned());
    }
    if trimmed.chars().count() > MAX_PEER_ALIAS_CHARS {
        return Err(format!(
            "alias exceeds maximum length of {MAX_PEER_ALIAS_CHARS} characters"
        ));
    }
    Ok(trimmed)
}

fn is_valid_option_key(key: &str) -> bool {
    !key.is_empty() && !key.chars().any(|c| c.is_control() || c.is_whitespace())
}

fn is_secret_option_key(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    BLOCKED_OPTION_SUBSTRINGS
        .iter()
        .any(|needle| lower.contains(needle))
}

fn is_writable_local_option_key(key: &str) -> bool {
    if !is_valid_option_key(key) || is_secret_option_key(key) {
        return false;
    }
    // Keys behind the settings PIN lock (MdSettings._securityKeys) are never
    // writable here, so the bridge cannot bypass 客户端锁定.
    if LOCKED_LOCAL_OPTION_KEYS.contains(&key) {
        return false;
    }
    (key.starts_with("md-") && key.len() > 3) || ALLOWED_LOCAL_OPTION_KEYS.contains(&key)
}

fn parse_args_object(args_json: Option<&str>) -> Result<Value, String> {
    let Some(raw) = args_json else {
        return Ok(json!({}));
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(json!({}));
    }
    let parsed: Value =
        serde_json::from_str(trimmed).map_err(|err| format!("invalid json: {err}"))?;
    if !parsed.is_object() {
        return Err("args_json must be a JSON object".to_owned());
    }
    Ok(parsed)
}

fn dispatch(
    backend: &dyn BridgeBackend,
    method: &str,
    args_json: Option<&str>,
) -> Result<Value, String> {
    let args = parse_args_object(args_json)?;
    match method {
        "my_id" => Ok(Value::String(backend.my_id()?)),
        "app_version" => Ok(Value::String(backend.app_version())),
        "online_state" => serde_json::to_value(backend.online_state())
            .map_err(|err| format!("failed to serialize online_state: {err}")),
        "peers" => serde_json::to_value(backend.peers())
            .map_err(|err| format!("failed to serialize peers: {err}")),
        #[cfg(feature = "flutter")]
        "file_transfer_window" => {
            file_transfer::set_window(
                args,
                // On by default; md-native-file-transfer=N opts out.
                backend.get_local_option(file_transfer::NATIVE_OPTION) != "N",
            )
        }
        #[cfg(feature = "flutter")]
        "file_transfer_sessions" | "file_transfer_read_local_directory" => {
            if backend.get_local_option(file_transfer::OPTION) != "Y"
                && backend.get_local_option(file_transfer::NATIVE_OPTION) == "N"
                && !file_transfer::has_window(&args)
            {
                return Err("file transfer bridge is disabled".to_owned());
            }
            if method == "file_transfer_sessions" {
                Ok(file_transfer::sessions())
            } else {
                file_transfer::request_local_directory(args)
            }
        }
        "set_alias" => {
            let req: SetAliasArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            if !is_valid_peer_id(&req.id) {
                return Err("invalid peer id".to_owned());
            }
            let alias = validate_and_trim_alias(&req.alias)?;
            backend.set_alias(&req.id, alias)?;
            emit_peers_changed();
            Ok(Value::Bool(true))
        }
        "set_favorite" => {
            let req: SetFavoriteArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            if !is_valid_peer_id(&req.id) {
                return Err("invalid peer id".to_owned());
            }
            backend.set_favorite(&req.id, req.favorite)?;
            emit_peers_changed();
            Ok(Value::Bool(true))
        }
        "query_onlines" => {
            let req: QueryOnlinesArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            backend.query_onlines(req.ids)?;
            Ok(Value::Bool(true))
        }
        "account" => serde_json::to_value(backend.account()?)
            .map_err(|err| format!("failed to serialize account: {err}")),
        "query_account_devices" => {
            backend.query_account_devices()?;
            Ok(Value::Bool(true))
        }
        "remove_peer" => {
            let req: PeerIdArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            if !is_valid_peer_id(&req.id) {
                return Err("invalid peer id".to_owned());
            }
            backend.remove_peer(&req.id)?;
            emit_peers_changed();
            Ok(Value::Bool(true))
        }
        "get_option" => {
            let req: KeyArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            if !is_valid_option_key(&req.key) {
                return Err("invalid option key".to_owned());
            }
            if is_secret_option_key(&req.key) {
                return Err("option key is forbidden".to_owned());
            }
            Ok(Value::String(backend.get_option(&req.key)))
        }
        "get_local_option" => {
            let req: KeyArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            if !is_valid_option_key(&req.key) {
                return Err("invalid option key".to_owned());
            }
            if is_secret_option_key(&req.key) {
                return Err("option key is forbidden".to_owned());
            }
            Ok(Value::String(backend.get_local_option(&req.key)))
        }
        "set_local_option" => {
            let req: SetLocalOptionArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            if !is_valid_option_key(&req.key) {
                return Err("invalid option key".to_owned());
            }
            if is_secret_option_key(&req.key) {
                return Err("option key is forbidden".to_owned());
            }
            if !is_writable_local_option_key(&req.key) {
                return Err("local option key is not writable".to_owned());
            }
            backend.set_local_option(&req.key, &req.value)?;
            let stored = backend.get_local_option(&req.key);
            let expected = expected_local_option_readback(&req.key, &req.value);
            if stored != expected {
                return Err(format!(
                    "local option '{}' was not updated (stored value differs)",
                    req.key
                ));
            }
            Ok(Value::Bool(true))
        }
        // The end-to-end encrypted vault; blocking (network, Argon2id), so
        // Swift calls it off the main thread. Items cannot be read back here.
        "vault" => {
            #[derive(Deserialize)]
            struct VaultArgs {
                method: String,
                #[serde(default)]
                args: Value,
            }
            let req: VaultArgs =
                serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
            crate::md_vault::client::ui_call(&req.method, req.args)
        }
        _ => Err(format!("unknown method: {method}")),
    }
}

fn format_response(result: Result<Value, String>) -> String {
    match result {
        Ok(value) => json!({ "ok": value }).to_string(),
        Err(message) => json!({ "error": message }).to_string(),
    }
}

fn into_c_string_ptr(text: String) -> *mut c_char {
    match CString::new(text) {
        Ok(cs) => cs.into_raw(),
        Err(_) => match CString::new(r#"{"error":"failed to encode response"}"#) {
            Ok(cs) => cs.into_raw(),
            Err(_) => std::ptr::null_mut(),
        },
    }
}

fn md_bridge_call_with_backend(
    backend: &dyn BridgeBackend,
    method: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if method.is_null() {
            return format_response(Err("method must not be null".to_owned()));
        }
        // SAFETY: Caller guarantees `method` is a valid NUL-terminated C string for this call.
        let method_str = match unsafe { CStr::from_ptr(method) }.to_str() {
            Ok(s) => s,
            Err(_) => return format_response(Err("method must be valid UTF-8".to_owned())),
        };
        let args_str = if args_json.is_null() {
            None
        } else {
            // SAFETY: Caller guarantees `args_json` is a valid NUL-terminated C string for this call.
            match unsafe { CStr::from_ptr(args_json) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => {
                    return format_response(Err("args_json must be valid UTF-8".to_owned()));
                }
            }
        };
        format_response(dispatch(backend, method_str, args_str))
    }));

    match result {
        Ok(payload) => into_c_string_ptr(payload),
        Err(_) => into_c_string_ptr(r#"{"error":"internal panic"}"#.to_owned()),
    }
}

#[no_mangle]
pub extern "C" fn md_bridge_version() -> u32 {
    MD_BRIDGE_ABI_VERSION
}

#[no_mangle]
pub extern "C" fn md_bridge_call(
    method: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    md_bridge_call_with_backend(&RuntimeBackend, method, args_json)
}

#[no_mangle]
pub extern "C" fn md_bridge_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `ptr` must be a pointer returned by `md_bridge_call` and freed at most once.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }));
}

#[no_mangle]
pub extern "C" fn md_bridge_set_callback(
    cb: Option<MdBridgeEventCallback>,
    ctx: *mut c_void,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let slot = cb.map(|cb| EventSlot {
            cb,
            ctx: ctx as usize,
        });
        let subscribed = slot.is_some();
        event_callback_registry().set_callback(slot);
        if subscribed {
            crate::md_bridge_events::watch_peer_files_once();
        }
    }));
}

/// Emit a JSON event to the registered Swift callback, if any.
///
/// The registry tracks in-flight deliveries per slot generation so calling
/// `md_bridge_set_callback` from any non-callback thread waits until prior
/// deliveries finish before returning (making unregister quiescent). Re-entrant
/// calls to `md_bridge_set_callback` from the callback thread update the slot
/// immediately without waiting so they cannot deadlock. The C string pointer
/// passed to the callback is valid only for the duration of the invocation.
pub(crate) fn emit_event(event: &Value) {
    let Some((slot, _in_flight)) = event_callback_registry().begin_delivery() else {
        return;
    };
    let Ok(serialized) = serde_json::to_string(event) else {
        return;
    };
    let Ok(c_event) = CString::new(serialized) else {
        return;
    };
    let _ = catch_unwind(AssertUnwindSafe(|| {
        (slot.cb)(c_event.as_ptr(), slot.ctx as *mut c_void);
    }));
}

pub(crate) fn emit_peers_changed() {
    emit_event(&json!({ "type": "peers_changed" }));
}

#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn emit_online_state(status_num: i32) {
    let state = OnlineState::from_status_num(status_num);
    emit_event(&json!({
        "type": "online_state",
        "status_num": state.status_num,
        "online": state.online,
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        ptr,
        sync::{
            atomic::{AtomicBool, AtomicUsize, Ordering},
            Arc,
        },
        thread,
    };

    static EVENT_TEST_GUARD: Mutex<()> = Mutex::new(());

    #[cfg(feature = "flutter")]
    #[test]
    fn md_file_transfer_bridge_is_disabled_when_opted_out() {
        let backend = MockBackend {
            fixed_local_options: HashMap::from([(file_transfer::NATIVE_OPTION.to_owned(), "N".to_owned())]),
            ..MockBackend::default()
        };
        for method in ["file_transfer_sessions", "file_transfer_read_local_directory"] {
            assert_eq!(
                dispatch(&backend, method, None).unwrap_err(),
                "file transfer bridge is disabled"
            );
        }
    }

    #[cfg(feature = "flutter")]
    #[test]
    fn md_file_transfer_window_lifetime() {
        let disabled = MockBackend {
            fixed_local_options: HashMap::from([(file_transfer::NATIVE_OPTION.to_owned(), "N".to_owned())]),
            ..MockBackend::default()
        };
        let enabled = MockBackend {
            fixed_local_options: HashMap::from([(file_transfer::NATIVE_OPTION.to_owned(), "Y".to_owned())]),
            ..MockBackend::default()
        };
        let id = uuid::Uuid::new_v4();
        let open = format!(r#"{{"window_id":"{id}","open":true}}"#);
        let close = format!(r#"{{"window_id":"{id}","open":false}}"#);
        let args = format!(r#"{{"window_id":"{id}"}}"#);
        assert!(dispatch(&disabled, "file_transfer_window", Some(&open)).is_err());
        dispatch(&enabled, "file_transfer_window", Some(&open)).unwrap();
        assert!(dispatch(&disabled, "file_transfer_sessions", Some(&args)).is_ok());
        dispatch(&disabled, "file_transfer_window", Some(&close)).unwrap();
        assert!(dispatch(&disabled, "file_transfer_sessions", Some(&args)).is_err());
    }

    #[test]
    fn pin_locked_local_options_are_not_writable() {
        assert!(!is_writable_local_option_key("md-virtual-display"));
        assert!(is_writable_local_option_key("md-native-shell"));
    }

    struct MockBackend {
        my_id: String,
        app_version: String,
        online_status_num: Mutex<i32>,
        options: HashMap<String, String>,
        local_options: Mutex<HashMap<String, String>>,
        fixed_local_options: HashMap<String, String>,
        persist_error: Mutex<Option<String>>,
        recent_peers: Mutex<Vec<PeerSummary>>,
        fav_ids: Mutex<Vec<String>>,
        alias_calls: Mutex<Vec<(String, String)>>,
        fav_calls: Mutex<Vec<(String, bool)>>,
        remove_calls: Mutex<Vec<String>>,
    }

    impl Default for MockBackend {
        fn default() -> Self {
            Self {
                my_id: "123456789".to_owned(),
                app_version: "1.5.3+42".to_owned(),
                online_status_num: Mutex::new(0),
                options: HashMap::from([
                    ("custom-rendezvous-server".to_owned(), "hbbs.example.com".to_owned()),
                    ("key".to_owned(), "SUPER_SECRET_KEY".to_owned()),
                    ("md-relay-key".to_owned(), "RELAY_SECRET".to_owned()),
                    ("proxy-password".to_owned(), "PROXY_PASS".to_owned()),
                    ("api_token".to_owned(), "TOK_123".to_owned()),
                    ("rs_pk".to_owned(), "PK_DATA".to_owned()),
                ]),
                local_options: Mutex::new(HashMap::from([
                    ("lang".to_owned(), "zh-cn".to_owned()),
                    ("md-native-shell".to_owned(), "Y".to_owned()),
                    ("auth-secret".to_owned(), "TOP_SECRET".to_owned()),
                ])),
                fixed_local_options: HashMap::new(),
                persist_error: Mutex::new(None),
                recent_peers: Mutex::new(vec![
                    PeerSummary {
                        id: "111222333".to_owned(),
                        alias: "Office Mac".to_owned(),
                        platform: "Mac OS".to_owned(),
                        hostname: "office-mbp".to_owned(),
                        username: "alice".to_owned(),
                        favorite: true,
                        online: Some(true),
                    },
                    PeerSummary {
                        id: "444555666".to_owned(),
                        alias: String::new(),
                        platform: "Windows".to_owned(),
                        hostname: "lab-win".to_owned(),
                        username: "bob".to_owned(),
                        favorite: false,
                        online: None,
                    },
                ]),
                fav_ids: Mutex::new(vec!["111222333".to_owned()]),
                alias_calls: Mutex::new(Vec::new()),
                fav_calls: Mutex::new(Vec::new()),
                remove_calls: Mutex::new(Vec::new()),
            }
        }
    }

    impl BridgeBackend for MockBackend {
        fn my_id(&self) -> Result<String, String> {
            Ok(self.my_id.clone())
        }

        fn get_option(&self, key: &str) -> String {
            self.options.get(key).cloned().unwrap_or_default()
        }

        fn get_local_option(&self, key: &str) -> String {
            if let Some(fixed) = self.fixed_local_options.get(key) {
                return fixed.clone();
            }
            let v = self
                .local_options
                .lock()
                .unwrap()
                .get(key)
                .cloned()
                .unwrap_or_default();
            if key == "lang" && (v == "pt" || v == "br") {
                return "pt-br".to_owned();
            }
            v
        }

        fn set_local_option(&self, key: &str, value: &str) -> Result<(), String> {
            if let Some(err) = self.persist_error.lock().unwrap().as_ref() {
                return Err(err.clone());
            }
            // Simulates a fixed/overridden option silently ignored by the config layer.
            if self.fixed_local_options.contains_key(key) {
                return Ok(());
            }
            let mut map = self.local_options.lock().unwrap();
            if value.is_empty() {
                map.remove(key);
            } else {
                map.insert(key.to_owned(), value.to_owned());
            }
            Ok(())
        }

        fn peers(&self) -> PeersSnapshot {
            let fav_ids = self.fav_ids.lock().unwrap().clone();
            let fav_set: HashSet<&str> = fav_ids.iter().map(String::as_str).collect();
            let recent: Vec<PeerSummary> = self
                .recent_peers
                .lock()
                .unwrap()
                .iter()
                .cloned()
                .map(|mut p| {
                    p.favorite = fav_set.contains(p.id.as_str());
                    p
                })
                .collect();
            let by_id: HashMap<&str, &PeerSummary> =
                recent.iter().map(|p| (p.id.as_str(), p)).collect();
            let mut seen = HashSet::new();
            let mut favorites = Vec::new();
            for fav_id in &fav_ids {
                if !seen.insert(fav_id.as_str()) {
                    continue;
                }
                if let Some(summary) = by_id.get(fav_id.as_str()) {
                    favorites.push((*summary).clone());
                }
            }
            PeersSnapshot { recent, favorites }
        }

        fn set_alias(&self, id: &str, alias: &str) -> Result<(), String> {
            if let Some(err) = self.persist_error.lock().unwrap().as_ref() {
                return Err(err.clone());
            }
            let mut recent = self.recent_peers.lock().unwrap();
            let Some(peer) = recent
                .iter_mut()
                .find(|p| p.id == id && !p.platform.is_empty())
            else {
                return Err("peer has no local config".to_owned());
            };
            self.alias_calls
                .lock()
                .unwrap()
                .push((id.to_owned(), alias.to_owned()));
            peer.alias = alias.to_owned();
            Ok(())
        }

        fn set_favorite(&self, id: &str, favorite: bool) -> Result<(), String> {
            if let Some(err) = self.persist_error.lock().unwrap().as_ref() {
                return Err(err.clone());
            }
            self.fav_calls
                .lock()
                .unwrap()
                .push((id.to_owned(), favorite));
            let mut favs = self.fav_ids.lock().unwrap();
            update_favorites_list(&mut favs, id, favorite);
            Ok(())
        }

        fn remove_peer(&self, id: &str) -> Result<(), String> {
            if let Some(err) = self.persist_error.lock().unwrap().as_ref() {
                return Err(err.clone());
            }
            self.remove_calls.lock().unwrap().push(id.to_owned());
            self.recent_peers.lock().unwrap().retain(|p| p.id != id);
            Ok(())
        }

        fn app_version(&self) -> String {
            self.app_version.clone()
        }

        fn online_state(&self) -> OnlineState {
            OnlineState::from_status_num(*self.online_status_num.lock().unwrap())
        }
    }

    struct PanickingBackend;

    impl BridgeBackend for PanickingBackend {
        fn my_id(&self) -> Result<String, String> {
            panic!("simulated backend panic");
        }
        fn get_option(&self, _key: &str) -> String {
            String::new()
        }
        fn get_local_option(&self, _key: &str) -> String {
            String::new()
        }
        fn set_local_option(&self, _key: &str, _value: &str) -> Result<(), String> {
            Ok(())
        }
        fn peers(&self) -> PeersSnapshot {
            PeersSnapshot {
                recent: vec![],
                favorites: vec![],
            }
        }
        fn set_alias(&self, _id: &str, _alias: &str) -> Result<(), String> {
            Ok(())
        }
        fn set_favorite(&self, _id: &str, _favorite: bool) -> Result<(), String> {
            Ok(())
        }
        fn remove_peer(&self, _id: &str) -> Result<(), String> {
            Ok(())
        }
        fn app_version(&self) -> String {
            String::new()
        }
    }

    fn call_ffi(backend: &dyn BridgeBackend, method: &str, args_json: Option<&str>) -> Value {
        let c_method = CString::new(method).unwrap();
        let c_args = args_json.map(|s| CString::new(s).unwrap());
        let args_ptr = c_args.as_ref().map_or(ptr::null(), |s| s.as_ptr());
        let raw = md_bridge_call_with_backend(backend, c_method.as_ptr(), args_ptr);
        assert!(!raw.is_null());
        let text = unsafe { CStr::from_ptr(raw) }.to_str().unwrap().to_owned();
        md_bridge_free(raw);
        serde_json::from_str(&text).unwrap()
    }

    #[test]
    fn version_and_basic_queries() {
        assert_eq!(md_bridge_version(), MD_BRIDGE_ABI_VERSION);
        let backend = MockBackend::default();

        assert_eq!(call_ffi(&backend, "my_id", None), json!({ "ok": "123456789" }));
        assert_eq!(
            call_ffi(&backend, "app_version", Some("{}")),
            json!({ "ok": "1.5.3+42" })
        );
        assert_eq!(
            call_ffi(
                &backend,
                "get_option",
                Some(r#"{"key":"custom-rendezvous-server"}"#)
            ),
            json!({ "ok": "hbbs.example.com" })
        );
        assert_eq!(
            call_ffi(&backend, "get_local_option", Some(r#"{"key":"lang"}"#)),
            json!({ "ok": "zh-cn" })
        );

        let peers = call_ffi(&backend, "peers", Some(""));
        assert_eq!(
            peers,
            json!({
                "ok": {
                    "recent": [
                        {
                            "id": "111222333",
                            "alias": "Office Mac",
                            "platform": "Mac OS",
                            "hostname": "office-mbp",
                            "username": "alice",
                            "favorite": true,
                            "online": true
                        },
                        {
                            "id": "444555666",
                            "alias": "",
                            "platform": "Windows",
                            "hostname": "lab-win",
                            "username": "bob",
                            "favorite": false
                        }
                    ],
                    "favorites": [
                        {
                            "id": "111222333",
                            "alias": "Office Mac",
                            "platform": "Mac OS",
                            "hostname": "office-mbp",
                            "username": "alice",
                            "favorite": true,
                            "online": true
                        }
                    ]
                }
            })
        );
    }

    #[test]
    fn secret_keys_are_blocked_for_reads_and_writes() {
        let backend = MockBackend::default();
        let forbidden = [
            "password",
            "proxy-password",
            "PASSWORD",
            "temp_passwd",
            "api_token",
            "access-Token",
            "key",
            "md-relay-key",
            "client_secret",
            "rs_pk",
            "PK",
            "auth-secret",
            "salt",
            "2fa",
            "totp_seed",
        ];

        for key in forbidden {
            let get_opt = call_ffi(
                &backend,
                "get_option",
                Some(&json!({ "key": key }).to_string()),
            );
            assert!(get_opt.get("error").is_some(), "get_option allowed {key}");
            assert!(get_opt.get("ok").is_none());

            let get_local = call_ffi(
                &backend,
                "get_local_option",
                Some(&json!({ "key": key }).to_string()),
            );
            assert!(
                get_local.get("error").is_some(),
                "get_local_option allowed {key}"
            );

            let set_local = call_ffi(
                &backend,
                "set_local_option",
                Some(&json!({ "key": key, "value": "x" }).to_string()),
            );
            assert!(
                set_local.get("error").is_some(),
                "set_local_option allowed {key}"
            );
        }
    }

    #[test]
    fn set_local_option_enforces_allow_list_and_prefix() {
        let backend = MockBackend::default();

        // Allowed: md-* non-secret key
        assert_eq!(
            call_ffi(
                &backend,
                "set_local_option",
                Some(r#"{"key":"md-sidebar-width","value":"240"}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            call_ffi(
                &backend,
                "get_local_option",
                Some(r#"{"key":"md-sidebar-width"}"#)
            ),
            json!({ "ok": "240" })
        );

        // Allowed: explicit UI allow-list key + clearing with empty value
        assert_eq!(
            call_ffi(
                &backend,
                "set_local_option",
                Some(r#"{"key":"peer-sorting","value":"name"}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            call_ffi(&backend, "get_local_option", Some(r#"{"key":"peer-sorting"}"#)),
            json!({ "ok": "name" })
        );
        assert_eq!(
            call_ffi(
                &backend,
                "set_local_option",
                Some(r#"{"key":"peer-sorting","value":""}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            call_ffi(&backend, "get_local_option", Some(r#"{"key":"peer-sorting"}"#)),
            json!({ "ok": "" })
        );

        // Rejected: non-allowlisted local options, bare "md-", secret md-*, invalid keys
        for denied in [
            "md-",
            "md-relay-key",
            "md-auth-token",
            "enable-udp-punch",
            "video-save-directory",
            "use-texture-render",
            "allow-remote-cm-modification",
            "",
            "md-bad key",
            "md-bad\nkey",
        ] {
            let res = call_ffi(
                &backend,
                "set_local_option",
                Some(&json!({ "key": denied, "value": "1" }).to_string()),
            );
            assert!(
                res.get("error").is_some(),
                "set_local_option unexpectedly allowed {denied:?}"
            );
        }
    }

    #[test]
    fn ffi_handles_null_invalid_utf8_bad_json_unknown_method_and_panics() {
        let backend = MockBackend::default();

        // Null method pointer
        let raw = md_bridge_call_with_backend(&backend, ptr::null(), ptr::null());
        let val: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw) }.to_str().unwrap()).unwrap();
        md_bridge_free(raw);
        assert!(val.get("error").is_some());

        // Null pointer passed to free is a safe no-op
        md_bridge_free(ptr::null_mut());

        // Invalid UTF-8 in method
        let bad_utf8: [u8; 3] = [0xff, 0xfe, 0x00];
        let raw = md_bridge_call_with_backend(
            &backend,
            bad_utf8.as_ptr() as *const c_char,
            ptr::null(),
        );
        let val: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw) }.to_str().unwrap()).unwrap();
        md_bridge_free(raw);
        assert!(val.get("error").is_some());

        // Invalid UTF-8 in args_json
        let c_method = CString::new("my_id").unwrap();
        let raw = md_bridge_call_with_backend(
            &backend,
            c_method.as_ptr(),
            bad_utf8.as_ptr() as *const c_char,
        );
        let val: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw) }.to_str().unwrap()).unwrap();
        md_bridge_free(raw);
        assert!(val.get("error").is_some());

        // Bad JSON, non-object JSON, missing fields, wrong field type, unknown method
        assert!(call_ffi(&backend, "my_id", Some("{broken")).get("error").is_some());
        assert!(call_ffi(&backend, "my_id", Some("[1,2]")).get("error").is_some());
        assert!(call_ffi(&backend, "get_option", Some("{}")).get("error").is_some());
        assert!(call_ffi(&backend, "get_option", Some(r#"{"key":123}"#)).get("error").is_some());
        assert!(
            call_ffi(&backend, "set_local_option", Some(r#"{"key":"lang"}"#))
                .get("error")
                .is_some()
        );
        assert!(call_ffi(&backend, "connect", Some(r#"{"id":"123"}"#)).get("error").is_some());

        // Backend panic is caught at the FFI boundary
        let panic_res = call_ffi(&PanickingBackend, "my_id", None);
        assert_eq!(panic_res, json!({ "error": "internal panic" }));
    }

    #[test]
    fn event_callback_delivers_json_and_can_be_cleared() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();

        extern "C" fn record_event(event_json: *const c_char, ctx: *mut c_void) {
            if event_json.is_null() || ctx.is_null() {
                return;
            }
            let text = unsafe { CStr::from_ptr(event_json) }
                .to_str()
                .unwrap()
                .to_owned();
            let sink = unsafe { &*(ctx as *const Mutex<Vec<Value>>) };
            sink.lock()
                .unwrap()
                .push(serde_json::from_str(&text).unwrap());
        }

        let sink: Box<Mutex<Vec<Value>>> = Box::new(Mutex::new(Vec::new()));
        let ctx = (&*sink as *const Mutex<Vec<Value>>) as *mut c_void;

        md_bridge_set_callback(Some(record_event), ctx);
        emit_peers_changed();
        emit_online_state(1);
        emit_online_state(-1);
        md_bridge_set_callback(None, ptr::null_mut());
        emit_peers_changed();

        let received = sink.lock().unwrap().clone();
        assert_eq!(
            received,
            vec![
                json!({ "type": "peers_changed" }),
                json!({ "type": "online_state", "status_num": 1, "online": true }),
                json!({ "type": "online_state", "status_num": -1, "online": false }),
            ]
        );
    }

    #[test]
    fn unregister_waits_for_in_flight_callback_before_returning() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();

        struct BlockingCtx {
            entered_tx: Mutex<Option<mpsc::Sender<()>>>,
            release_rx: Mutex<Option<mpsc::Receiver<()>>>,
            completed: AtomicUsize,
        }

        extern "C" fn blocking_cb(_event_json: *const c_char, raw_ctx: *mut c_void) {
            let ctx = unsafe { &*(raw_ctx as *const BlockingCtx) };
            if let Some(tx) = ctx.entered_tx.lock().unwrap().take() {
                let _ = tx.send(());
            }
            if let Some(rx) = ctx.release_rx.lock().unwrap().take() {
                let _ = rx.recv();
            }
            ctx.completed.fetch_add(1, Ordering::SeqCst);
        }

        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let boxed = Box::new(BlockingCtx {
            entered_tx: Mutex::new(Some(entered_tx)),
            release_rx: Mutex::new(Some(release_rx)),
            completed: AtomicUsize::new(0),
        });
        let raw_ctx = Box::into_raw(boxed);

        md_bridge_set_callback(Some(blocking_cb), raw_ctx as *mut c_void);

        let emitter = thread::spawn(|| {
            emit_peers_changed();
        });
        entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("callback did not enter");

        let unregister_finished = Arc::new(AtomicBool::new(false));
        let unregister_flag = Arc::clone(&unregister_finished);
        let (unreg_done_tx, unreg_done_rx) = mpsc::channel();
        let unregistrator = thread::spawn(move || {
            md_bridge_set_callback(None, ptr::null_mut());
            unregister_flag.store(true, Ordering::SeqCst);
            let _ = unreg_done_tx.send(());
        });

        // Unregister must remain blocked while the in-flight callback has not returned.
        assert!(
            unreg_done_rx
                .recv_timeout(Duration::from_millis(50))
                .is_err(),
            "md_bridge_set_callback returned before in-flight delivery finished"
        );
        assert!(!unregister_finished.load(Ordering::SeqCst));

        // Release the in-flight callback; unregister must now complete cleanly.
        release_tx.send(()).unwrap();
        unreg_done_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("md_bridge_set_callback did not unblock after delivery finished");
        emitter.join().unwrap();
        unregistrator.join().unwrap();

        // Safe to reclaim ctx now that unregister returned quiescently.
        let owned = unsafe { Box::from_raw(raw_ctx) };
        assert_eq!(owned.completed.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn reentrant_set_callback_from_inside_callback_does_not_deadlock() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();

        extern "C" fn self_clearing_cb(_event_json: *const c_char, raw_ctx: *mut c_void) {
            let calls = unsafe { &*(raw_ctx as *const AtomicUsize) };
            calls.fetch_add(1, Ordering::SeqCst);
            md_bridge_set_callback(None, ptr::null_mut());
        }

        let calls = Box::new(AtomicUsize::new(0));
        let raw_ctx = (&*calls as *const AtomicUsize) as *mut c_void;

        md_bridge_set_callback(Some(self_clearing_cb), raw_ctx);
        emit_peers_changed();
        emit_peers_changed();
        // Follow-up quiescent clear outside callback ensures clean state.
        md_bridge_set_callback(None, ptr::null_mut());

        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn bridge_worker_handles_nested_tokio_runtime_and_timeout() {
        struct WorkerTestBackend {
            worker: BridgeWorker,
            timeout: Duration,
            block_rx: Mutex<Option<mpsc::Receiver<()>>>,
        }

        impl BridgeBackend for WorkerTestBackend {
            fn my_id(&self) -> Result<String, String> {
                let maybe_rx = self.block_rx.lock().unwrap().take();
                self.worker.run(self.timeout, move || {
                    if let Some(rx) = maybe_rx {
                        let _ = rx.recv();
                        return "late".to_owned();
                    }
                    // Mirrors `ipc::get_config`'s `#[tokio::main(flavor = "current_thread")]`.
                    let inner_rt = hbb_common::tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .unwrap();
                    inner_rt.block_on(async { "123456789".to_owned() })
                })
            }

            fn get_option(&self, _key: &str) -> String {
                String::new()
            }
            fn get_local_option(&self, _key: &str) -> String {
                String::new()
            }
            fn set_local_option(&self, _key: &str, _value: &str) -> Result<(), String> {
                Ok(())
            }
            fn peers(&self) -> PeersSnapshot {
                PeersSnapshot {
                    recent: vec![],
                    favorites: vec![],
                }
            }
            fn set_alias(&self, _id: &str, _alias: &str) -> Result<(), String> {
                Ok(())
            }
            fn set_favorite(&self, _id: &str, _favorite: bool) -> Result<(), String> {
                Ok(())
            }
            fn remove_peer(&self, _id: &str) -> Result<(), String> {
                Ok(())
            }
            fn app_version(&self) -> String {
                String::new()
            }
        }

        let worker = BridgeWorker::spawn("md-bridge-test-worker").unwrap();
        let backend = WorkerTestBackend {
            worker,
            timeout: Duration::from_secs(2),
            block_rx: Mutex::new(None),
        };

        // Call from inside an active Tokio runtime: without the dedicated worker
        // thread, building the inner runtime would panic (and abort in release).
        let outer_rt = hbb_common::tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let res = outer_rt.block_on(async { call_ffi(&backend, "my_id", None) });
        assert_eq!(res, json!({ "ok": "123456789" }));

        // Verify timeout returns {"error": ...} promptly and worker recovers.
        let (release_tx, release_rx) = mpsc::channel();
        let timeout_backend = WorkerTestBackend {
            worker: backend.worker.clone(),
            timeout: Duration::from_millis(50),
            block_rx: Mutex::new(Some(release_rx)),
        };
        let timeout_res = call_ffi(&timeout_backend, "my_id", None);
        let err_msg = timeout_res
            .get("error")
            .and_then(Value::as_str)
            .expect("expected timeout error");
        assert!(err_msg.contains("timed out"), "unexpected error: {err_msg}");

        release_tx.send(()).unwrap();
        assert_eq!(call_ffi(&backend, "my_id", None), json!({ "ok": "123456789" }));
    }

    #[test]
    fn set_local_option_errors_when_ignored_or_persist_fails() {
        let mut backend = MockBackend::default();
        backend
            .fixed_local_options
            .insert("theme".to_owned(), "dark".to_owned());

        // Ignored write (fixed/overridden option): stored value stays "dark".
        let fixed_res = call_ffi(
            &backend,
            "set_local_option",
            Some(r#"{"key":"theme","value":"light"}"#),
        );
        assert!(
            fixed_res.get("error").is_some(),
            "expected error when fixed option ignores write, got {fixed_res}"
        );
        assert!(fixed_res.get("ok").is_none());

        // Persistence failure from backend is surfaced as {"error": ...}.
        *backend.persist_error.lock().unwrap() = Some("failed to persist: permission denied".to_owned());
        let persist_res = call_ffi(
            &backend,
            "set_local_option",
            Some(r#"{"key":"md-sidebar-width","value":"240"}"#),
        );
        assert_eq!(
            persist_res,
            json!({ "error": "failed to persist: permission denied" })
        );
        *backend.persist_error.lock().unwrap() = None;

        // Legacy Portuguese lang code normalizes to "pt-br" on read-back and succeeds.
        assert_eq!(
            call_ffi(
                &backend,
                "set_local_option",
                Some(r#"{"key":"lang","value":"pt"}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            call_ffi(&backend, "get_local_option", Some(r#"{"key":"lang"}"#)),
            json!({ "ok": "pt-br" })
        );
    }

    extern "C" fn collect_test_event(event_json: *const c_char, ctx: *mut c_void) {
        if event_json.is_null() || ctx.is_null() {
            return;
        }
        let text = unsafe { CStr::from_ptr(event_json) }
            .to_str()
            .unwrap()
            .to_owned();
        let sink = unsafe { &*(ctx as *const Mutex<Vec<Value>>) };
        sink.lock()
            .unwrap()
            .push(serde_json::from_str(&text).unwrap());
    }

    #[test]
    fn peer_write_methods_validate_peer_id_and_reject_bad_inputs() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();
        let backend = MockBackend::default();
        let events: Box<Mutex<Vec<Value>>> = Box::new(Mutex::new(Vec::new()));
        let ctx = (&*events as *const Mutex<Vec<Value>>) as *mut c_void;
        md_bridge_set_callback(Some(collect_test_event), ctx);

        for valid in [
            "123456789",
            "m\u{00FC}nchen-pc",
            "192.168.1.10:21118",
            "9123456234@public",
        ] {
            assert!(is_valid_peer_id(valid), "valid peer id rejected: {valid:?}");
        }

        let too_long = "a".repeat(254);
        let invalid_ids = [
            "",
            ".",
            "..",
            "peer id",
            " 123456789",
            "peer\nid",
            "peer/id",
            "peer\\id",
            "peer?id",
            "peer*id",
            "peer\"id",
            too_long.as_str(),
        ];

        for bad_id in invalid_ids {
            let alias_res = call_ffi(
                &backend,
                "set_alias",
                Some(&json!({ "id": bad_id, "alias": "Valid" }).to_string()),
            );
            assert!(alias_res.get("error").is_some(), "set_alias accepted {bad_id:?}");

            let fav_res = call_ffi(
                &backend,
                "set_favorite",
                Some(&json!({ "id": bad_id, "favorite": true }).to_string()),
            );
            assert!(fav_res.get("error").is_some(), "set_favorite accepted {bad_id:?}");

            let rm_res = call_ffi(
                &backend,
                "remove_peer",
                Some(&json!({ "id": bad_id }).to_string()),
            );
            assert!(rm_res.get("error").is_some(), "remove_peer accepted {bad_id:?}");
        }

        // Wrong argument shapes are rejected before hitting the backend.
        assert!(call_ffi(&backend, "set_alias", Some(r#"{"id":"111222333"}"#)).get("error").is_some());
        assert!(call_ffi(&backend, "set_favorite", Some(r#"{"id":"111222333","favorite":"yes"}"#)).get("error").is_some());
        assert!(call_ffi(&backend, "remove_peer", Some(r#"{}"#)).get("error").is_some());

        md_bridge_set_callback(None, ptr::null_mut());

        assert!(backend.alias_calls.lock().unwrap().is_empty());
        assert!(backend.fav_calls.lock().unwrap().is_empty());
        assert!(backend.remove_calls.lock().unwrap().is_empty());
        assert!(events.lock().unwrap().is_empty());
    }

    #[test]
    fn set_alias_trims_enforces_length_cap_and_emits_event() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();
        let backend = MockBackend::default();
        let events: Box<Mutex<Vec<Value>>> = Box::new(Mutex::new(Vec::new()));
        let ctx = (&*events as *const Mutex<Vec<Value>>) as *mut c_void;
        md_bridge_set_callback(Some(collect_test_event), ctx);

        assert_eq!(
            call_ffi(
                &backend,
                "set_alias",
                Some(r#"{"id":"444555666","alias":"  Lab Windows  "}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            backend.alias_calls.lock().unwrap().as_slice(),
            &[("444555666".to_owned(), "Lab Windows".to_owned())]
        );

        // Exact 64-char UTF-8 alias succeeds (whitespace around it is trimmed first).
        let exact_max = "名".repeat(MAX_PEER_ALIAS_CHARS);
        let padded_max = format!("  {exact_max}  ");
        assert_eq!(
            call_ffi(
                &backend,
                "set_alias",
                Some(&json!({ "id": "444555666", "alias": padded_max }).to_string())
            ),
            json!({ "ok": true })
        );

        // Whitespace-only clears alias to empty string.
        assert_eq!(
            call_ffi(
                &backend,
                "set_alias",
                Some(r#"{"id":"444555666","alias":"   "}"#)
            ),
            json!({ "ok": true })
        );

        // Over length cap or containing control characters is rejected with no backend write.
        let calls_before = backend.alias_calls.lock().unwrap().len();
        let events_before = events.lock().unwrap().len();
        let too_long = "名".repeat(MAX_PEER_ALIAS_CHARS + 1);
        assert!(call_ffi(
            &backend,
            "set_alias",
            Some(&json!({ "id": "444555666", "alias": too_long }).to_string())
        )
        .get("error")
        .is_some());
        assert!(call_ffi(
            &backend,
            "set_alias",
            Some(&json!({ "id": "444555666", "alias": "bad\nline" }).to_string())
        )
        .get("error")
        .is_some());
        assert_eq!(backend.alias_calls.lock().unwrap().len(), calls_before);
        assert_eq!(events.lock().unwrap().len(), events_before);

        md_bridge_set_callback(None, ptr::null_mut());

        assert_eq!(
            *events.lock().unwrap(),
            vec![
                json!({ "type": "peers_changed" }),
                json!({ "type": "peers_changed" }),
                json!({ "type": "peers_changed" }),
            ]
        );
    }

    #[test]
    fn set_favorite_preserves_order_and_emits_event() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();
        let backend = MockBackend::default();
        let events: Box<Mutex<Vec<Value>>> = Box::new(Mutex::new(Vec::new()));
        let ctx = (&*events as *const Mutex<Vec<Value>>) as *mut c_void;
        md_bridge_set_callback(Some(collect_test_event), ctx);

        // Add second favorite -> appended, preserving existing order.
        assert_eq!(
            call_ffi(
                &backend,
                "set_favorite",
                Some(r#"{"id":"444555666","favorite":true}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            backend.fav_ids.lock().unwrap().as_slice(),
            &["111222333".to_owned(), "444555666".to_owned()]
        );

        // Re-adding existing favorite keeps order unchanged.
        assert_eq!(
            call_ffi(
                &backend,
                "set_favorite",
                Some(r#"{"id":"111222333","favorite":true}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            backend.fav_ids.lock().unwrap().as_slice(),
            &["111222333".to_owned(), "444555666".to_owned()]
        );

        // Removing first favorite preserves remaining order and updates recent.favorite.
        assert_eq!(
            call_ffi(
                &backend,
                "set_favorite",
                Some(r#"{"id":"111222333","favorite":false}"#)
            ),
            json!({ "ok": true })
        );
        assert_eq!(
            backend.fav_ids.lock().unwrap().as_slice(),
            &["444555666".to_owned()]
        );

        let snapshot = call_ffi(&backend, "peers", None);
        let recent = snapshot["ok"]["recent"].as_array().unwrap();
        assert_eq!(recent[0]["id"], "111222333");
        assert_eq!(recent[0]["favorite"], false);
        assert_eq!(recent[1]["id"], "444555666");
        assert_eq!(recent[1]["favorite"], true);
        let favs = snapshot["ok"]["favorites"].as_array().unwrap();
        assert_eq!(favs.len(), 1);
        assert_eq!(favs[0]["id"], "444555666");
        assert_eq!(favs[0]["favorite"], true);

        md_bridge_set_callback(None, ptr::null_mut());
        assert_eq!(events.lock().unwrap().len(), 3);
    }

    #[test]
    fn remove_peer_only_removes_recent_and_emits_event() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();
        let backend = MockBackend::default();
        let events: Box<Mutex<Vec<Value>>> = Box::new(Mutex::new(Vec::new()));
        let ctx = (&*events as *const Mutex<Vec<Value>>) as *mut c_void;
        md_bridge_set_callback(Some(collect_test_event), ctx);

        assert_eq!(
            call_ffi(&backend, "remove_peer", Some(r#"{"id":"111222333"}"#)),
            json!({ "ok": true })
        );
        assert_eq!(
            backend.remove_calls.lock().unwrap().as_slice(),
            &["111222333".to_owned()]
        );
        // Must only remove from recent, not touch favorites or other stored data.
        assert_eq!(
            backend.fav_ids.lock().unwrap().as_slice(),
            &["111222333".to_owned()]
        );
        let snapshot = call_ffi(&backend, "peers", None);
        let recent = snapshot["ok"]["recent"].as_array().unwrap();
        assert_eq!(recent.len(), 1);
        assert_eq!(recent[0]["id"], "444555666");

        md_bridge_set_callback(None, ptr::null_mut());
        assert_eq!(
            *events.lock().unwrap(),
            vec![json!({ "type": "peers_changed" })]
        );
    }

    #[test]
    fn account_and_query_account_devices_dispatch() {
        let default_backend = MockBackend::default();
        assert!(call_ffi(&default_backend, "account", None)
            .get("error")
            .is_some());
        assert!(call_ffi(&default_backend, "query_account_devices", None)
            .get("error")
            .is_some());

        struct AccountMockBackend {
            inner: MockBackend,
            queries: AtomicUsize,
        }

        impl BridgeBackend for AccountMockBackend {
            fn my_id(&self) -> Result<String, String> {
                self.inner.my_id()
            }
            fn get_option(&self, key: &str) -> String {
                self.inner.get_option(key)
            }
            fn get_local_option(&self, key: &str) -> String {
                self.inner.get_local_option(key)
            }
            fn set_local_option(&self, key: &str, value: &str) -> Result<(), String> {
                self.inner.set_local_option(key, value)
            }
            fn peers(&self) -> PeersSnapshot {
                self.inner.peers()
            }
            fn set_alias(&self, id: &str, alias: &str) -> Result<(), String> {
                self.inner.set_alias(id, alias)
            }
            fn set_favorite(&self, id: &str, favorite: bool) -> Result<(), String> {
                self.inner.set_favorite(id, favorite)
            }
            fn remove_peer(&self, id: &str) -> Result<(), String> {
                self.inner.remove_peer(id)
            }
            fn account(&self) -> Result<crate::md_bridge_account::AccountState, String> {
                Ok(crate::md_bridge_account::AccountState {
                    logged_in: true,
                    username: "alice".to_owned(),
                    display_name: "Alice".to_owned(),
                })
            }
            fn query_account_devices(&self) -> Result<(), String> {
                self.queries.fetch_add(1, Ordering::SeqCst);
                Ok(())
            }
            fn app_version(&self) -> String {
                self.inner.app_version()
            }
        }

        let backend = AccountMockBackend {
            inner: MockBackend::default(),
            queries: AtomicUsize::new(0),
        };
        assert_eq!(
            call_ffi(&backend, "account", None),
            json!({
                "ok": {
                    "logged_in": true,
                    "username": "alice",
                    "display_name": "Alice"
                }
            })
        );
        assert_eq!(
            call_ffi(&backend, "query_account_devices", Some("{}")),
            json!({ "ok": true })
        );
        assert_eq!(backend.queries.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn peer_write_failures_return_error_and_do_not_emit_peers_changed() {
        let _serial = EVENT_TEST_GUARD.lock().unwrap();
        let backend = MockBackend::default();
        let events: Box<Mutex<Vec<Value>>> = Box::new(Mutex::new(Vec::new()));
        let ctx = (&*events as *const Mutex<Vec<Value>>) as *mut c_void;
        md_bridge_set_callback(Some(collect_test_event), ctx);

        // Renaming a LAN-only favorite (no recent peer config) returns an error and emits nothing.
        let lan_alias_res = call_ffi(
            &backend,
            "set_alias",
            Some(r#"{"id":"999888777","alias":"LAN Host"}"#),
        );
        assert_eq!(
            lan_alias_res,
            json!({ "error": "peer has no local config" })
        );

        // Persistence failures on all three peer writes return {"error": ...} and emit nothing.
        *backend.persist_error.lock().unwrap() = Some("disk write failed".to_owned());
        assert_eq!(
            call_ffi(
                &backend,
                "set_alias",
                Some(r#"{"id":"111222333","alias":"Renamed"}"#)
            ),
            json!({ "error": "disk write failed" })
        );
        assert_eq!(
            call_ffi(
                &backend,
                "set_favorite",
                Some(r#"{"id":"444555666","favorite":true}"#)
            ),
            json!({ "error": "disk write failed" })
        );
        assert_eq!(
            call_ffi(&backend, "remove_peer", Some(r#"{"id":"111222333"}"#)),
            json!({ "error": "disk write failed" })
        );

        md_bridge_set_callback(None, ptr::null_mut());
        assert!(events.lock().unwrap().is_empty());
    }

    #[test]
    fn online_state_reports_status_num_and_online_flag() {
        let backend = MockBackend::default();
        assert_eq!(
            call_ffi(&backend, "online_state", None),
            json!({ "ok": { "status_num": 0, "online": false } })
        );

        *backend.online_status_num.lock().unwrap() = 1;
        assert_eq!(
            call_ffi(&backend, "online_state", Some("{}")),
            json!({ "ok": { "status_num": 1, "online": true } })
        );

        *backend.online_status_num.lock().unwrap() = -1;
        assert_eq!(
            call_ffi(&backend, "online_state", None),
            json!({ "ok": { "status_num": -1, "online": false } })
        );

        // RuntimeBackend reads the same UI_STATUS value that check_connect_status_ publishes.
        let runtime_status = crate::ui_interface::get_connect_status().status_num;
        assert_eq!(
            RuntimeBackend.online_state(),
            OnlineState::from_status_num(runtime_status)
        );
    }

    struct TempDirGuard(std::path::PathBuf);

    impl TempDirGuard {
        fn new(prefix: &str) -> Self {
            static COUNTER: AtomicUsize = AtomicUsize::new(0);
            let dir = std::env::temp_dir().join(format!(
                "{prefix}-{}-{}",
                std::process::id(),
                COUNTER.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            use std::os::unix::fs::PermissionsExt;
            if let Ok(entries) = std::fs::read_dir(&self.0) {
                for entry in entries.flatten() {
                    let _ = std::fs::set_permissions(
                        entry.path(),
                        std::fs::Permissions::from_mode(0o700),
                    );
                }
            }
            let _ = std::fs::set_permissions(&self.0, std::fs::Permissions::from_mode(0o700));
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn peer_config_try_set_alias_and_try_remove_storage_paths() {
        use std::os::unix::fs::PermissionsExt;

        let temp = TempDirGuard::new("md-bridge-peer-storage");

        // Missing peer config (e.g. LAN-only favorite) must error and not create a file.
        let missing_path = temp.0.join("missing.toml");
        let err = PeerConfig::try_set_alias_at(missing_path.clone(), "LAN Box").unwrap_err();
        assert_eq!(err.to_string(), "peer has no local config");
        assert!(!missing_path.exists());

        // Peer config with empty platform (which batch_peers would purge) must also error.
        let empty_platform_path = temp.0.join("empty_platform.toml");
        let empty_cfg = PeerConfig::default();
        hbb_common::config::store_path(empty_platform_path.clone(), &empty_cfg).unwrap();
        let err = PeerConfig::try_set_alias_at(empty_platform_path, "Ghost").unwrap_err();
        assert_eq!(err.to_string(), "peer has no local config");

        // Valid peer config updates and clears alias while preserving stored secrets verbatim.
        let valid_path = temp.0.join("valid.toml");
        let mut peer_cfg = PeerConfig::default();
        peer_cfg.info.platform = "Mac OS".to_owned();
        peer_cfg.password = vec![1, 2, 3, 4];
        peer_cfg.trusted_device_v2 = "trust-blob".to_owned();
        peer_cfg
            .options
            .insert("os-password".to_owned(), "enc-secret".to_owned());
        hbb_common::config::store_path(valid_path.clone(), &peer_cfg).unwrap();

        PeerConfig::try_set_alias_at(valid_path.clone(), "Studio Mac").unwrap();
        let updated: PeerConfig = hbb_common::config::load_path(valid_path.clone());
        assert_eq!(
            updated.options.get("alias").map(String::as_str),
            Some("Studio Mac")
        );
        assert_eq!(updated.password, vec![1, 2, 3, 4]);
        assert_eq!(updated.trusted_device_v2, "trust-blob");
        assert_eq!(
            updated.options.get("os-password").map(String::as_str),
            Some("enc-secret")
        );

        PeerConfig::try_set_alias_at(valid_path.clone(), "").unwrap();
        let cleared: PeerConfig = hbb_common::config::load_path(valid_path.clone());
        assert!(!cleared.options.contains_key("alias"));

        // Read-only parent directory allows reading the config but fails persistence.
        std::fs::set_permissions(&temp.0, std::fs::Permissions::from_mode(0o500)).unwrap();
        assert!(PeerConfig::try_set_alias_at(valid_path.clone(), "Blocked").is_err());
        assert!(PeerConfig::try_remove_at(&valid_path).is_err());
        std::fs::set_permissions(&temp.0, std::fs::Permissions::from_mode(0o700)).unwrap();

        // try_remove_at deletes an existing file, is idempotent on missing, and errors on failure.
        PeerConfig::try_remove_at(&valid_path).unwrap();
        assert!(!valid_path.exists());
        PeerConfig::try_remove_at(&valid_path).unwrap();

        let unremovable = temp.0.join("not_a_file.toml");
        std::fs::create_dir(&unremovable).unwrap();
        assert!(PeerConfig::try_remove_at(&unremovable).is_err());
    }

    #[test]
    fn local_config_update_fav_is_atomic_and_preserves_cache_on_error() {
        use std::{os::unix::fs::PermissionsExt, sync::RwLock};

        let temp = TempDirGuard::new("md-bridge-fav-storage");
        let fav_path = temp.0.join("local.toml");
        let mut cache = LocalConfig::default();

        assert!(LocalConfig::update_fav_in_cache(&mut cache, fav_path.clone(), "111", true).unwrap());
        assert!(LocalConfig::update_fav_in_cache(&mut cache, fav_path.clone(), "222", true).unwrap());
        assert!(!LocalConfig::update_fav_in_cache(&mut cache, fav_path.clone(), "111", true).unwrap());
        assert_eq!(cache.fav, vec!["111", "222"]);

        // Read-only parent directory allows loading the file but fails store_path;
        // in-memory cache must stay untouched.
        std::fs::set_permissions(&temp.0, std::fs::Permissions::from_mode(0o500)).unwrap();
        assert!(
            LocalConfig::update_fav_in_cache(&mut cache, fav_path.clone(), "333", true).is_err()
        );
        assert_eq!(cache.fav, vec!["111", "222"]);
        std::fs::set_permissions(&temp.0, std::fs::Permissions::from_mode(0o700)).unwrap();

        // Removing preserves remaining order and updates disk + cache.
        assert!(LocalConfig::update_fav_in_cache(&mut cache, fav_path.clone(), "111", false).unwrap());
        assert_eq!(cache.fav, vec!["222"]);
        let on_disk: LocalConfig = hbb_common::config::load_path(fav_path.clone());
        assert_eq!(on_disk.fav, vec!["222"]);

        // Concurrent read-modify-write updates under a shared lock lose no favorites.
        let shared = Arc::new(RwLock::new(cache));
        let mut handles = Vec::new();
        for idx in 0..8 {
            let shared = Arc::clone(&shared);
            let path = fav_path.clone();
            handles.push(thread::spawn(move || {
                let mut guard = shared.write().unwrap();
                LocalConfig::update_fav_in_cache(&mut guard, path, &format!("peer-{idx}"), true)
                    .unwrap();
            }));
        }
        for handle in handles {
            handle.join().unwrap();
        }
        let final_disk: LocalConfig = hbb_common::config::load_path(fav_path);
        assert_eq!(final_disk.fav.len(), 9);
        assert_eq!(final_disk.fav[0], "222");
        for idx in 0..8 {
            assert!(final_disk.fav.contains(&format!("peer-{idx}")));
        }
        assert_eq!(shared.read().unwrap().fav, final_disk.fav);
    }
}
