use base::config::keys::{OPTION_ACCESS_TOKEN, OPTION_MD_NATIVE_CORE, OPTION_USER_INFO};
use hbb_common::{
    config::{self, LocalConfig},
    sha2::{Digest, Sha256},
    tokio::{runtime::Handle, time},
};
use reqwest::{header, redirect::Policy, Client, ClientBuilder, RequestBuilder};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{net::IpAddr, sync::OnceLock, time::Duration};
use url::{Host, Url};

pub(super) const ACCOUNT_KEYS: [&str; 3] =
    [OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN, OPTION_USER_INFO];

static RUNTIME: OnceLock<Handle> = OnceLock::new();

pub(crate) fn start() {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y"
        && RUNTIME.set(Handle::current()).is_ok()
    {
        hbb_common::tokio::spawn(super::account_events::run());
        hbb_common::tokio::spawn(super::sessions::run());
        super::device_metadata::start();
    }
}

pub(super) fn runtime() -> Option<&'static Handle> {
    RUNTIME.get()
}

#[derive(PartialEq, Eq)]
pub(super) struct Scope {
    pub(super) api: String,
    pub(super) server: Url,
    pub(super) token: String,
    pub(super) name: String,
}

impl Scope {
    pub(super) fn read() -> Option<Self> {
        if config::is_disable_account() {
            return None;
        }
        crate::ui_interface::with_profile_api(|api| {
            let [enabled, token, cache] = LocalConfig::option_values(ACCOUNT_KEYS);
            if enabled != "Y" || token.is_empty() {
                return None;
            }
            let api = api.trim().trim_end_matches('/');
            let server = server(api)?;
            let name = account_name(&cache);
            Some(Self {
                api: api.to_owned(),
                server,
                token,
                name,
            })
        })
    }

    pub(super) fn stamp(&self) -> String {
        fingerprint(&[&self.api, &self.name, &self.token])
    }

    pub(super) fn api_stamp(&self) -> String {
        fingerprint(&[&self.api])
    }

    pub(super) fn current(&self) -> bool {
        Scope::read().as_ref() == Some(self)
    }

    pub(super) fn url(&self, path: &[&str]) -> Option<Url> {
        if path.iter().any(|segment| matches!(*segment, "." | "..")) {
            return None;
        }
        let mut url = self.server.clone();
        url.path_segments_mut()
            .ok()?
            .pop_if_empty()
            .extend(["api", "mydesk"])
            .extend(path);
        Some(url)
    }

    pub(super) async fn changed(previous: Option<&Self>) {
        // API options may change through IPC without a Dart user event.
        while Self::read().as_ref() == previous {
            time::sleep(Duration::from_secs(1)).await;
        }
    }
}

pub(crate) fn current_scope() -> String {
    Scope::read().map_or_else(String::new, |scope| scope.stamp())
}

pub(crate) fn current_api_scope() -> String {
    Scope::read().map_or_else(String::new, |scope| scope.api_stamp())
}

pub(super) fn account_name(cache: &str) -> String {
    #[derive(Deserialize)]
    struct CachedAccount {
        name: Option<String>,
    }

    serde_json::from_str::<CachedAccount>(cache)
        .ok()
        .and_then(|cache| cache.name)
        .unwrap_or_default()
}

pub(super) fn fingerprint(parts: &[&str]) -> String {
    let mut digest = Sha256::new();
    for part in parts {
        digest.update((part.len() as u64).to_le_bytes());
        digest.update(part);
    }
    format!("{:x}", digest.finalize())
}

fn server(api: &str) -> Option<Url> {
    let url = Url::parse(api).ok()?;
    let local = match url.host()? {
        Host::Domain(host) => host == "localhost",
        Host::Ipv4(address) => IpAddr::V4(address).is_loopback(),
        Host::Ipv6(address) => IpAddr::V6(address).is_loopback(),
    };
    let authority = api.split_once("://")?.1.split('/').next()?;
    (url.host_str() != Some("admin.rustdesk.com")
        && !authority.is_empty()
        && !authority.contains('@')
        && url.username().is_empty()
        && url.password().is_none()
        && url.query().is_none()
        && url.fragment().is_none()
        && (url.scheme() == "https" || (url.scheme() == "http" && local)))
        .then_some(url)
}

pub(super) fn client(policy: Policy) -> ClientBuilder {
    Client::builder()
        .use_native_tls()
        .redirect(policy)
        .referer(false)
        .retry(reqwest::retry::never())
        .pool_idle_timeout(Duration::from_secs(30))
        .gzip(true)
        .zstd(false)
}

pub(super) struct Response {
    pub(super) status: u16,
    pub(super) headers: header::HeaderMap,
    pub(super) body: Vec<u8>,
}

pub(super) fn no_redirects() -> Option<&'static Client> {
    static CLIENT: OnceLock<Option<Client>> = OnceLock::new();
    CLIENT
        .get_or_init(|| client(Policy::none()).build().ok())
        .as_ref()
}

pub(super) fn publish(event: &str, id: u64, scope: &str, value: Option<Value>) {
    let message = json!({"name": event, "requestId": id, "scope": scope, "value": value});
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, message.to_string());
}

impl Response {
    pub(super) fn header(&self, name: header::HeaderName) -> Option<&str> {
        self.headers.get(name)?.to_str().ok()
    }

    pub(super) fn json(&self) -> Option<Value> {
        serde_json::from_slice(&self.body).ok()
    }
}

pub(super) async fn exchange(
    scope: &Scope,
    request: RequestBuilder,
    timeout: Duration,
    limit: usize,
) -> Option<Response> {
    if !scope.current() {
        return None;
    }
    let request = request.bearer_auth(&scope.token).timeout(timeout);
    let response = request.send().await.ok()?;
    let response = read_response(response, limit).await?;
    scope.current().then_some(response)
}

pub(super) async fn read_response(
    mut response: reqwest::Response,
    limit: usize,
) -> Option<Response> {
    let status = response.status().as_u16();
    let headers = response.headers().clone();
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if chunk.len() > limit.saturating_sub(body.len()) {
            return None;
        }
        body.extend_from_slice(&chunk);
    }
    Some(Response {
        status,
        headers,
        body,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mydesk_transport_and_replies_are_scoped_to_api_account_and_token() {
        let make = |api: &str, name: &str, token: &str| Scope {
            api: api.to_owned(),
            server: server(api).unwrap(),
            name: name.to_owned(),
            token: token.to_owned(),
        };
        let scope = make("https://example.test/prefix", "fixture", "one");
        assert_eq!(
            scope.url(&["devices", "a/b", "wallpaper"]).unwrap().path(),
            "/prefix/api/mydesk/devices/a%2Fb/wallpaper"
        );
        for next in [
            make("https://example.test/other", "fixture", "one"),
            make("https://example.test/prefix", "other", "one"),
            make("https://example.test/prefix", "fixture", "two"),
        ] {
            assert!(scope != next);
            assert_ne!(scope.stamp(), next.stamp());
        }
        assert!(server("http://127.0.0.1:21114").is_some());
        assert!(server("http://[::1]:21114").is_some());
        for api in [
            "http://example.test",
            "https://@example.test",
            "https:///example.test",
            "https://admin.rustdesk.com",
            "https://example.test/?argument=1",
            "https://example.test/#fragment",
        ] {
            assert!(server(api).is_none());
        }
    }
}
