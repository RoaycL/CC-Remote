use super::profile::{account_stamp, cached_name, Profile};
use crate::{
    common::md_profile_http::auth as http,
    hbbs_http::account::{NativeOidc, OidcSession},
    ui_interface::with_profile_api,
};
use base::config::keys::{
    OPTION_ACCESS_TOKEN, OPTION_HIDE_ACCOUNT_PASSWORD_LOGIN, OPTION_MD_NATIVE_CORE,
    OPTION_USER_INFO,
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

#[path = "registration.rs"]
mod registration;

const EVENT: &str = "md-native-auth";
const ACCESS_TOKEN: &str = "access_token";
const EMAIL_CHECK: &str = "email_check";
const TFA_CHECK: &str = "tfa_check";
const SCOPE_KEYS: [&str; 3] = [OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN, OPTION_USER_INFO];

static SENDER: OnceLock<mpsc::Sender<Job>> = OnceLock::new();
static FORM: Mutex<Form> = Mutex::new(Form {
    revision: 0,
    scope: None,
    challenge: None,
    oidc: None,
});

struct Form {
    revision: u64,
    scope: Option<String>,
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
        self.scope.is_some() && self.revision == revision
    }

    fn accepts(&self, scope: &Scope, revision: u64, oidc: Option<u64>) -> bool {
        self.matches(revision)
            && self.scope.as_deref() == Some(&scope.stamp())
            && oidc.map_or(true, |attempt| self.oidc == Some(attempt))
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
        with_profile_api(|api| {
            let [enabled, token, cache] = LocalConfig::option_values(SCOPE_KEYS);
            (enabled == "Y").then(|| Self {
                api,
                name: if token.is_empty() {
                    String::new()
                } else {
                    cached_name(&cache)
                },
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
        self.current_attempt(revision, None)
    }

    fn current_attempt(&self, revision: u64, oidc: Option<u64>) -> bool {
        FORM.lock().unwrap().accepts(self, revision, oidc)
            && !config::is_disable_account()
            && self.current()
    }

    fn write(&self, token: String, cache: Option<String>) -> Result<String, Failure> {
        with_profile_api(|api| {
            if api != self.api {
                return Err(Failure::Stale);
            }
            let current = LocalConfig::option_values(SCOPE_KEYS);
            if current[0] != "Y"
                || current[1] != self.token
                || (!self.token.is_empty() && cached_name(&current[2]) != self.name)
            {
                return Err(Failure::Stale);
            }
            let name = if token.is_empty() {
                String::new()
            } else {
                cached_name(cache.as_deref().unwrap_or(&current[2]))
            };
            let stamp = account_stamp(&api, &token, &name);
            let mut updates = vec![(OPTION_ACCESS_TOKEN, token)];
            if let Some(cache) = cache {
                updates.push((OPTION_USER_INFO, cache));
            }
            match LocalConfig::update_options_if(SCOPE_KEYS, &current, &updates) {
                Ok(true) => Ok(stamp),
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
    Login {
        username: String,
        password: String,
    },
    Verify {
        code: String,
    },
    LoginOptions,
    OidcStart {
        provider: String,
    },
    OidcPoll,
    Logout {
        server: Option<String>,
    },
    RegistrationCaptcha {
        url: String,
    },
    RegistrationSubmit {
        url: String,
        fields: registration::Fields,
    },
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

pub(crate) fn command(command: &str) -> String {
    match command {
        "available" if available() => return "Y".to_owned(),
        "scope" => return Scope::read().map_or_else(String::new, |scope| scope.stamp()),
        "open" => return open_form(),
        _ => {}
    }
    if let Some((op, revision)) = command.split_once(':') {
        if let Ok(revision) = revision.parse() {
            match op {
                "close" => close_form(revision),
                "reset" => return reset_form(revision),
                "cancel-oidc" => cancel_form_oidc(revision),
                _ => {}
            }
        }
    }
    String::new()
}

fn available() -> bool {
    SENDER.get().is_some() && LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y"
}

fn open_form() -> String {
    if !available() || config::is_disable_account() {
        return String::new();
    }
    let Some(scope) = Scope::read() else {
        return String::new();
    };
    let (revision, oidc) = {
        let mut form = FORM.lock().unwrap();
        form.revision += 1;
        form.scope = Some(scope.stamp());
        (form.revision, form.clear())
    };
    cancel_oidc(oidc);
    revision.to_string()
}

fn reset_form(revision: u64) -> String {
    let mut form = FORM.lock().unwrap();
    if !form.matches(revision) {
        return String::new();
    }
    let oidc = form.clear();
    form.revision += 1;
    let revision = form.revision;
    drop(form);
    cancel_oidc(oidc);
    revision.to_string()
}

fn close_form(revision: u64) {
    let oidc = {
        let mut form = FORM.lock().unwrap();
        if !form.matches(revision) {
            return;
        }
        form.scope = None;
        form.clear()
    };
    cancel_oidc(oidc);
}

fn cancel_oidc(attempt: Option<u64>) {
    if let Some(attempt) = attempt {
        OidcSession::cancel_native(attempt);
    }
}

fn cancel_form_oidc(revision: u64) {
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
                {
                    let mut form = FORM.lock().unwrap();
                    if !form.accepts(&scope, revision, None) {
                        return Err(Failure::Stale);
                    }
                    form.challenge = None;
                }
                login(&scope, revision, credentials(username, password), true).await
            }
            Operation::Verify { code } => {
                let challenge = {
                    let form = FORM.lock().unwrap();
                    if !form.accepts(&scope, revision, None) {
                        return Err(Failure::Stale);
                    }
                    form.challenge.clone().ok_or(Failure::Stale)?
                };
                login(&scope, revision, verification(challenge, code)?, false).await
            }
            Operation::LoginOptions => login_options(&scope, revision).await,
            Operation::OidcStart { provider } => start_oidc(&scope, revision, provider).await,
            Operation::OidcPoll => poll_oidc(&scope, revision).await,
            Operation::RegistrationCaptcha { url } => {
                registration::request(&scope.api, &url, None, || scope.current_form(revision)).await
            }
            Operation::RegistrationSubmit { url, fields } => {
                registration::request(&scope.api, &url, Some(fields), || {
                    scope.current_form(revision)
                })
                .await
            }
            Operation::Logout { .. } => Err(Failure::Stale),
        },
        _ => Err(Failure::Stale),
    };
    if result
        .as_ref()
        .is_ok_and(|reply| reply.get("account").is_some())
        || scope.current_form(revision)
    {
        result
    } else {
        Err(Failure::Stale)
    }
}

fn password_login_allowed() -> bool {
    crate::ui_interface::get_builtin_option(OPTION_HIDE_ACCOUNT_PASSWORD_LOGIN) != "Y"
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
    HeaderMap::from_iter([(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    )])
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
    let invalid = || Failure::BadResponse {
        status: response.status,
    };
    let body = String::from_utf8_lossy(&response.body);
    let body: serde_json::Map<String, Value> =
        serde_json::from_str(&body).map_err(|_| invalid())?;
    let error = body.get("error").filter(|value| !value.is_null());
    if response.status != 200 || error.is_some() {
        return Err(Failure::Http {
            status: if response.status == 200 {
                0
            } else {
                response.status
            },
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
    let response = http::request(
        url,
        headers(),
        Some(body.to_string()),
        http::Route::Configured,
        || scope.current_form(revision),
    )
    .await
    .ok_or(Failure::Network)?;
    finish_login(scope, revision, decode_login(response)?, password, None).await
}

async fn finish_login(
    scope: &Scope,
    revision: u64,
    body: LoginBody,
    allow_challenge: bool,
    attempt: Option<u64>,
) -> Reply {
    let profile = body
        .user
        .as_ref()
        .map(|user| Profile::from_login(user.clone()))
        .transpose()
        .map_err(|_| Failure::BadResponse { status: 200 })?;
    match body.kind.as_deref() {
        Some(ACCESS_TOKEN) => {
            let Some(token) = body.access_token else {
                return Ok(json!({"result": "ok", "value": {"type": ACCESS_TOKEN}}));
            };
            if token.is_empty() {
                return Err(Failure::BadResponse { status: 200 });
            }
            let cache = profile
                .as_ref()
                .map(Profile::cache)
                .or_else(|| allow_challenge.then(|| "{}".to_owned()));
            let admin = profile.as_ref().map(Profile::admin);
            let scope = scope.clone();
            let cache_value = cache.clone();
            let new_stamp = tokio::task::spawn_blocking(move || {
                let mut form = FORM.lock().unwrap();
                if !form.accepts(&scope, revision, attempt) || config::is_disable_account() {
                    return Err(Failure::Stale);
                }
                let stamp = scope.write(token, cache)?;
                form.challenge = None;
                Ok(stamp)
            })
            .await
            .map_err(|_| Failure::Network)??;
            let mut account = json!({"result": "ok", "scope": new_stamp});
            if let Some(cache) = cache_value {
                account["cache"] = json!(cache);
            }
            if let Some(admin) = admin {
                account["admin"] = json!(admin);
            }
            Ok(
                json!({"result": "ok", "value": {"type": ACCESS_TOKEN, "committed": true}, "account": account}),
            )
        }
        Some(EMAIL_CHECK) if allow_challenge => {
            let user = body.user.as_ref();
            let tfa_type = body.tfa_type.as_deref();
            let mut form = FORM.lock().unwrap();
            if !form.accepts(scope, revision, attempt) || !scope.current() {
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
                .ok()
                .and_then(|status| status.canonical_reason())
                .unwrap_or("Request failed")
                .to_owned(),
        });
    }
    let invalid = || Failure::BadResponse {
        status: response.status,
    };
    let ops: Vec<String> = serde_json::from_slice(&response.body).map_err(|_| invalid())?;
    let options: Vec<Value> =
        if let Some(common) = ops.iter().find_map(|op| op.strip_prefix("common-oidc/")) {
            serde_json::from_str(common).map_err(|_| invalid())?
        } else {
            ops.iter()
                .filter_map(|op| op.strip_prefix("oidc/"))
                .map(|name| json!({"name": name}))
                .collect()
        };
    Ok(json!({"result": "ok", "value": options}))
}

async fn login_options(scope: &Scope, revision: u64) -> Reply {
    if scope.api.trim().is_empty() {
        return Ok(json!({"result": "ok", "value": []}));
    }
    let url = http::endpoint(&scope.api, "login-options").ok_or(Failure::Network)?;
    let response = http::request(url, headers(), None, http::Route::Configured, || {
        scope.current_form(revision)
    })
    .await
    .ok_or(Failure::Network)?;
    decode_options(response)
}

async fn start_oidc(scope: &Scope, revision: u64, provider: String) -> Reply {
    if provider.is_empty() || http::endpoint(&scope.api, "oidc/auth").is_none() {
        return Err(Failure::Network);
    }
    let identity = identity().await?;
    let mut form = FORM.lock().unwrap();
    if !form.accepts(scope, revision, None) || !scope.current() {
        return Err(Failure::Stale);
    }
    cancel_oidc(form.oidc.take());
    form.challenge = None;
    let origin = scope.clone();
    let private = NativeOidc::new(move |attempt| origin.current_attempt(revision, Some(attempt)));
    form.oidc = Some(
        OidcSession::start_native(
            scope.api.clone(),
            provider,
            identity.id,
            identity.uuid,
            private,
        )
        .ok_or(Failure::Network)?,
    );
    Ok(json!({"result": "ok"}))
}

async fn poll_oidc(scope: &Scope, revision: u64) -> Reply {
    let (attempt, mut result) = {
        let form = FORM.lock().unwrap();
        if !form.accepts(scope, revision, None) {
            return Err(Failure::Stale);
        }
        let attempt = form.oidc.ok_or(Failure::Stale)?;
        (
            attempt,
            OidcSession::native_result(attempt).ok_or(Failure::Stale)?,
        )
    };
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
    let mut reply = finish_login(scope, revision, body, true, Some(attempt)).await?;
    result.url = None;
    let auth_body = reply["value"].take();
    reply["value"] = json!(result);
    reply["value"]["auth_body"] = auth_body;
    Ok(reply)
}

fn logout_target(api: &str, expected_api: Option<&str>) -> Result<Option<url::Url>, Failure> {
    let current = http::endpoint(api, "logout");
    if let Some(expected) = expected_api {
        if expected != api && (current.is_none() || http::endpoint(expected, "logout") != current) {
            return Err(Failure::Stale);
        }
    }
    Ok(current)
}

async fn logout(scope: Scope, server: Option<String>) -> Reply {
    if !scope.token.is_empty() {
        if let (Some(url), Ok(mut bearer)) = (
            logout_target(&scope.api, server.as_deref())?,
            HeaderValue::from_str(&format!("Bearer {}", scope.token)),
        ) {
            bearer.set_sensitive(true);
            if let Ok(identity) = identity().await {
                let mut headers = headers();
                headers.insert(header::AUTHORIZATION, bearer);
                let body = json!({"id": identity.id, "uuid": identity.uuid}).to_string();
                let _ = tokio::time::timeout(
                    Duration::from_secs(2),
                    http::request(url, headers, Some(body), http::Route::Configured, || {
                        scope.current()
                    }),
                )
                .await;
            }
        }
    }
    let reset_scope =
        tokio::task::spawn_blocking(move || scope.write(String::new(), Some(String::new())))
            .await
            .map_err(|_| Failure::Network)??;
    Ok(json!({"result": "ok", "account": {
        "result": "reset", "resetOther": true, "authScope": reset_scope
    }}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn response(status: u16, body: &Value) -> http::Response {
        http::Response {
            status,
            body: body.to_string().into_bytes(),
            retry_after: None,
        }
    }

    #[test]
    fn login_wire_and_cache_match_the_dart_controller() {
        let fixture: Value = serde_json::from_str(include_str!("auth_fixtures.json")).unwrap();
        let password = &fixture["password"];
        assert_eq!(
            credentials(
                password["username"].as_str().unwrap().to_owned(),
                password["password"].as_str().unwrap().to_owned(),
            ),
            *password,
        );
        for case in fixture["challenges"].as_array().unwrap() {
            let body = decode_login(response(200, &case["reply"])).ok().unwrap();
            assert_eq!(body.kind.as_deref(), Some(EMAIL_CHECK));
            let step = Challenge {
                username: body
                    .user
                    .map(|user| user["name"].as_str().unwrap().to_owned()),
                secret: body.secret,
                two_factor: body.tfa_type.as_deref() == Some(TFA_CHECK),
            };
            let code = case["verify"]["verificationCode"].as_str().unwrap();
            assert_eq!(
                verification(step, code.to_owned()).ok(),
                Some(case["verify"].clone())
            );
        }
        let body = decode_login(response(200, &fixture["success"]))
            .ok()
            .unwrap();
        let profile = Profile::from_login(body.user.unwrap()).unwrap();
        assert!(profile.admin());
        assert_eq!(
            serde_json::from_str::<Value>(&profile.cache()).unwrap(),
            fixture["cache"]
        );
        assert!(matches!(
            decode_login(response(401, &json!({"error": "Invalid password"}))),
            Err(Failure::Http { status: 401, message }) if message == "Invalid password"
        ));
    }

    #[test]
    fn login_options_preserve_common_provider_precedence() {
        let fixture: Value = serde_json::from_str(include_str!("auth_fixtures.json")).unwrap();
        for case in fixture["options"].as_array().unwrap() {
            let reply = decode_options(response(200, &case["wire"])).ok().unwrap();
            assert_eq!(reply["value"], case["providers"]);
        }
    }

    #[tokio::test]
    async fn retired_login_cannot_publish_a_token() {
        let scope = Scope {
            api: "https://fixture.invalid".into(),
            token: String::new(),
            name: String::new(),
        };
        let fixture: Value = serde_json::from_str(include_str!("auth_fixtures.json")).unwrap();
        let completion = decode_login(response(200, &fixture["success"]))
            .ok()
            .unwrap();
        assert!(matches!(
            finish_login(&scope, 0, completion, true, Some(1)).await,
            Err(Failure::Stale)
        ));
    }

    #[tokio::test]
    async fn empty_login_token_is_a_bad_response() {
        let scope = Scope {
            api: "https://fixture.invalid".into(),
            token: String::new(),
            name: String::new(),
        };
        let body = decode_login(response(
            200,
            &json!({"type": ACCESS_TOKEN, "access_token": ""}),
        ))
        .ok()
        .unwrap();
        assert!(matches!(
            finish_login(&scope, 0, body, true, None).await,
            Err(Failure::BadResponse { status: 200 })
        ));
    }

    #[test]
    fn logout_only_sends_the_token_to_the_scoped_api() {
        let current = "https://fixture.invalid:8443";
        for expected in [None, Some(current)] {
            assert!(matches!(
                logout_target(current, expected),
                Ok(Some(url)) if url.as_str() == "https://fixture.invalid:8443/api/logout"
            ));
        }
        assert!(matches!(
            logout_target(current, Some("https://fixture.invalid/old")),
            Err(Failure::Stale)
        ));
        assert!(matches!(logout_target("https://", None), Ok(None)));
    }
}
