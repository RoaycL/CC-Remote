use super::{AuthBody, AuthResult, HbbHttpResponse, OidcAuthUrl, OidcSession};
use crate::common::md_profile_http::auth as http;
use hbb_common::{anyhow::anyhow, tokio, ResultType};
use reqwest::header::{self, HeaderMap, HeaderValue};
use serde::de::DeserializeOwned;
use std::sync::{Arc, RwLock};
use url::Url;

lazy_static::lazy_static! {
    pub(super) static ref SESSION: RwLock<OidcSession> = RwLock::new(OidcSession::new());
}

pub(crate) struct NativeOidc {
    current: Arc<dyn Fn(u64) -> bool + Send + Sync>,
    runtime: tokio::runtime::Handle,
}

impl NativeOidc {
    pub(crate) fn new(current: impl Fn(u64) -> bool + Send + Sync + 'static) -> Self {
        Self {
            current: Arc::new(current),
            runtime: tokio::runtime::Handle::current(),
        }
    }

    pub(super) fn is_current(&self, attempt: u64) -> bool {
        (self.current)(attempt)
    }

    pub(super) fn auth(
        &self,
        api: &str,
        op: &str,
        id: &str,
        uuid: &str,
        attempt: u64,
    ) -> ResultType<HbbHttpResponse<OidcAuthUrl>> {
        let url =
            http::endpoint(api, "oidc/auth").ok_or_else(|| anyhow!("Invalid auth response"))?;
        self.request(
            url,
            Some(OidcSession::auth_payload(api, op, id, uuid)),
            attempt,
        )
    }

    pub(super) fn query(
        &self,
        api: &str,
        code: &str,
        id: &str,
        uuid: &str,
        attempt: u64,
    ) -> ResultType<HbbHttpResponse<AuthBody>> {
        let mut url = http::endpoint(api, "oidc/auth-query")
            .ok_or_else(|| anyhow!("Invalid auth response"))?;
        url.query_pairs_mut()
            .extend_pairs([("code", code), ("id", id), ("uuid", uuid)]);
        self.request(url, None, attempt)
    }

    fn request<T: DeserializeOwned>(
        &self,
        url: Url,
        body: Option<String>,
        attempt: u64,
    ) -> ResultType<HbbHttpResponse<T>> {
        let current = self.current.clone();
        let mut headers = HeaderMap::new();
        if body.is_some() {
            headers.insert(
                header::CONTENT_TYPE,
                HeaderValue::from_static("application/json"),
            );
        }
        let (sender, receiver) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let _ = sender.send(
                http::request(url, headers, body, http::Route::Oidc, || current(attempt)).await,
            );
        });
        let response = receiver
            .blocking_recv()
            .ok()
            .flatten()
            .ok_or_else(|| anyhow!("Failed"))?;
        HbbHttpResponse::parse(&String::from_utf8_lossy(&response.body))
            .map_err(|_| anyhow!("Invalid auth response"))
    }
}

impl OidcSession {
    pub(crate) fn start_native(
        api: String,
        op: String,
        id: String,
        uuid: String,
        native: NativeOidc,
    ) -> Option<u64> {
        let mut session = SESSION.write().unwrap();
        if session.running {
            return None;
        }
        let attempt = session.start_auth_attempt();
        session.before_task();
        if std::thread::Builder::new()
            .spawn(move || {
                Self::auth_task(api, op, id, uuid, false, attempt, Some(native));
                let mut session = SESSION.write().unwrap();
                if session.is_current_auth_attempt(attempt) {
                    session.after_task();
                }
            })
            .is_err()
        {
            session.reset();
            return None;
        }
        Some(attempt)
    }

    pub(crate) fn cancel_native(attempt: u64) {
        let mut session = SESSION.write().unwrap();
        if session.is_current_auth_attempt(attempt) {
            session.cancel_auth_attempt();
            session.reset();
        }
    }

    pub(crate) fn native_result(attempt: u64) -> Option<AuthResult> {
        let mut session = SESSION.write().unwrap();
        session
            .is_current_auth_attempt(attempt)
            .then(|| AuthResult {
                state_msg: session.state_msg.to_owned(),
                failed_msg: session.failed_msg.clone(),
                url: session
                    .code_url
                    .as_ref()
                    .filter(|auth| {
                        matches!(auth.url.scheme(), "http" | "https")
                            && auth.url.username().is_empty()
                            && auth.url.password().is_none()
                    })
                    .map(|auth| auth.url.to_string()),
                auth_body: session.auth_body.take(),
            })
    }
}
