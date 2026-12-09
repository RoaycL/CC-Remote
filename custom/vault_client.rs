// MyDesk: the vault as the UIs see it (included into md_vault as `client`).
//
// One JSON command surface for every UI (Flutter, SwiftUI, WinUI):
// `call(method, args) -> Result<Value, String>`. Blocking (HTTP and Argon2id):
// call it off the UI thread and outside a Tokio runtime.
//
// The vault key, once a device has it, stays in the OS key store (macOS
// Keychain, Windows DPAPI) under the account it belongs to, so the vault stays
// unlocked across restarts until the user locks it, signs out or the vault is
// reset (the header's key_id no longer matches). Passphrases and the key never
// leave this module except sealed.

use super::{
    approval_code, approve, open_item, seal_item, unwrap, wrap, Header, JoinAnswer, JoinRequest,
    Joiner, VaultKey,
};
use hbb_common::{
    config::{Config, LocalConfig},
    log,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{collections::BTreeMap, sync::Mutex, time::Duration};

const PATH: &str = "/api/mydesk/vault";
const KEYSTORE_SERVICE: &str = "CC-Remote vault";

/// Signed-in account: API base, bearer token and the account name the
/// ciphertexts are bound to.
#[derive(Clone, PartialEq, Eq)]
struct Session {
    server: String,
    token: String,
    account: String,
}

impl Session {
    fn current() -> Option<Self> {
        let token = LocalConfig::get_option("access_token");
        if token.is_empty() {
            return None;
        }
        let server = crate::ui_interface::get_api_server().trim().trim_end_matches('/').to_owned();
        let url = reqwest::Url::parse(&server).ok()?;
        let host = url.host_str()?;
        let loopback = matches!(host, "localhost" | "127.0.0.1" | "[::1]");
        if host == "admin.rustdesk.com"
            || !url.username().is_empty()
            || url.query().is_some()
            || !(url.scheme() == "https" || url.scheme() == "http" && loopback)
        {
            return None;
        }
        let account = serde_json::from_str::<Value>(&LocalConfig::get_option("user_info"))
            .ok()?
            .get("name")?
            .as_str()?
            .trim()
            .to_owned();
        if account.is_empty() {
            return None;
        }
        Some(Self { server, token, account })
    }

    /// Where this account's key lives in the key store: one entry per server
    /// and account.
    fn keystore_name(&self) -> String {
        let digest = hbb_common::sodiumoxide::crypto::generichash::hash(
            format!("{}\n{}", self.server, self.account).as_bytes(),
            Some(16),
            None,
        )
        .expect("BLAKE2b with valid sizes");
        hbb_common::base64::Engine::encode(
            &hbb_common::base64::engine::general_purpose::URL_SAFE_NO_PAD,
            digest.as_ref(),
        )
    }
}

// ---- HTTP ----

struct Api {
    client: reqwest::blocking::Client,
    session: Session,
}

#[derive(Deserialize)]
struct Remote {
    header: Option<Header>,
    revision: i64,
    #[serde(default)]
    items: BTreeMap<String, RemoteItem>,
}

#[derive(Deserialize)]
struct RemoteItem {
    sealed: String,
}

#[derive(Deserialize)]
struct Pending {
    id: String,
    device_name: String,
    request: JoinRequest,
    expires_at: f64,
}

impl Api {
    fn new(session: Session) -> Result<Self, String> {
        let client = reqwest::blocking::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(20))
            .build()
            .map_err(|_| "network unavailable".to_owned())?;
        Ok(Self { client, session })
    }

    fn send(&self, method: reqwest::Method, path: &str, body: Option<Value>) -> Result<Value, String> {
        let url = format!("{}{PATH}{path}", self.session.server);
        let mut request = self
            .client
            .request(method, url)
            .bearer_auth(&self.session.token)
            .header(reqwest::header::ACCEPT, "application/json");
        if let Some(body) = body {
            request = request.json(&body);
        }
        let response = request.send().map_err(|err| {
            log::debug!("vault request failed: {}", err.without_url());
            "network".to_owned()
        })?;
        let status = response.status();
        let body: Value = response.json().unwrap_or(Value::Null);
        if status.is_success() {
            return Ok(body);
        }
        let code = body.get("error").and_then(Value::as_str).unwrap_or("").to_owned();
        Err(match status.as_u16() {
            401 | 403 => "signed_out".into(),
            409 if code == "revision_conflict" => "conflict".into(),
            409 if code == "no_vault" => "no_vault".into(),
            404 => "not_found".into(),
            429 => "rate_limited".into(),
            _ => format!("server:{}", status.as_u16()),
        })
    }

    fn get(&self) -> Result<Remote, String> {
        serde_json::from_value(self.send(reqwest::Method::GET, "", None)?)
            .map_err(|_| "bad_response".to_owned())
    }
}

// ---- Key store ----

#[cfg(target_os = "macos")]
mod keystore {
    use security_framework::passwords::*;
    pub fn save(name: &str, key: &[u8]) -> Result<(), String> {
        set_generic_password(super::KEYSTORE_SERVICE, name, key).map_err(|e| e.to_string())
    }
    pub fn load(name: &str) -> Option<Vec<u8>> {
        get_generic_password(super::KEYSTORE_SERVICE, name).ok()
    }
    pub fn delete(name: &str) {
        let _ = delete_generic_password(super::KEYSTORE_SERVICE, name);
    }
}

#[cfg(windows)]
mod keystore {
    //! DPAPI (current user) blobs in the app's config directory.
    use std::path::PathBuf;
    use winapi::um::wincrypt::DATA_BLOB;

    #[link(name = "crypt32")]
    extern "system" {
        fn CryptProtectData(
            input: *mut DATA_BLOB,
            description: *const u16,
            entropy: *mut DATA_BLOB,
            reserved: *mut std::ffi::c_void,
            prompt: *mut std::ffi::c_void,
            flags: u32,
            output: *mut DATA_BLOB,
        ) -> i32;
        fn CryptUnprotectData(
            input: *mut DATA_BLOB,
            description: *mut *mut u16,
            entropy: *mut DATA_BLOB,
            reserved: *mut std::ffi::c_void,
            prompt: *mut std::ffi::c_void,
            flags: u32,
            output: *mut DATA_BLOB,
        ) -> i32;
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn LocalFree(mem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    }
    const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;
    const ENTROPY: &[u8] = b"CC-Remote vault v1";

    fn path(name: &str) -> PathBuf {
        hbb_common::config::Config::path(format!("vault-{name}.dpapi"))
    }

    fn blob(data: &[u8]) -> DATA_BLOB {
        DATA_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as *mut u8 }
    }

    fn take(out: DATA_BLOB) -> Vec<u8> {
        let bytes = unsafe { std::slice::from_raw_parts(out.pbData, out.cbData as usize) }.to_vec();
        unsafe { LocalFree(out.pbData as *mut _) };
        bytes
    }

    pub fn save(name: &str, key: &[u8]) -> Result<(), String> {
        let mut input = blob(key);
        let mut entropy = blob(ENTROPY);
        let mut out = DATA_BLOB { cbData: 0, pbData: std::ptr::null_mut() };
        let ok = unsafe {
            CryptProtectData(&mut input, std::ptr::null(), &mut entropy, std::ptr::null_mut(),
                std::ptr::null_mut(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        if ok == 0 {
            return Err(std::io::Error::last_os_error().to_string());
        }
        let sealed = take(out);
        let path = path(name);
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        std::fs::write(&path, sealed).map_err(|e| e.to_string())
    }

    pub fn load(name: &str) -> Option<Vec<u8>> {
        let sealed = std::fs::read(path(name)).ok()?;
        let mut input = blob(&sealed);
        let mut entropy = blob(ENTROPY);
        let mut out = DATA_BLOB { cbData: 0, pbData: std::ptr::null_mut() };
        let ok = unsafe {
            CryptUnprotectData(&mut input, std::ptr::null_mut(), &mut entropy, std::ptr::null_mut(),
                std::ptr::null_mut(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        (ok != 0).then(|| take(out))
    }

    pub fn delete(name: &str) {
        let _ = std::fs::remove_file(path(name));
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
mod keystore {
    //! No OS key store wired here: the key lives for this run only.
    pub fn save(_: &str, _: &[u8]) -> Result<(), String> {
        Ok(())
    }
    pub fn load(_: &str) -> Option<Vec<u8>> {
        None
    }
    pub fn delete(_: &str) {}
}

// ---- State ----

struct Unlocked {
    session: Session,
    key: VaultKey,
}

struct Joining {
    session: Session,
    id: String,
    joiner: Joiner,
    code: String,
}

static UNLOCKED: Mutex<Option<Unlocked>> = Mutex::new(None);
static JOINING: Mutex<Option<Joining>> = Mutex::new(None);

/// The key for `session` (memory, else key store) when it still matches the
/// vault's header; drops a stale one.
fn key_for(session: &Session, header: &Header) -> Option<VaultKey> {
    let mut unlocked = UNLOCKED.lock().unwrap();
    if let Some(current) = unlocked.as_ref() {
        if current.session == *session && current.key.id() == header.key_id {
            return VaultKey::from_bytes(current.key.as_bytes()).ok();
        }
        *unlocked = None;
    }
    let name = session.keystore_name();
    let key = VaultKey::from_bytes(&keystore::load(&name)?).ok()?;
    if key.id() != header.key_id {
        keystore::delete(&name);
        return None;
    }
    *unlocked = Some(Unlocked { session: session.clone(), key: VaultKey::from_bytes(key.as_bytes()).ok()? });
    Some(key)
}

fn remember(session: &Session, key: &VaultKey) {
    if let Err(err) = keystore::save(&session.keystore_name(), key.as_bytes()) {
        log::warn!("Could not keep the vault key in the key store: {err}");
    }
    *UNLOCKED.lock().unwrap() = Some(Unlocked {
        session: session.clone(),
        key: VaultKey::from_bytes(key.as_bytes()).expect("32-byte key"),
    });
}

fn forget(session: &Session) {
    keystore::delete(&session.keystore_name());
    *UNLOCKED.lock().unwrap() = None;
}

#[derive(Deserialize)]
struct Passphrase {
    passphrase: String,
}

#[derive(Deserialize)]
struct Name {
    name: String,
}

#[derive(Deserialize)]
struct Id {
    id: String,
}

#[derive(Deserialize)]
struct Item {
    name: String,
    value: String,
}

fn args<T: for<'a> Deserialize<'a>>(value: Value) -> Result<T, String> {
    serde_json::from_value(value).map_err(|_| "invalid_args".to_owned())
}

fn item_name_ok(name: &str) -> bool {
    let mut chars = name.chars();
    matches!(chars.next(), Some(c) if c.is_ascii_lowercase() || c.is_ascii_digit())
        && name.len() <= 64
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "._-".contains(c))
}

/// The UIs' single entry point.
pub fn call(method: &str, args_value: Value) -> Result<Value, String> {
    let session = Session::current().ok_or_else(|| "signed_out".to_owned())?;
    let api = Api::new(session.clone())?;
    match method {
        // {state: none|locked|unlocked|joining, code?, items?: [names]}
        "status" => {
            let remote = api.get()?;
            let Some(header) = remote.header else {
                forget(&session);
                return Ok(json!({"state": "none"}));
            };
            if key_for(&session, &header).is_some() {
                return Ok(json!({"state": "unlocked", "items": remote.items.keys().collect::<Vec<_>>()}));
            }
            if let Some(joining) = JOINING.lock().unwrap().as_ref().filter(|j| j.session == session) {
                return Ok(json!({"state": "joining", "code": joining.code}));
            }
            Ok(json!({"state": "locked"}))
        }
        "create" => {
            let Passphrase { passphrase } = args(args_value)?;
            super::check_passphrase(&passphrase).map_err(|_| "passphrase_too_short".to_owned())?;
            if api.get()?.header.is_some() {
                return Err("exists".into());
            }
            let key = VaultKey::generate();
            let header = wrap(&session.account, &key, &passphrase).map_err(|e| e.to_string())?;
            api.send(reqwest::Method::PUT, "/header", Some(json!({"header": header, "expect_revision": 0})))?;
            remember(&session, &key);
            Ok(json!({"state": "unlocked"}))
        }
        "unlock" => {
            let Passphrase { passphrase } = args(args_value)?;
            let header = api.get()?.header.ok_or_else(|| "no_vault".to_owned())?;
            let key = unwrap(&session.account, &header, &passphrase)
                .map_err(|_| "wrong_passphrase".to_owned())?;
            remember(&session, &key);
            *JOINING.lock().unwrap() = None;
            Ok(json!({"state": "unlocked"}))
        }
        "lock" => {
            forget(&session);
            Ok(json!({"state": "locked"}))
        }
        "change_passphrase" => {
            let Passphrase { passphrase } = args(args_value)?;
            super::check_passphrase(&passphrase).map_err(|_| "passphrase_too_short".to_owned())?;
            let remote = api.get()?;
            let header = remote.header.ok_or_else(|| "no_vault".to_owned())?;
            let key = key_for(&session, &header).ok_or_else(|| "locked".to_owned())?;
            let next = wrap(&session.account, &key, &passphrase).map_err(|e| e.to_string())?;
            api.send(
                reqwest::Method::PUT,
                "/header",
                Some(json!({"header": next, "expect_revision": remote.revision})),
            )?;
            Ok(json!({"state": "unlocked"}))
        }
        // Forgotten passphrase: everything in the vault is gone for good.
        "reset" => {
            api.send(reqwest::Method::DELETE, "", Some(json!({"confirm": "reset"})))?;
            forget(&session);
            *JOINING.lock().unwrap() = None;
            Ok(json!({"state": "none"}))
        }
        "get_item" => {
            let Name { name } = args(args_value)?;
            let remote = api.get()?;
            let header = remote.header.ok_or_else(|| "no_vault".to_owned())?;
            let key = key_for(&session, &header).ok_or_else(|| "locked".to_owned())?;
            let Some(item) = remote.items.get(&name) else {
                return Ok(Value::Null);
            };
            let plain = open_item(&session.account, &key, &name, &item.sealed)
                .map_err(|_| "damaged".to_owned())?;
            Ok(Value::String(String::from_utf8(plain).map_err(|_| "damaged".to_owned())?))
        }
        "put_item" => {
            let Item { name, value } = args(args_value)?;
            if !item_name_ok(&name) || value.len() > 8 * 1024 {
                return Err("invalid_args".into());
            }
            let header = api.get()?.header.ok_or_else(|| "no_vault".to_owned())?;
            let key = key_for(&session, &header).ok_or_else(|| "locked".to_owned())?;
            let sealed = seal_item(&session.account, &key, &name, value.as_bytes());
            api.send(reqwest::Method::PUT, &format!("/items/{name}"), Some(json!({"sealed": sealed})))?;
            Ok(Value::Bool(true))
        }
        "delete_item" => {
            let Name { name } = args(args_value)?;
            if !item_name_ok(&name) {
                return Err("invalid_args".into());
            }
            api.send(reqwest::Method::DELETE, &format!("/items/{name}"), None)?;
            Ok(Value::Bool(true))
        }
        // This device asks an unlocked one for the key. Returns the code to
        // compare with the approving screen.
        "join_start" => {
            let joiner = Joiner::new();
            let code = approval_code(&session.account, &joiner.request).map_err(|e| e.to_string())?;
            let device_name = {
                let name = crate::common::hostname();
                name.chars().filter(|c| !c.is_control()).take(64).collect::<String>()
            };
            let reply = api.send(
                reqwest::Method::POST,
                "/requests",
                Some(json!({"device_id": Config::get_id(), "device_name": device_name, "request": joiner.request})),
            )?;
            let id = reply.get("id").and_then(Value::as_str).ok_or("bad_response")?.to_owned();
            *JOINING.lock().unwrap() = Some(Joining { session, id, joiner, code: code.clone() });
            Ok(json!({"state": "joining", "code": code}))
        }
        // {state: joining|unlocked|expired}
        "join_poll" => {
            let mut joining = JOINING.lock().unwrap();
            let Some(current) = joining.as_ref().filter(|j| j.session == session) else {
                return Ok(json!({"state": "expired"}));
            };
            let reply = match api.send(reqwest::Method::GET, &format!("/requests/{}", current.id), None) {
                Err(err) if err == "not_found" => {
                    *joining = None;
                    return Ok(json!({"state": "expired"}));
                }
                other => other?,
            };
            let answer = reply.get("answer").cloned().unwrap_or(Value::Null);
            if answer.is_null() {
                return Ok(json!({"state": "joining", "code": current.code}));
            }
            let answer: JoinAnswer = args(answer)?;
            let key = current.joiner.finish(&session.account, &answer).map_err(|_| "join_failed".to_owned())?;
            *joining = None;
            drop(joining);
            remember(&session, &key);
            Ok(json!({"state": "unlocked"}))
        }
        "join_cancel" => {
            if let Some(current) = JOINING.lock().unwrap().take() {
                let _ = api.send(reqwest::Method::DELETE, &format!("/requests/{}", current.id), None);
            }
            Ok(Value::Bool(true))
        }
        // Requests an unlocked device can approve: [{id, device_name, code, expires_at}]
        "pending" => {
            let reply = api.send(reqwest::Method::GET, "/requests", None)?;
            let rows: Vec<Pending> = args(reply.get("requests").cloned().unwrap_or(Value::Null))?;
            Ok(Value::Array(
                rows.into_iter()
                    .filter_map(|row| {
                        Some(json!({
                            "id": row.id,
                            "device_name": row.device_name,
                            "code": approval_code(&session.account, &row.request).ok()?,
                            "expires_at": row.expires_at,
                        }))
                    })
                    .collect(),
            ))
        }
        // Only after the user saw the same code on both screens.
        "approve" => {
            let Id { id } = args(args_value)?;
            let header = api.get()?.header.ok_or_else(|| "no_vault".to_owned())?;
            let key = key_for(&session, &header).ok_or_else(|| "locked".to_owned())?;
            let reply = api.send(reqwest::Method::GET, "/requests", None)?;
            let rows: Vec<Pending> = args(reply.get("requests").cloned().unwrap_or(Value::Null))?;
            let row = rows.into_iter().find(|row| row.id == id).ok_or_else(|| "not_found".to_owned())?;
            let answer = approve(&session.account, &key, &row.request).map_err(|e| e.to_string())?;
            api.send(reqwest::Method::PUT, &format!("/requests/{id}/answer"), Some(json!({"answer": answer})))?;
            Ok(Value::Bool(true))
        }
        "deny" => {
            let Id { id } = args(args_value)?;
            api.send(reqwest::Method::DELETE, &format!("/requests/{id}"), None)?;
            Ok(Value::Bool(true))
        }
        _ => Err(format!("unknown method: {method}")),
    }
}

/// Methods the UIs may call: everything but reading an item back, which only
/// Rust code that needs the secret does.
pub fn ui_call(method: &str, args: Value) -> Result<Value, String> {
    if method == "get_item" {
        return Err("forbidden".into());
    }
    call(method, args)
}

/// `ui_call` with JSON in and out: `{"ok": value}` or `{"error": code}`.
pub fn call_json(method: &str, args_json: &str) -> String {
    let args = if args_json.trim().is_empty() {
        Value::Null
    } else {
        match serde_json::from_str(args_json) {
            Ok(value) => value,
            Err(_) => return json!({"error": "invalid_args"}).to_string(),
        }
    };
    match ui_call(method, args) {
        Ok(value) => json!({"ok": value}).to_string(),
        Err(error) => json!({"error": error}).to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn item_names() {
        assert!(item_name_ok("tailscale"));
        assert!(item_name_ok("relay.key-1_x"));
        assert!(!item_name_ok("Tailscale"));
        assert!(!item_name_ok("-x"));
        assert!(!item_name_ok("a/b"));
        assert!(!item_name_ok(&"a".repeat(65)));
    }
}
