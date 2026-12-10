use super::device_http::{self, Response, Scope, ACCOUNT_KEYS};
use base::config::keys::OPTION_MD_SYNCED_DEVICE_NAMES;
use hbb_common::{
    config::LocalConfig,
    sha2::{Digest, Sha256},
    tokio::{self, sync::mpsc},
};
use reqwest::{header::CONTENT_TYPE, Method};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::{
    collections::BTreeMap,
    sync::OnceLock,
    time::{Duration, Instant},
};

pub(crate) const EVENT: &str = "md-native-device-metadata";
const TIMEOUT: Duration = Duration::from_secs(8);
const PULL_EVERY: Duration = Duration::from_secs(300);

type Names = BTreeMap<String, String>;
static QUEUE: OnceLock<mpsc::Sender<Job>> = OnceLock::new();

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Operation {
    PullNames,
    PushName { id: String, name: String },
    SyncInfo { id: String, force: bool },
}

#[derive(Deserialize)]
struct Request {
    scope: String,
    #[serde(flatten)]
    operation: Operation,
}

struct Job {
    id: u64,
    request: Request,
    queued_at: Instant,
}

#[derive(Default)]
struct Metadata {
    names: Option<Names>,
    name_readback: bool,
    info_publication: Option<(String, String)>,
    info_readback: bool,
    pulled_info_at: Option<Instant>,
}

pub(super) fn start() {
    let (sender, mut receiver) = mpsc::channel::<Job>(16);
    if QUEUE.set(sender).is_err() {
        return;
    }
    tokio::spawn(async move {
        let mut last_scope = String::new();
        let mut metadata = Metadata::default();
        while let Some(Job {
            id,
            request,
            queued_at,
        }) = receiver.recv().await
        {
            let value = match Scope::read() {
                Some(scope)
                    if scope.stamp() == request.scope
                        && queued_at.elapsed() < Duration::from_secs(60) =>
                {
                    if last_scope != request.scope {
                        last_scope.clone_from(&request.scope);
                        metadata = Metadata::default();
                    }
                    tokio::select! {
                        biased;
                        _ = Scope::changed(Some(&scope)) => None,
                        value = metadata.run(&scope, request.operation) => value.filter(|_| scope.current()),
                    }
                }
                _ => None,
            };
            device_http::publish(EVENT, id, &request.scope, value);
        }
    });
}

pub(crate) fn submit(id: u64, raw: &str) {
    if raw.len() > 8192 {
        device_http::publish(EVENT, id, "", None);
        return;
    }
    let Ok(request) = serde_json::from_str::<Request>(raw) else {
        device_http::publish(EVENT, id, "", None);
        return;
    };
    let Some(queue) = QUEUE.get() else {
        device_http::publish(EVENT, id, &request.scope, None);
        return;
    };
    if let Err(error) = queue.try_send(Job {
        id,
        request,
        queued_at: Instant::now(),
    }) {
        device_http::publish(EVENT, id, &error.into_inner().request.scope, None);
    }
}

impl Metadata {
    async fn run(&mut self, scope: &Scope, operation: Operation) -> Option<Value> {
        match operation {
            Operation::PullNames if !scope.name.is_empty() => {
                self.pull_names(scope).await?;
                Some(json!(self.names))
            }
            Operation::PushName { id, name } if !scope.name.is_empty() && !id.is_empty() => {
                if self.name_readback {
                    self.pull_names(scope).await?;
                }
                let body = json!({"name": name}).to_string();
                self.name_readback = true;
                let response =
                    request(scope, Method::PUT, &["device-names", &id], Some(body)).await?;
                if (400..500).contains(&response.status) && response.status != 408 {
                    self.name_readback = false;
                }
                let body = ok_object(&response)?;
                let mut names = self.names.clone().unwrap_or_else(|| stored_names(scope));
                apply_name(&mut names, &id, &body)?;
                self.save_names(scope, names).await?;
                self.name_readback = false;
                Some(json!(self.names))
            }
            Operation::SyncInfo { id, force } => self.sync_info(scope, id, force).await,
            _ => None,
        }
    }

    async fn pull_names(&mut self, scope: &Scope) -> Option<()> {
        let response = request(scope, Method::GET, &["device-names"], None).await?;
        let names = parse_names(&ok_object(&response)?)?;
        self.save_names(scope, names).await?;
        self.name_readback = false;
        Some(())
    }

    async fn save_names(&mut self, scope: &Scope, names: Names) -> Option<()> {
        let api = scope.api.clone();
        let token = scope.token.clone();
        let account = scope.name.clone();
        let value = json!({
            "scope": names_scope(&account), "apiScope": scope.api_stamp(), "names": names
        })
        .to_string();
        let saved = tokio::task::spawn_blocking(move || {
            crate::ui_interface::with_profile_api(|current_api| {
                let expected = LocalConfig::option_values(ACCOUNT_KEYS);
                if current_api.trim().trim_end_matches('/') != api
                    || expected[0] != "Y"
                    || expected[1] != token
                    || device_http::account_name(&expected[2]) != account
                {
                    return Ok(false);
                }
                LocalConfig::update_options_if(
                    ACCOUNT_KEYS,
                    &expected,
                    &[(OPTION_MD_SYNCED_DEVICE_NAMES, value)],
                )
            })
        })
        .await
        .ok()?
        .ok()?;
        if !saved {
            return None;
        }
        self.names = Some(names);
        Some(())
    }

    async fn sync_info(&mut self, scope: &Scope, id: String, force: bool) -> Option<Value> {
        let mut details = None;
        if !id.is_empty() {
            let specs = tokio::task::spawn_blocking(crate::md_device_specs::json)
                .await
                .ok()?;
            let publication = (id, specs);
            if self.info_publication.as_ref() != Some(&publication) {
                let (id, specs) = &publication;
                if self.info_readback {
                    let rows = self.pull_info(scope).await?;
                    if let Ok(expected) = serde_json::from_str::<Value>(specs) {
                        if rows.get(id) == Some(&expected) {
                            self.info_publication = Some(publication.clone());
                        }
                    }
                    self.info_readback = false;
                    details = Some(rows);
                }
                if self.info_publication.as_ref() != Some(&publication) {
                    self.info_readback = true;
                    let response = request(
                        scope,
                        Method::PUT,
                        &["device-info", id],
                        Some(specs.clone()),
                    )
                    .await;
                    match response {
                        Some(response) if ok_object(&response).is_some() => {
                            self.info_publication = Some(publication);
                            self.info_readback = false;
                            details = None;
                        }
                        Some(response)
                            if (400..500).contains(&response.status) && response.status != 408 =>
                        {
                            self.info_readback = false;
                        }
                        _ => {}
                    }
                }
            }
        }
        if force
            || self
                .pulled_info_at
                .map_or(true, |at| at.elapsed() > PULL_EVERY)
        {
            details = self.pull_info(scope).await;
        }
        Some(details.unwrap_or(Value::Bool(false)))
    }

    async fn pull_info(&mut self, scope: &Scope) -> Option<Value> {
        let response = request(scope, Method::GET, &["device-info"], None).await?;
        let body = ok_object(&response)?;
        self.pulled_info_at = Some(Instant::now());
        parse_info(&body)
    }
}

fn names_scope(account: &str) -> String {
    format!(
        "{:x}",
        Sha256::digest(format!("mydesk-device-names:{account}"))
    )[..16]
        .to_owned()
}

fn stored_names(scope: &Scope) -> Names {
    let raw = LocalConfig::get_option(OPTION_MD_SYNCED_DEVICE_NAMES);
    cached_names(&raw, &names_scope(&scope.name), &scope.api_stamp())
}

fn cached_names(raw: &str, account: &str, api: &str) -> Names {
    let Ok(json) = serde_json::from_str::<Value>(raw) else {
        return Names::new();
    };
    if json["scope"] != account || json["apiScope"] != api {
        return Names::new();
    }
    json["names"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(id, name)| {
            let name = name
                .as_str()?
                .trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
            (!name.is_empty()).then(|| (id.clone(), name.to_owned()))
        })
        .collect()
}

fn parse_names(body: &Map<String, Value>) -> Option<Names> {
    body.get("names")?
        .as_object()?
        .iter()
        .map(|(id, row)| Some((id.clone(), row["name"].as_str()?.to_owned())))
        .collect()
}

fn apply_name(names: &mut Names, id: &str, body: &Map<String, Value>) -> Option<()> {
    if body.get("deleted").and_then(Value::as_bool) == Some(true) {
        names.remove(id);
    } else {
        names.insert(id.to_owned(), body.get("name")?.as_str()?.to_owned());
    }
    Some(())
}

fn parse_info(body: &Map<String, Value>) -> Option<Value> {
    let rows = body.get("devices")?.as_object()?;
    Some(Value::Object(
        rows.iter()
            .filter_map(|(id, row)| {
                let fields = row
                    .as_object()?
                    .iter()
                    .filter(|(_, value)| value.as_str().is_some_and(|value| !value.is_empty()))
                    .map(|(key, value)| (key.clone(), value.clone()))
                    .collect();
                Some((id.clone(), Value::Object(fields)))
            })
            .collect(),
    ))
}

fn ok_object(response: &Response) -> Option<Map<String, Value>> {
    if response.status != 200 {
        return None;
    }
    serde_json::from_slice(&response.body).ok()
}

async fn request(
    scope: &Scope,
    method: Method,
    path: &[&str],
    body: Option<String>,
) -> Option<Response> {
    let client = device_http::no_redirects()?;
    let request = client.request(method, scope.url(path)?);
    let request = match body {
        Some(body) => request.header(CONTENT_TYPE, "application/json").body(body),
        None => request,
    };
    device_http::exchange(scope, request, TIMEOUT, 4 * 1024 * 1024).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_metadata_matches_dart_names_and_specs() {
        let fixture: Value =
            serde_json::from_str(include_str!("device_metadata_fixtures.json")).unwrap();
        let value = |key: &str| fixture[key].as_object().unwrap();
        let mut names = parse_names(value("getNames")).unwrap();
        assert_eq!(json!(names), fixture["dartNames"]);
        apply_name(&mut names, "first", value("putName")).unwrap();
        apply_name(&mut names, "second", value("deleteName")).unwrap();
        assert_eq!(json!(names), fixture["dartAfterWrites"]);
        assert_eq!(
            parse_info(value("getInfo")),
            Some(fixture["dartInfo"].clone())
        );
        assert_eq!(
            parse_names(&Map::from_iter([("names".into(), json!({}))])),
            Some(Names::new())
        );
    }

    #[test]
    fn cached_synced_names_are_trimmed_and_use_the_original_account_and_api() {
        let cache = json!({"scope": "account", "apiScope": "original",
                           "names": {"peer": "  Alias  ", "empty": " ", "invalid": 5}})
        .to_string();
        assert_eq!(
            cached_names(&cache, "account", "original"),
            Names::from([("peer".to_owned(), "Alias".to_owned())])
        );
        assert!(cached_names(&cache, "account", "new").is_empty());
        assert!(cached_names(&cache, "other", "original").is_empty());
    }
}
