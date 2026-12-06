//! C-ABI prototype bridge for a future native macOS (SwiftUI) main window.
//!
//! This module is compiled on macOS only (`#[cfg(target_os = "macos")]`) and is
//! intentionally not wired into any UI yet. It exposes a small, panic-safe JSON
//! RPC surface (`md_bridge_version`, `md_bridge_call`, `md_bridge_free`) and an
//! event callback registration hook (`md_bridge_set_callback`).
//!
//! Security boundary:
//! - Read/write option methods block any key containing sensitive substrings
//!   (`password`, `passwd`, `token`, `key`, `secret`, `pk`, `salt`, `2fa`,
//!   `totp`, case-insensitive).
//! - `set_local_option` additionally restricts writes to non-secret `md-*` keys
//!   plus an explicit UI-only allow-list so the shell cannot mutate transport,
//!   security-policy, filesystem-path, or rendering configuration.
//! - `peers` returns only `{id, alias, platform, online?}` and never includes
//!   password hashes or raw peer option maps.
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

use hbb_common::config::{LanPeers, PeerConfig};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    ffi::{CStr, CString},
    os::raw::{c_char, c_void},
    panic::{catch_unwind, AssertUnwindSafe},
    sync::{Mutex, OnceLock},
};

pub const MD_BRIDGE_ABI_VERSION: u32 = 1;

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

static EVENT_CALLBACK: OnceLock<Mutex<Option<EventSlot>>> = OnceLock::new();

fn event_callback_lock() -> &'static Mutex<Option<EventSlot>> {
    EVENT_CALLBACK.get_or_init(|| Mutex::new(None))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
struct PeerSummary {
    id: String,
    alias: String,
    platform: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    online: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
struct PeersSnapshot {
    recent: Vec<PeerSummary>,
    favorites: Vec<PeerSummary>,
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

trait BridgeBackend {
    fn my_id(&self) -> String;
    fn get_option(&self, key: &str) -> String;
    fn get_local_option(&self, key: &str) -> String;
    fn set_local_option(&self, key: &str, value: &str);
    fn peers(&self) -> PeersSnapshot;
    fn app_version(&self) -> String;
}

struct RuntimeBackend;

impl BridgeBackend for RuntimeBackend {
    fn my_id(&self) -> String {
        #[cfg(feature = "flutter")]
        {
            crate::ui_interface::get_id()
        }
        #[cfg(not(feature = "flutter"))]
        {
            crate::ipc::get_id()
        }
    }

    fn get_option(&self, key: &str) -> String {
        crate::ui_interface::get_option(key)
    }

    fn get_local_option(&self, key: &str) -> String {
        crate::ui_interface::get_local_option(key.to_owned())
    }

    fn set_local_option(&self, key: &str, value: &str) {
        crate::ui_interface::set_local_option(key.to_owned(), value.to_owned());
    }

    fn peers(&self) -> PeersSnapshot {
        let recent_raw = PeerConfig::peers(None);
        let mut by_id: HashMap<String, PeerSummary> = HashMap::with_capacity(recent_raw.len());
        let mut recent = Vec::with_capacity(recent_raw.len());
        for (id, _, peer) in recent_raw {
            let summary = PeerSummary {
                id: id.clone(),
                alias: peer.options.get("alias").cloned().unwrap_or_default(),
                platform: peer.info.platform,
                online: None,
            };
            by_id.entry(id).or_insert_with(|| summary.clone());
            recent.push(summary);
        }

        let fav_ids = crate::ui_interface::get_fav();
        let mut lan_by_id: Option<HashMap<String, String>> = None;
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
                    .map(|p| (p.id, p.platform))
                    .collect()
            });
            if let Some(platform) = lan.get(&fav_id) {
                favorites.push(PeerSummary {
                    id: fav_id,
                    alias: String::new(),
                    platform: platform.clone(),
                    online: None,
                });
            }
        }

        PeersSnapshot { recent, favorites }
    }

    fn app_version(&self) -> String {
        if crate::updater::cc::enabled() {
            crate::updater::cc::current_version().to_owned()
        } else {
            crate::ui_interface::get_version()
        }
    }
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
        "my_id" => Ok(Value::String(backend.my_id())),
        "app_version" => Ok(Value::String(backend.app_version())),
        "peers" => serde_json::to_value(backend.peers())
            .map_err(|err| format!("failed to serialize peers: {err}")),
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
            backend.set_local_option(&req.key, &req.value);
            Ok(Value::Bool(true))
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
        let mut guard = match event_callback_lock().lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        *guard = slot;
    }));
}

/// Emit a JSON event to the registered Swift callback, if any.
///
/// The mutex is released before invoking the C callback so a re-entrant call to
/// `md_bridge_set_callback` does not deadlock. The C string pointer passed to
/// the callback is valid only for the duration of the callback invocation.
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn emit_event(event: &Value) {
    let slot = {
        let guard = match event_callback_lock().lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        *guard
    };
    let Some(slot) = slot else {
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

#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn emit_peers_changed() {
    emit_event(&json!({ "type": "peers_changed" }));
}

#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn emit_online_state(status_num: i32) {
    emit_event(&json!({
        "type": "online_state",
        "status_num": status_num,
        "online": status_num == 1,
    }));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pin_locked_local_options_are_not_writable() {
        assert!(!is_writable_local_option_key("md-virtual-display"));
        assert!(is_writable_local_option_key("md-native-shell"));
    }
    use std::{ptr, sync::Mutex};

    struct MockBackend {
        my_id: String,
        app_version: String,
        options: HashMap<String, String>,
        local_options: Mutex<HashMap<String, String>>,
        peers: PeersSnapshot,
    }

    impl Default for MockBackend {
        fn default() -> Self {
            Self {
                my_id: "123456789".to_owned(),
                app_version: "1.5.3+42".to_owned(),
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
                peers: PeersSnapshot {
                    recent: vec![
                        PeerSummary {
                            id: "111222333".to_owned(),
                            alias: "Office Mac".to_owned(),
                            platform: "Mac OS".to_owned(),
                            online: Some(true),
                        },
                        PeerSummary {
                            id: "444555666".to_owned(),
                            alias: String::new(),
                            platform: "Windows".to_owned(),
                            online: None,
                        },
                    ],
                    favorites: vec![PeerSummary {
                        id: "111222333".to_owned(),
                        alias: "Office Mac".to_owned(),
                        platform: "Mac OS".to_owned(),
                        online: Some(true),
                    }],
                },
            }
        }
    }

    impl BridgeBackend for MockBackend {
        fn my_id(&self) -> String {
            self.my_id.clone()
        }

        fn get_option(&self, key: &str) -> String {
            self.options.get(key).cloned().unwrap_or_default()
        }

        fn get_local_option(&self, key: &str) -> String {
            self.local_options
                .lock()
                .unwrap()
                .get(key)
                .cloned()
                .unwrap_or_default()
        }

        fn set_local_option(&self, key: &str, value: &str) {
            let mut map = self.local_options.lock().unwrap();
            if value.is_empty() {
                map.remove(key);
            } else {
                map.insert(key.to_owned(), value.to_owned());
            }
        }

        fn peers(&self) -> PeersSnapshot {
            self.peers.clone()
        }

        fn app_version(&self) -> String {
            self.app_version.clone()
        }
    }

    struct PanickingBackend;

    impl BridgeBackend for PanickingBackend {
        fn my_id(&self) -> String {
            panic!("simulated backend panic");
        }
        fn get_option(&self, _key: &str) -> String {
            String::new()
        }
        fn get_local_option(&self, _key: &str) -> String {
            String::new()
        }
        fn set_local_option(&self, _key: &str, _value: &str) {}
        fn peers(&self) -> PeersSnapshot {
            PeersSnapshot {
                recent: vec![],
                favorites: vec![],
            }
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
                            "online": true
                        },
                        {
                            "id": "444555666",
                            "alias": "",
                            "platform": "Windows"
                        }
                    ],
                    "favorites": [
                        {
                            "id": "111222333",
                            "alias": "Office Mac",
                            "platform": "Mac OS",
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
        static TEST_GUARD: OnceLock<Mutex<()>> = OnceLock::new();
        let _serial = TEST_GUARD.get_or_init(|| Mutex::new(())).lock().unwrap();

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
}
