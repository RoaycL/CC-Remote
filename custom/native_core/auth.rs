use super::profile::{account_stamp, cached_name, Profile};
use crate::{
    common::md_profile_http::auth as http,
    hbbs_http::account::{NativeOidc, OidcSession},
    ui_interface::with_profile_api,
};
use base::config::keys::{
    OPTION_ACCESS_TOKEN, OPTION_HIDE_ACCOUNT_PASSWORD_LOGIN, OPTION_MD_NATIVE_CORE, OPTION_USER_INFO,
};
use hbb_common::{
    config::{self, Config, LocalConfig},
    tokio::{self, sync::mpsc},
};
use reqwest::header::{self, HeaderMap, HeaderValue};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const EVENT: &str = "md-native-auth";
const ACCESS_TOKEN: &str = "access_token";
const EMAIL_CHECK: &str = "email_check";
const TFA_CHECK: &str = "tfa_check";
const TOKEN_KEYS: [&str; 2] = [OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN];

static SENDER: OnceLock<mpsc::Sender<Job>> = OnceLock::new();
static FORM: Mutex<Form> = Mutex::new(Form {
    revision: 0,
    open: false,
    challenge: None,
    oidc: None,
});

struct Form {
    revision: u64,
    open: bool,
    challenge: Option<Challenge>,
    oidc: Option<u64>,
}

#[derive(Clone)]
struct Challenge {
    username: Option<String>,
    secret: Option<String>,
    two_factor: bool,
}

impl Form {
    fn matches(&self, revision: u64) -> bool {
        self.open && self.revision == revision
    }

    fn clear(&mut self) -> Option<u64> {
        self.challenge = None;
        self.oidc.take()
    }
}

#[derive(Clone)]
struct Scope {
    api: String,
    token: String,
    name: String,
}

impl Scope {
    fn read() -> Option<Self> {
        if config::is_disable_account() {
            return None;
        }
        with_profile_api(|api| {
            let [enabled, token, cache] =
                LocalConfig::option_values([OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN, OPTION_USER_INFO]);
            (enabled == "Y").then(|| Self {
                api,
                name: if token.is_empty() { String::new() } else { cached_name(&cache) },
                token,
            })
        })
    }

    fn stamp(&self) -> String {
        account_stamp(&self.api, &self.token, &self.name)
    }

    fn current(&self) -> bool {
        Self::read().is_some_and(|current| {
            current.api == self.api && current.token == self.token && current.name == self.name
        })
    }

    fn current_form(&self, revision: u64) -> bool {
        FORM.lock().unwrap().matches(revision) && self.current()
    }

    fn write(&self, updates: &[(&str, String)]) -> Result<(), Failure> {
        with_profile_api(|api| {
            if api != self.api || config::is_disable_account() {
                return Err(Failure::Stale);
            }
            let current = LocalConfig::option_values([OPTION_ACCESS_TOKEN, OPTION_USER_INFO]);
            if current[0] != self.token
                || (!self.token.is_empty() && cached_name(&current[1]) != self.name)
            {
                return Err(Failure::Stale);
            }
            match LocalConfig::update_options_if(TOKEN_KEYS, &["Y".to_owned(), self.token.clone()], updates) {
                Ok(true) => Ok(()),
                Ok(false) => Err(Failure::Stale),
                Err(_) => Err(Failure::Network),
            }
        })
    }
}

#[derive(Serialize)]
#[serde(tag = "result", rename_all = "camelCase")]
enum Failure {
    Stale,
    Network,
    BadResponse { status: u16 },
    Http { status: u16, message: String },
}

#[derive(Deserialize)]
struct Request {
    scope: String,
    #[serde(default)]
    form: u64,
    #[serde(flatten)]
    op: Operation,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Operation {
    Login { username: String, password: String },
    Verify { code: String },
    LoginOptions,
    OidcStart { provider: String },
    OidcPoll,
    Logout { server: Option<String> },
}

type Job = (u64, Request, Instant);
type Reply = Result<Value, Failure>;

pub(crate) fn start() {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        return;
    }
    let (sender, mut receiver) = mpsc::channel::<Job>(8);
    if SENDER.set(sender).is_ok() {
        tokio::spawn(async move {
            while let Some((id, request, queued)) = receiver.recv().await {
                let reply = if queued.elapsed() < Duration::from_secs(60) {
                    run(request).await
                } else {
                    Err(Failure::Network)
                };
                publish(id, reply);
            }
        });
    }
}

pub(crate) fn available() -> bool {
    SENDER.get().is_some() && LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y"
}

pub(crate) fn current_scope() -> String {
    Scope::read().map_or_else(String::new, |scope| scope.stamp())
}

pub(crate) fn open_form() -> String {
    if !available() || config::is_disable_account() {
        return String::new();
    }
    let (revision, oidc) = {
        let mut form = FORM.lock().unwrap();
        form.revision += 1;
        form.open = true;
        (form.revision, form.clear())
    };
    cancel_oidc(oidc);
    revision.to_string()
}

pub(crate) fn close_form(revision: u64) {
    let oidc = {
        let mut form = FORM.lock().unwrap();
        if !form.matches(revision) {
            return;
        }
        form.open = false;
        form.clear()
    };
    cancel_oidc(oidc);
}

fn cancel_oidc(attempt: Option<u64>) {
    if let Some(attempt) = attempt {
        OidcSession::cancel_native(attempt);
    }
}

pub(crate) fn cancel_form_oidc(revision: u64) {
    let oidc = {
        let mut form = FORM.lock().unwrap();
        if !form.matches(revision) {
            return;
        }
        form.oidc.take()
    };
    cancel_oidc(oidc);
}

pub(crate) fn submit(id: u64, raw: &str) {
    if available() && raw.len() <= 256 * 1024 {
        if let (Some(sender), Ok(request)) = (SENDER.get(), serde_json::from_str(raw)) {
            if sender.try_send((id, request, Instant::now())).is_ok() {
                return;
            }
        }
    }
    publish(id, Err(Failure::Network));
}

fn publish(id: u64, reply: Reply) {
    let reply = reply.unwrap_or_else(|failure| json!(failure));
    let cache_changed = reply.get("account").is_some();
    let event = json!({"name": EVENT, "requestId": id, "reply": reply});
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, event.to_string());
    if cache_changed {
        crate::flutter_ffi::notify_native_core_account_changed();
    }
}

async fn run(request: Request) -> Reply {
    let scope = Scope::read()
        .filter(|scope| scope.stamp() == request.scope)
        .ok_or(Failure::Stale)?;
    let revision = request.form;
    let result = match request.op {
        Operation::Logout { server } => return logout(scope, server).await,
        op if scope.current_form(revision) => match op {
            Operation::Login { username, password } => {
                if !password_login_allowed() || username.is_empty() || password.is_empty() {
                    return Err(Failure::Stale);
                }
                FORM.lock().unwrap().challenge = None;
                login(&scope, revision, credentials(username, password), true).await
            }
            Operation::Verify { code } => {
                let challenge = {
                    let form = FORM.lock().unwrap();
                    if !form.matches(revision) {
                        return Err(Failure::Stale);
                    }
                    form.challenge.clone().ok_or(Failure::Stale)?
                };
                login(&scope, revision, verification(challenge, code)?, false).await
            }
            Operation::LoginOptions => login_options(&scope, revision).await,
            Operation::OidcStart { provider } => start_oidc(&scope, revision, provider).await,
            Operation::OidcPoll => poll_oidc(&scope, revision).await,
            Operation::Logout { .. } => Err(Failure::Stale),
        },
        _ => Err(Failure::Stale),
    }?;
    if result.get("account").is_some() || scope.current_form(revision) {
        Ok(result)
    } else {
        Err(Failure::Stale)
    }
}

fn password_login_allowed() -> bool {
    config::get_builtin_option(OPTION_HIDE_ACCOUNT_PASSWORD_LOGIN) != "Y"
}

struct Identity {
    id: String,
    uuid: String,
}

async fn identity() -> Result<Identity, Failure> {
    let id = match crate::ipc::get_config_async("id", 1_000).await {
        Ok(Some(id)) if !id.is_empty() => Some(id),
        _ => None,
    };
    tokio::task::spawn_blocking(move || Identity {
        id: id.unwrap_or_else(Config::get_id),
        uuid: crate::ui_interface::get_uuid(),
    })
    .await
    .map_err(|_| Failure::Network)
}

fn headers() -> HeaderMap {
    HeaderMap::from_iter([(header::CONTENT_TYPE, HeaderValue::from_static("application/json"))])
}

fn credentials(username: String, password: String) -> Value {
    json!({"type": "account", "username": username, "password": password, "autoLogin": true})
}

fn verification(challenge: Challenge, code: String) -> Reply {
    if code.encode_utf16().count() != 6
        || (challenge.two_factor && !code.bytes().all(|byte| byte.is_ascii_digit()))
    {
        return Err(Failure::Stale);
    }
    let mut request = json!({"type": "email_code", "verificationCode": code, "autoLogin": true});
    if challenge.two_factor {
        request["tfaCode"] = json!(code);
    }
    if let Some(username) = challenge.username {
        request["username"] = json!(username);
    }
    if let Some(secret) = challenge.secret {
        request["secret"] = json!(secret);
    }
    Ok(request)
}

#[derive(Deserialize)]
struct LoginBody {
    #[serde(rename = "type")]
    kind: Option<String>,
    access_token: Option<String>,
    tfa_type: Option<String>,
    secret: Option<String>,
    user: Option<Value>,
}

fn decode_login(response: http::Response) -> Result<LoginBody, Failure> {
    let invalid = || Failure::BadResponse { status: response.status };
    let body = String::from_utf8_lossy(&response.body);
    let body: serde_json::Map<String, Value> = serde_json::from_str(&body).map_err(|_| invalid())?;
    let error = body.get("error").filter(|value| !value.is_null());
    if response.status != 200 || error.is_some() {
        return Err(Failure::Http {
            status: if response.status == 200 { 0 } else { response.status },
            message: error.and_then(Value::as_str).unwrap_or_default().to_owned(),
        });
    }
    serde_json::from_value(Value::Object(body)).map_err(|_| invalid())
}

async fn login(scope: &Scope, revision: u64, mut body: Value, password: bool) -> Reply {
    let identity = identity().await?;
    body["id"] = json!(identity.id);
    body["uuid"] = json!(identity.uuid);
    body["deviceInfo"] = json!(crate::ui_interface::get_login_device_info());
    let url = http::endpoint(&scope.api, "login").ok_or(Failure::Network)?;
    let response = http::request(url, headers(), Some(body.to_string()), false, || scope.current_form(revision))
        .await.ok_or(Failure::Network)?;
    finish_login(scope, revision, decode_login(response)?, password).await
}

async fn finish_login(scope: &Scope, revision: u64, body: LoginBody, allow_challenge: bool) -> Reply {
    let profile = body.user.as_ref().map(|user| Profile::from_login(user.clone()))
        .transpose().map_err(|_| Failure::BadResponse { status: 200 })?;
    match body.kind.as_deref() {
        Some(ACCESS_TOKEN) => {
            let Some(token) = body.access_token else {
                return Ok(json!({"result": "ok", "value": {}}));
            };
            let cache = profile.as_ref().map(Profile::cache).or_else(|| allow_challenge.then(|| "{}".to_owned()));
            let admin = profile.as_ref().map(Profile::admin);
            let new_stamp = account_stamp(
                &scope.api, &token,
                &cache.as_deref().map_or_else(|| scope.name.clone(), cached_name),
            );
            let scope = scope.clone();
            let cache_value = cache.clone();
            tokio::task::spawn_blocking(move || {
                let mut form = FORM.lock().unwrap();
                if !form.matches(revision) {
                    return Err(Failure::Stale);
                }
                let mut updates = vec![(OPTION_ACCESS_TOKEN, token)];
                if let Some(cache) = cache {
                    updates.push((OPTION_USER_INFO, cache));
                }
                scope.write(&updates)?;
                form.challenge = None;
                Ok(())
            }).await.map_err(|_| Failure::Network)??;
            let mut account = json!({"result": "ok", "scope": new_stamp});
            if let Some(cache) = cache_value {
                account["cache"] = json!(cache);
            }
            if let Some(admin) = admin {
                account["admin"] = json!(admin);
            }
            Ok(json!({"result": "ok", "value": {"type": ACCESS_TOKEN}, "account": account}))
        }
        Some(EMAIL_CHECK) if allow_challenge => {
            let user = body.user.as_ref();
            let tfa_type = body.tfa_type.as_deref();
            let mut form = FORM.lock().unwrap();
            if !form.matches(revision) || !scope.current() {
                return Err(Failure::Stale);
            }
            if matches!(tfa_type, None | Some(EMAIL_CHECK | TFA_CHECK)) {
                form.challenge = Some(Challenge {
                    username: user.map(|user| user["name"].as_str().unwrap_or_default().to_owned()),
                    secret: body.secret,
                    two_factor: tfa_type == Some(TFA_CHECK),
                });
            }
            Ok(json!({"result": "ok", "value": {
                "type": EMAIL_CHECK,
                "tfa_type": tfa_type,
                "user": user.map(|user| json!({"email": user["email"]}))
            }}))
        }
        _ => Ok(json!({"result": "ok", "value": {}})),
    }
}

fn decode_options(response: http::Response) -> Reply {
    if !(200..300).contains(&response.status) {
        return Err(Failure::Http {
            status: response.status,
            message: reqwest::StatusCode::from_u16(response.status)
                .ok().and_then(|status| status.canonical_reason()).unwrap_or("Request failed").to_owned(),
        });
    }
    let invalid = || Failure::BadResponse { status: response.status };
    let ops: Vec<String> = serde_json::from_slice(&response.body).map_err(|_| invalid())?;
    let options: Vec<Value> = if let Some(common) = ops.iter().find_map(|op| op.strip_prefix("common-oidc/")) {
        serde_json::from_str(common).map_err(|_| invalid())?
    } else {
        ops.iter().filter_map(|op| op.strip_prefix("oidc/"))
            .map(|name| json!({"name": name})).collect()
    };
    Ok(json!({"result": "ok", "value": options}))
}

async fn login_options(scope: &Scope, revision: u64) -> Reply {
    if scope.api.trim().is_empty() {
        return Ok(json!({"result": "ok", "value": []}));
    }
    let url = http::endpoint(&scope.api, "login-options").ok_or(Failure::Network)?;
    let response = http::request(url, headers(), None, false, || scope.current_form(revision))
        .await.ok_or(Failure::Network)?;
    decode_options(response)
}

async fn start_oidc(scope: &Scope, revision: u64, provider: String) -> Reply {
    if provider.is_empty() || http::endpoint(&scope.api, "oidc/auth").is_none() {
        return Err(Failure::Network);
    }
    let identity = identity().await?;
    let mut form = FORM.lock().unwrap();
    if !form.matches(revision) || !scope.current() {
        return Err(Failure::Stale);
    }
    cancel_oidc(form.oidc.take());
    form.challenge = None;
    let origin = scope.clone();
    let private = NativeOidc::new(move || origin.current_form(revision));
    form.oidc = Some(OidcSession::start_native(
        scope.api.clone(), provider, identity.id, identity.uuid, private,
    ).ok_or(Failure::Network)?);
    Ok(json!({"result": "ok"}))
}

async fn poll_oidc(scope: &Scope, revision: u64) -> Reply {
    let attempt = FORM.lock().unwrap().oidc.ok_or(Failure::Stale)?;
    let mut result = OidcSession::native_result(attempt).ok_or(Failure::Stale)?;
    let Some(auth) = result.auth_body.take() else {
        return Ok(json!({"result": "ok", "value": result}));
    };
    let body = LoginBody {
        kind: Some(auth.r#type),
        access_token: Some(auth.access_token),
        tfa_type: (!auth.tfa_type.is_empty()).then_some(auth.tfa_type),
        secret: Some(auth.secret),
        user: Some(json!(auth.user)),
    };
    let mut reply = finish_login(scope, revision, body, true).await?;
    result.url = None;
    let auth_body = reply["value"].take();
    reply["value"] = json!(result);
    reply["value"]["auth_body"] = auth_body;
    Ok(reply)
}

async fn logout(scope: Scope, server: Option<String>) -> Reply {
    if let (Ok(identity), Some(url)) = (
        identity().await,
        http::endpoint(server.as_deref().unwrap_or(&scope.api), "logout"),
    ) {
        let mut headers = headers();
        if let Ok(mut bearer) = HeaderValue::from_str(&format!("Bearer {}", scope.token)) {
            bearer.set_sensitive(true);
            headers.insert(header::AUTHORIZATION, bearer);
            let body = json!({"id": identity.id, "uuid": identity.uuid}).to_string();
            let _ = tokio::time::timeout(Duration::from_secs(2),
                http::request(url, headers, Some(body), false, || scope.current())
            ).await;
        }
    }
    tokio::task::spawn_blocking(move || scope.write(&[
        (OPTION_ACCESS_TOKEN, String::new()),
        (OPTION_USER_INFO, String::new()),
    ])).await.map_err(|_| Failure::Network)??;
    Ok(json!({"result": "ok", "account": {"result": "reset", "resetOther": true}}))
}
