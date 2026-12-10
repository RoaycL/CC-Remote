use super::{
    can_fallback_to_raw_tcp, get_tcp_proxy_addr, should_use_raw_tcp_for_api, tcp_proxy_exchange,
    HeaderEntry,
};
use crate::hbbs_http::{create_profile_http_client, get_url_for_tls};
use hbb_common::{
    config::Config,
    tls::{get_cached_tls_accept_invalid_cert, get_cached_tls_type, upsert_tls_cache, TlsType},
};
use reqwest::{header, Method};
use serde_json::Value;
use std::time::Duration;
use url::Url;

const MAX_REPLY: usize = 512 * 1024;

pub(crate) async fn request(
    api: &str,
    token: &str,
    path: &str,
    body: Option<Value>,
    write: bool,
    current: impl Fn() -> bool,
) -> Option<(u16, String)> {
    let url = Url::parse(&format!("{}/api/{path}", api.trim_end_matches('/'))).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let method = if body.is_some() {
        Method::POST
    } else {
        Method::GET
    };
    let mut bearer = header::HeaderValue::from_str(&format!("Bearer {token}")).ok()?;
    bearer.set_sensitive(true);
    let proxy = || async {
        let tcp_addr = get_tcp_proxy_addr();
        if tcp_addr.is_empty() || !current() {
            return None;
        }
        let mut headers = vec![HeaderEntry {
            name: "Authorization".into(),
            value: bearer.to_str().ok()?.into(),
            ..Default::default()
        }];
        if body.is_some() {
            headers.push(HeaderEntry {
                name: "Content-Type".into(),
                value: "application/json".into(),
                ..Default::default()
            });
        }
        let body = body.as_ref().map(Value::to_string).unwrap_or_default();
        let response = tcp_proxy_exchange(
            method.as_str(),
            tcp_addr,
            url.path().to_owned(),
            body.as_bytes(),
            headers,
        )
        .await
        .ok()?;
        if !response.error.is_empty() {
            return None;
        }
        let status = u16::try_from(response.status).ok()?;
        let text = if response.body.len() > MAX_REPLY {
            String::new()
        } else {
            String::from_utf8_lossy(&response.body).into_owned()
        };
        Some((status, text))
    };
    let url = url.as_str();
    if should_use_raw_tcp_for_api(url) {
        return proxy().await;
    }

    let proxy_conf = Config::get_socks();
    let tls_url = get_url_for_tls(url, &proxy_conf);
    let tls = get_cached_tls_type(tls_url).unwrap_or(TlsType::Rustls);
    let allow_invalid_cert = get_cached_tls_accept_invalid_cert(tls_url).unwrap_or(false);
    let client = create_profile_http_client(tls, allow_invalid_cert);
    let mut request = client
        .request(method.clone(), url)
        .header(header::AUTHORIZATION, bearer.clone())
        .timeout(Duration::from_secs(12));
    if let Some(body) = &body {
        request = request.json(body);
    }
    if !current() {
        return None;
    }
    let mut response = match request.send().await {
        Ok(response) => response,
        Err(err) => {
            // A failed connection never sent a write. Other failures require readback.
            return if (!write || err.is_connect()) && can_fallback_to_raw_tcp(url) {
                proxy().await
            } else {
                None
            };
        }
    };
    upsert_tls_cache(tls_url, tls, allow_invalid_cert);
    let status = response.status().as_u16();
    if !write && status >= 500 && can_fallback_to_raw_tcp(url) {
        if let Some(result) = proxy().await {
            return Some(result);
        }
    }
    let mut bytes = Vec::new();
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) if bytes.len() + chunk.len() <= MAX_REPLY => {
                bytes.extend_from_slice(&chunk)
            }
            Ok(None) => return Some((status, String::from_utf8_lossy(&bytes).into_owned())),
            _ => return Some((status, String::new())),
        }
    }
}
