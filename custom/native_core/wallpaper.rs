use super::device_http::{self, Response, Scope};
use base::config::keys::OPTION_MD_SHARE_WALLPAPER;
use hbb_common::{
    base64::{engine::general_purpose::STANDARD, Engine},
    config::{Config, LocalConfig},
    tokio::{self, sync::Semaphore, time},
};
use reqwest::header::{CONTENT_TYPE, IF_NONE_MATCH};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{sync::mpsc, time::Duration};

pub(crate) const EVENT: &str = "md-native-wallpaper";
const TIMEOUT: Duration = Duration::from_secs(15);
const MAX_JPEG: usize = 200 * 1024;
static LOADS: Semaphore = Semaphore::const_new(8);

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Operation {
    Get { etag: Option<String> },
    Delete,
}

#[derive(Deserialize)]
struct Request {
    scope: String,
    id: String,
    #[serde(flatten)]
    operation: Operation,
}

fn parse(raw: &str) -> Option<Request> {
    (raw.len() <= 4096)
        .then(|| serde_json::from_str::<Request>(raw).ok())
        .flatten()
        .filter(|request| !request.id.is_empty())
}

pub(crate) fn submit(id: u64, raw: &str) {
    let Some((runtime, request)) = device_http::runtime().zip(parse(raw)) else {
        device_http::publish(EVENT, id, "", None);
        return;
    };
    runtime.spawn(async move {
        let value = run(&request).await;
        device_http::publish(EVENT, id, &request.scope, value);
    });
}

// Session windows have separate Flutter streams. Their occasional cold-cache
// reads use the asynchronous FRB worker call and wait outside the GUI runtime.
pub(crate) fn session_image(raw: &str) -> String {
    let Some((runtime, request)) = device_http::runtime().zip(parse(raw)) else {
        return String::new();
    };
    if !matches!(request.operation, Operation::Get { etag: None }) {
        return String::new();
    }
    let Ok(permit) = LOADS.try_acquire() else {
        return String::new();
    };
    let (sender, receiver) = mpsc::sync_channel(1);
    let task = runtime.spawn(async move {
        let _permit = permit;
        let result = run_get(&request, None).await;
        let _ = sender.send(result.and_then(|value| value["jpeg"].as_str().map(str::to_owned)));
    });
    match receiver.recv_timeout(TIMEOUT + Duration::from_secs(1)) {
        Ok(value) => value.unwrap_or_default(),
        Err(_) => {
            task.abort();
            String::new()
        }
    }
}

async fn run(request: &Request) -> Option<Value> {
    match &request.operation {
        Operation::Get { etag } => {
            let _permit = LOADS.try_acquire().ok()?;
            run_get(request, etag.as_deref()).await
        }
        Operation::Delete => delete(request).await,
    }
}

async fn run_get(request: &Request, etag: Option<&str>) -> Option<Value> {
    let scope = scope_for(request)?;
    let client = device_http::no_redirects()?;
    let url = scope.url(&["devices", &request.id, "wallpaper"])?;
    let get = client.get(url);
    let get = match etag {
        Some(etag) => get.header(IF_NONE_MATCH, etag),
        None => get,
    };
    let response = tokio::select! {
        biased;
        _ = Scope::changed(Some(&scope)) => return None,
        response = device_http::exchange(&scope, get, TIMEOUT, MAX_JPEG) => response?,
    };
    image_reply(response)
}

fn scope_for(request: &Request) -> Option<Scope> {
    Scope::read().filter(|scope| !scope.name.is_empty() && scope.stamp() == request.scope)
}

fn image_reply(response: Response) -> Option<Value> {
    match response.status {
        304 | 404 => Some(json!({"status": response.status})),
        200 if response.header(CONTENT_TYPE) == Some("image/jpeg") && is_jpeg(&response.body) => {
            Some(json!({"status": 200, "jpeg": STANDARD.encode(response.body)}))
        }
        _ => None,
    }
}

fn is_jpeg(bytes: &[u8]) -> bool {
    (5..=MAX_JPEG).contains(&bytes.len())
        && bytes.starts_with(&[0xff, 0xd8, 0xff])
        && bytes.ends_with(&[0xff, 0xd9])
}

async fn delete(request: &Request) -> Option<Value> {
    let scope = scope_for(request)?;
    let id = match crate::ipc::get_config_async("id", 1_000).await {
        Ok(Some(id)) if !id.is_empty() => id,
        _ => tokio::task::spawn_blocking(Config::get_id).await.ok()?,
    };
    if id != request.id {
        return None;
    }
    let lock = time::timeout(TIMEOUT, async {
        loop {
            if !scope.current() || LocalConfig::get_option(OPTION_MD_SHARE_WALLPAPER) != "N" {
                return None;
            }
            match tokio::task::spawn_blocking(|| {
                crate::md_wake::try_lock(crate::md_wake::WALLPAPER_WRITE_LOCK)
            })
            .await
            .ok()?
            .ok()?
            {
                Some(lock) => return Some(lock),
                None => time::sleep(Duration::from_millis(100)).await,
            }
        }
    })
    .await
    .ok()??;
    let client = device_http::no_redirects()?;
    let url = scope.url(&["devices", &id, "wallpaper"])?;
    if LocalConfig::get_option(OPTION_MD_SHARE_WALLPAPER) != "N" {
        return None;
    }
    // Hold this lock until the response or timeout so the uploader observes
    // the same preference ordering even when sharing is re-enabled.
    let _lock = lock;
    let response = device_http::exchange(&scope, client.delete(url), TIMEOUT, MAX_JPEG).await?;
    Some(json!({"status": response.status}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use reqwest::header::{HeaderMap, HeaderValue};

    #[test]
    fn dart_wallpaper_acceptance_and_cache_decisions() {
        let cases: Value = serde_json::from_str(include_str!("wallpaper_fixtures.json")).unwrap();
        for case in cases.as_array().unwrap() {
            let body = STANDARD
                .decode(case["body"].as_str().unwrap_or_default())
                .unwrap();
            let mut headers = HeaderMap::new();
            if let Some(value) = case["type"].as_str() {
                headers.insert(CONTENT_TYPE, HeaderValue::from_str(value).unwrap());
            }
            let result = image_reply(Response {
                status: case["status"].as_u64().unwrap() as u16,
                headers,
                body,
            });
            assert_eq!(json!(result), case["dart"]);
        }
    }
}
