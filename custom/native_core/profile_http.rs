use super::{
    can_fallback_to_raw_tcp, get_tcp_proxy_addr, key_exchange, should_use_raw_tcp_for_api,
};
use crate::{get_key, hbbs_http::get_url_for_tls};
use hbb_common::{
    bytes::Bytes,
    config::{Config, Socks5Server, CONNECT_TIMEOUT, READ_TIMEOUT},
    protobuf::Message,
    proxy::{Proxy, ProxyScheme},
    rendezvous_proto::{rendezvous_message, HeaderEntry, HttpProxyRequest, RendezvousMessage},
    socket_client, timeout,
    tls::{get_cached_tls_accept_invalid_cert, get_cached_tls_type, upsert_tls_cache, TlsType},
};
use reqwest::{header, redirect::Policy, Client, Method};
use serde_json::Value;
use std::time::Duration;
use url::Url;

#[path = "auth_http.rs"]
pub(crate) mod auth;

const MAX_REPLY: usize = 512 * 1024;

pub(super) fn client(
    tls: TlsType,
    allow_invalid_cert: bool,
    proxy: Option<&Socks5Server>,
) -> Option<Client> {
    let mut builder = Client::builder().no_proxy().redirect(Policy::none());
    builder = match tls {
        TlsType::Plain => builder,
        TlsType::NativeTls => builder.use_native_tls(),
        TlsType::Rustls => builder.use_rustls_tls(),
    };
    if let Some(proxy) = proxy {
        let proxy = Proxy::from_conf(proxy, None).ok()?;
        let address = match &proxy.intercept {
            ProxyScheme::Http { host, .. } => format!("http://{host}"),
            ProxyScheme::Https { host, .. } => format!("https://{host}"),
            ProxyScheme::Socks5 { addr, .. } => format!("socks5://{addr}"),
        };
        let mut setting = reqwest::Proxy::all(address).ok()?;
        if let Some(auth) = proxy.intercept.maybe_auth() {
            if !auth.username().is_empty() && !auth.password().is_empty() {
                setting = setting.basic_auth(auth.username(), auth.password());
            }
        }
        builder = builder.proxy(setting);
    }
    builder
        .danger_accept_invalid_certs(allow_invalid_cert)
        .build()
        .ok()
}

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
        timeout(CONNECT_TIMEOUT + READ_TIMEOUT, async {
            let mut conn = socket_client::connect_tcp(tcp_addr.as_str(), CONNECT_TIMEOUT)
                .await
                .ok()?;
            let key = get_key(true).await;
            if !key_exchange(&mut conn, &key, false).await.ok()?
                || !current()
                || get_tcp_proxy_addr() != tcp_addr
                || !can_fallback_to_raw_tcp(url.as_str())
            {
                return None;
            }
            let mut req = HttpProxyRequest::new();
            req.method = method.to_string();
            req.path = url.path().to_owned();
            req.headers = headers.into();
            req.body = body
                .as_ref()
                .map(|value| Bytes::from(value.to_string()))
                .unwrap_or_default();
            let mut message = RendezvousMessage::new();
            message.set_http_proxy_request(req);
            conn.send(&message).await.ok()?;
            let bytes = conn.next().await?.ok()?;
            let response = RendezvousMessage::parse_from_bytes(&bytes).ok()?;
            match response.union {
                Some(rendezvous_message::Union::HttpProxyResponse(response))
                    if response.error.is_empty() =>
                {
                    let status = u16::try_from(response.status).ok()?;
                    let text = if response.body.len() > MAX_REPLY {
                        String::new()
                    } else {
                        String::from_utf8_lossy(&response.body).into_owned()
                    };
                    Some((status, text))
                }
                _ => None,
            }
        })
        .await
        .ok()
        .flatten()
    };
    let url = url.as_str();
    if should_use_raw_tcp_for_api(url) {
        return proxy().await;
    }

    let proxy_conf = Config::get_socks();
    let tls_url = get_url_for_tls(url, &proxy_conf);
    let tls = get_cached_tls_type(tls_url).unwrap_or(TlsType::Rustls);
    let allow_invalid_cert = get_cached_tls_accept_invalid_cert(tls_url).unwrap_or(false);
    let client = client(tls, allow_invalid_cert, proxy_conf.as_ref())?;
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
