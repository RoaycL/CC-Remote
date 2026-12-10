use base::config::keys::{OPTION_ACCESS_TOKEN, OPTION_MD_NATIVE_CORE, OPTION_USER_INFO};
use hbb_common::{
    base64::{engine::general_purpose::STANDARD, Engine},
    config::{self, Config, LocalConfig},
    sha2::{Digest, Sha256},
    tokio::{self, sync::mpsc},
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    sync::Mutex,
    time::{Duration, Instant},
};
use unicode_segmentation::UnicodeSegmentation;

pub(crate) const EVENT: &str = "md-native-profile";
const MAX_AVATAR: usize = 128 * 1024;
const MAX_QUEUE_WAIT: Duration = Duration::from_secs(60);
const JPEG_PREFIX: &str = "data:image/jpeg;base64,";
const CACHE_KEYS: [&str; 3] = [OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN, OPTION_USER_INFO];

#[derive(Deserialize)]
struct Request {
    scope: String,
    #[serde(flatten)]
    operation: Operation,
}

#[derive(Deserialize)]
#[serde(tag = "op", content = "value", rename_all = "camelCase")]
enum Operation {
    Refresh,
    Sync(bool),
    Email(String),
    Nickname(String),
    Avatar(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Outcome {
    Ok,
    Skipped,
    Stale,
    Network,
    Server,
    Invalid,
    TooLarge,
    Unauthorized,
    Reset,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Reply {
    result: Outcome,
    scope: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    cache: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    admin: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reset_other: Option<bool>,
}

impl Reply {
    fn new(result: Outcome, scope: String) -> Self {
        Self {
            result,
            scope,
            cache: None,
            admin: None,
            email: None,
            reset_other: None,
        }
    }
}

pub(super) struct Scope {
    pub(super) api: String,
    pub(super) token: String,
    cache: String,
    pub(super) name: String,
}

impl Scope {
    pub(super) fn read() -> Option<Self> {
        if config::is_disable_account() {
            return None;
        }
        crate::ui_interface::with_profile_api(|api| {
            Self::from_options(api, LocalConfig::option_values(CACHE_KEYS))
        })
    }

    fn from_options(api: String, [enabled, token, cache]: [String; 3]) -> Option<Self> {
        if enabled != "Y" || token.is_empty() {
            return None;
        }
        let name = cached_name(&cache);
        Some(Self {
            api,
            token,
            cache,
            name,
        })
    }

    pub(super) fn store_cache(
        stamp: &str,
        store: impl FnOnce(&Self) -> hbb_common::ResultType<()>,
    ) -> hbb_common::ResultType<()> {
        crate::ui_interface::with_profile_api(|api| {
            if config::is_disable_account() {
                return Ok(());
            }
            LocalConfig::with_option_values(CACHE_KEYS, |options| {
                match Self::from_options(api, options).filter(|scope| scope.stamp() == stamp) {
                    Some(scope) => store(&scope),
                    None => Ok(()),
                }
            })
        })
    }

    pub(super) fn stamp(&self) -> String {
        account_stamp(&self.api, &self.token, &self.name)
    }

    pub(super) fn is_current(&self, match_cache: bool) -> bool {
        Self::read().is_some_and(|current| {
            current.api == self.api
                && current.token == self.token
                && current.name == self.name
                && (!match_cache || current.cache == self.cache)
        })
    }

    pub(super) async fn expire(&mut self) -> bool {
        self.store(None).await.is_ok()
    }

    async fn store(&mut self, profile: Option<Profile>) -> Result<(), Outcome> {
        let expected = ["Y".to_owned(), self.token.clone(), self.cache.clone()];
        let api = self.api.clone();
        let cache = profile.as_ref().map_or(String::new(), |p| p.cache());
        let mut next = vec![(OPTION_USER_INFO, cache.clone())];
        if profile.is_none() {
            next.push((OPTION_ACCESS_TOKEN, String::new()));
        }
        let saved = tokio::task::spawn_blocking(move || {
            crate::ui_interface::with_profile_api(|current_api| {
                if current_api != api || config::is_disable_account() {
                    return Ok(false);
                }
                LocalConfig::update_options_if(CACHE_KEYS, &expected, &next)
            })
        })
        .await
        .map_err(|_| Outcome::Network)?
        .map_err(|_| Outcome::Network)?;
        if !saved {
            return Err(Outcome::Stale);
        }
        self.cache = cache;
        if let Some(profile) = profile {
            self.name = profile.name;
        }
        Ok(())
    }
}

#[derive(Deserialize)]
struct CachedName {
    name: Option<String>,
}

pub(super) fn cached_name(cache: &str) -> String {
    serde_json::from_str::<CachedName>(cache)
        .ok()
        .and_then(|cached| cached.name)
        .unwrap_or_default()
}

pub(super) fn account_stamp(api: &str, token: &str, name: &str) -> String {
    let mut digest = Sha256::new();
    for part in [api, token, name] {
        digest.update(part.len().to_le_bytes());
        digest.update(part);
    }
    format!("{:x}", digest.finalize())
}

#[derive(Deserialize)]
pub(super) struct Profile {
    name: String,
    display_name: Option<String>,
    avatar: Option<String>,
    status: Option<Value>,
    is_admin: Option<Value>,
    #[serde(rename = "email")]
    _email: Option<String>,
    #[serde(rename = "note")]
    _note: Option<String>,
    #[serde(rename = "verifier")]
    _verifier: Option<String>,
}

impl Profile {
    pub(super) fn from_login(mut user: Value) -> serde_json::Result<Self> {
        if let Some(fields) = user.as_object_mut() {
            if fields.get("name").map_or(true, Value::is_null) {
                fields.insert("name".to_owned(), json!(""));
            }
        }
        serde_json::from_value(user)
    }

    pub(super) fn admin(&self) -> bool {
        self.is_admin == Some(json!(true))
    }

    fn same_presentation(&self, cache: &str) -> bool {
        serde_json::from_str::<Value>(cache).is_ok_and(|cache| {
            cache["display_name"].as_str().unwrap_or_default()
                == self.display_name.as_deref().unwrap_or_default()
                && cache["avatar"].as_str().unwrap_or_default()
                    == self.avatar.as_deref().unwrap_or_default()
        })
    }

    pub(super) fn cache(&self) -> String {
        let status = match self.status.as_ref().and_then(Value::as_f64) {
            Some(0.0) => 0,
            Some(-1.0) => -1,
            _ => 1,
        };
        json!({
            "name": self.name,
            "display_name": self.display_name.as_deref().unwrap_or_default(),
            "avatar": self.avatar.as_deref().unwrap_or_default(),
            "status": status,
        })
        .to_string()
    }
}

struct Response {
    status: u16,
    body: String,
}

fn parse_profile(response: Response, name: &str, write: bool) -> Result<Profile, Outcome> {
    let body: Value = serde_json::from_str(&response.body).map_err(|_| Outcome::Network)?;
    if !body["error"].is_null() {
        return Err(if write {
            Outcome::Network
        } else {
            Outcome::Server
        });
    }
    if response.status != 200 {
        return Err(Outcome::Network);
    }
    let profile: Profile = serde_json::from_value(body).map_err(|_| Outcome::Network)?;
    if profile.name.is_empty()
        || (write && (profile.display_name.is_none() || profile.avatar.is_none()))
    {
        return Err(Outcome::Network);
    }
    if !name.is_empty() && profile.name != name {
        return Err(if write {
            Outcome::Unauthorized
        } else {
            Outcome::Network
        });
    }
    Ok(profile)
}

fn trim(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn nickname(value: &str) -> Result<Value, Outcome> {
    let value = trim(value);
    if value.graphemes(true).count() > 24
        || value
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Err(Outcome::Invalid);
    }
    Ok(json!({"nickname": value}))
}

fn avatar(value: &str) -> Result<Value, Outcome> {
    if !value.is_empty() {
        let encoded = value.strip_prefix(JPEG_PREFIX).ok_or(Outcome::Invalid)?;
        if encoded.len() > MAX_AVATAR.div_ceil(3) * 4 {
            return Err(Outcome::TooLarge);
        }
        let bytes = STANDARD.decode(encoded).map_err(|_| Outcome::Invalid)?;
        if bytes.len() > MAX_AVATAR {
            return Err(Outcome::TooLarge);
        }
        if !bytes.starts_with(&[0xff, 0xd8]) || !bytes.ends_with(&[0xff, 0xd9]) {
            return Err(Outcome::Invalid);
        }
    }
    Ok(json!({"avatar": value}))
}

async fn request(
    scope: &Scope,
    path: &str,
    body: Option<Value>,
    write: bool,
) -> Result<Response, Outcome> {
    let current = || scope.is_current(path != "user/info");
    if !current() {
        return Err(Outcome::Stale);
    }
    let (status, body) = crate::common::md_profile_http::request(
        &scope.api,
        &scope.token,
        path,
        body,
        write,
        current,
    )
    .await
    .ok_or(Outcome::Network)?;
    Ok(Response { status, body })
}

enum Refresh {
    Profile(Profile),
    Reset(bool),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ReadBack {
    Refresh,
    Sync,
    BeforeWrite,
}

fn refresh_reply(response: Response, name: &str, read: ReadBack) -> Result<Refresh, Outcome> {
    match (response.status, read) {
        (400 | 401, ReadBack::Refresh) => Ok(Refresh::Reset(response.status == 401)),
        (400 | 401, ReadBack::BeforeWrite) => Err(Outcome::Unauthorized),
        _ => parse_profile(response, name, false).map(Refresh::Profile),
    }
}

async fn refresh(scope: &Scope, read: ReadBack) -> Result<Refresh, Outcome> {
    let id = match crate::ipc::get_config_async("id", 1_000).await {
        Ok(Some(id)) if !id.is_empty() => Some(id),
        _ => None,
    };
    let body = tokio::task::spawn_blocking(move || {
        json!({"id": id.unwrap_or_else(Config::get_id), "uuid": crate::ui_interface::get_uuid()})
    })
    .await
    .map_err(|_| Outcome::Network)?;
    let response = request(scope, "currentUser", Some(body), false).await?;
    refresh_reply(response, &scope.name, read)
}

#[derive(Default)]
struct Service {
    last_sync: Option<(String, Instant)>,
    uncertain: HashSet<String>,
}

impl Service {
    async fn read_back(
        &mut self,
        scope: &mut Scope,
        reply: &mut Reply,
        read: ReadBack,
    ) -> Result<Outcome, Outcome> {
        let stamp = scope.stamp();
        match refresh(scope, read).await? {
            Refresh::Reset(reset_other) => {
                scope.store(None).await?;
                self.uncertain.remove(&stamp);
                reply.reset_other = Some(reset_other);
                Ok(Outcome::Reset)
            }
            Refresh::Profile(profile) => {
                let is_admin = profile.is_admin == Some(json!(true));
                if read == ReadBack::Sync && profile.same_presentation(&scope.cache) {
                    self.uncertain.remove(&stamp);
                    return Ok(Outcome::Ok);
                }
                scope.store(Some(profile)).await?;
                self.uncertain.remove(&stamp);
                reply.cache = Some(scope.cache.clone());
                reply.admin = (read == ReadBack::Refresh).then_some(is_admin);
                Ok(Outcome::Ok)
            }
        }
    }

    async fn save(
        &mut self,
        scope: &mut Scope,
        reply: &mut Reply,
        path: &str,
        body: Value,
    ) -> Result<Outcome, Outcome> {
        if scope.name.is_empty() {
            return Err(Outcome::Unauthorized);
        }
        let stamp = scope.stamp();
        if self.uncertain.contains(&stamp) {
            self.read_back(scope, reply, ReadBack::BeforeWrite).await?;
        }
        let response = request(scope, path, Some(body), true).await;
        if matches!(response, Err(Outcome::Stale)) {
            return Err(Outcome::Stale);
        }
        self.uncertain.insert(stamp.clone());
        let response = response?;
        let failure = match response.status {
            400 | 422 => Some(Outcome::Invalid),
            401 | 403 => Some(Outcome::Unauthorized),
            413 => Some(Outcome::TooLarge),
            _ => None,
        };
        if let Some(failure) = failure {
            self.uncertain.remove(&stamp);
            return Err(failure);
        }
        let profile = parse_profile(response, &scope.name, true)?;
        scope.store(Some(profile)).await?;
        self.uncertain.remove(&stamp);
        reply.cache = Some(scope.cache.clone());
        Ok(Outcome::Ok)
    }

    async fn run(&mut self, request: Request) -> Reply {
        let Some(mut scope) = Scope::read().filter(|scope| scope.stamp() == request.scope) else {
            return Reply::new(Outcome::Stale, request.scope);
        };
        let mut reply = Reply::new(Outcome::Ok, request.scope);
        let result = match request.operation {
            Operation::Refresh | Operation::Sync(_) => {
                let read = if let Operation::Sync(force) = request.operation {
                    if scope.name.is_empty()
                        || (!force
                            && self.last_sync.as_ref().is_some_and(|(stamp, at)| {
                                stamp == &reply.scope && at.elapsed() < Duration::from_secs(60)
                            }))
                    {
                        return Reply::new(Outcome::Skipped, reply.scope);
                    }
                    ReadBack::Sync
                } else {
                    ReadBack::Refresh
                };
                self.last_sync = Some((reply.scope.clone(), Instant::now()));
                self.read_back(&mut scope, &mut reply, read).await
            }
            Operation::Email(name) => {
                let result = fetch_email(&scope, &name).await;
                return if !scope.is_current(false) {
                    Reply::new(Outcome::Stale, reply.scope)
                } else {
                    match result {
                        Ok(email) => {
                            reply.email = Some(email);
                            reply
                        }
                        Err(error) => Reply::new(error, reply.scope),
                    }
                };
            }
            Operation::Nickname(value) => match nickname(&value) {
                Ok(body) => {
                    self.save(&mut scope, &mut reply, "user/profile", body)
                        .await
                }
                Err(error) => Err(error),
            },
            Operation::Avatar(value) => match avatar(&value) {
                Ok(body) => self.save(&mut scope, &mut reply, "user/avatar", body).await,
                Err(error) => Err(error),
            },
        };
        reply.result = result.unwrap_or_else(|error| error);
        if reply.result != Outcome::Reset {
            if !scope.is_current(true) {
                return Reply::new(Outcome::Stale, reply.scope);
            }
            reply.scope = scope.stamp();
        }
        reply
    }
}

async fn fetch_email(scope: &Scope, name: &str) -> Result<String, Outcome> {
    if name.is_empty() || name != scope.name {
        return Err(Outcome::Stale);
    }
    let response = request(scope, "user/info", None, false).await?;
    if response.status != 200 {
        return Err(Outcome::Network);
    }
    let body: Value = serde_json::from_str(&response.body).map_err(|_| Outcome::Network)?;
    if body["name"].as_str() != Some(name) || !body["error"].is_null() {
        return Err(Outcome::Network);
    }
    match &body["email"] {
        Value::Null => Ok(String::new()),
        Value::String(email) => Ok(trim(email).to_owned()),
        _ => Err(Outcome::Network),
    }
}

type Job = (u64, Request, Instant);

struct Queue {
    sender: mpsc::Sender<Job>,
    receiver: Mutex<Option<mpsc::Receiver<Job>>>,
}

impl Queue {
    fn new() -> Self {
        let (sender, receiver) = mpsc::channel(8);
        Self {
            sender,
            receiver: Mutex::new(Some(receiver)),
        }
    }

    fn start(&self) {
        if let Some(mut receiver) = self.receiver.lock().unwrap().take() {
            tokio::spawn(async move {
                let mut service = Service::default();
                while let Some((id, request, queued_at)) = receiver.recv().await {
                    let reply = if queued_at.elapsed() >= MAX_QUEUE_WAIT {
                        Reply::new(Outcome::Network, request.scope)
                    } else {
                        service.run(request).await
                    };
                    publish(id, reply);
                }
            });
        }
    }
}

hbb_common::lazy_static::lazy_static! {
    static ref PROFILE: Queue = Queue::new();
    static ref EMAIL: Queue = Queue::new();
}

pub(crate) fn start() {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y" {
        PROFILE.start();
        EMAIL.start();
        super::auth::start();
    }
}

pub(crate) fn current_scope() -> String {
    Scope::read().map_or_else(String::new, |scope| scope.stamp())
}

pub(crate) fn submit(id: u64, raw: &str) {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        publish(id, Reply::new(Outcome::Stale, String::new()));
        return;
    }
    if raw.len() > MAX_AVATAR.div_ceil(3) * 4 + 256 {
        publish(id, Reply::new(Outcome::TooLarge, current_scope()));
        return;
    }
    let Ok(request) = serde_json::from_str::<Request>(raw) else {
        publish(id, Reply::new(Outcome::Invalid, current_scope()));
        return;
    };
    let queue: &Queue = if matches!(request.operation, Operation::Email(_)) {
        &EMAIL
    } else {
        &PROFILE
    };
    if let Err(error) = queue.sender.try_send((id, request, Instant::now())) {
        let (_, request, _) = error.into_inner();
        publish(id, Reply::new(Outcome::Network, request.scope));
    }
}

fn publish(id: u64, reply: Reply) {
    let cache_changed = reply.cache.is_some() || reply.result == Outcome::Reset;
    let event = json!({"name": EVENT, "requestId": id, "reply": reply});
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, event.to_string());
    if cache_changed {
        crate::flutter_ffi::notify_native_core_account_changed();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_cache_keeps_the_dart_shape_and_requires_the_signed_in_name() {
        let body = json!({"name": "fixture", "status": -1, "is_admin": true, "email": ""});
        let response = || Response {
            status: 200,
            body: body.to_string(),
        };
        let profile = parse_profile(response(), "fixture", false).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&profile.cache()).unwrap(),
            json!({"name": "fixture", "display_name": "", "avatar": "", "status": -1})
        );
        assert_eq!(
            parse_profile(response(), "other", false).err(),
            Some(Outcome::Network)
        );
        assert_eq!(
            parse_profile(response(), "fixture", true).err(),
            Some(Outcome::Network)
        );
    }

    #[test]
    fn current_user_rejection_resets_only_an_explicit_refresh() {
        for status in [400, 401] {
            let response = || Response {
                status,
                body: "{}".to_owned(),
            };
            assert!(matches!(
                refresh_reply(response(), "fixture", ReadBack::Refresh),
                Ok(Refresh::Reset(reset_other)) if reset_other == (status == 401)
            ));
            assert!(matches!(
                refresh_reply(response(), "fixture", ReadBack::Sync),
                Err(Outcome::Network)
            ));
            assert!(matches!(
                refresh_reply(response(), "fixture", ReadBack::BeforeWrite),
                Err(Outcome::Unauthorized)
            ));
        }
    }

    #[test]
    fn edits_validate_graphemes_and_the_decoded_avatar_size() {
        let grapheme = "e\u{301}";
        assert_eq!(
            nickname(&grapheme.repeat(24)),
            Ok(json!({"nickname": grapheme.repeat(24)}))
        );
        assert_eq!(nickname(&grapheme.repeat(25)), Err(Outcome::Invalid));
        assert_eq!(nickname("two\nlines"), Err(Outcome::Invalid));
        assert_eq!(avatar(""), Ok(json!({"avatar": ""})));
        assert_eq!(avatar("data:image/jpeg;base64,!!!!"), Err(Outcome::Invalid));
        let oversized = format!("{JPEG_PREFIX}{}", STANDARD.encode(vec![0; MAX_AVATAR + 1]));
        assert_eq!(avatar(&oversized), Err(Outcome::TooLarge));
    }
}
