use super::{
    can_fallback_to_raw_tcp, client, get_tcp_proxy_addr, key_exchange, should_use_raw_tcp_for_api,
};
use base::config::keys::OPTION_ENABLE_FLUTTER_HTTP_ON_RUST;
use hbb_common::{
    config::{self, Config, LocalConfig, CONNECT_TIMEOUT, READ_TIMEOUT},
    protobuf::Message,
    rendezvous_proto::{rendezvous_message, HeaderEntry, HttpProxyRequest, RendezvousMessage},
    socket_client, timeout,
    tls::{get_cached_tls_accept_invalid_cert, get_cached_tls_type, upsert_tls_cache, TlsType},
};
use reqwest::{header, Method};
use std::time::Duration;
use url::Url;

const MAX_REPLY: usize = 512 * 1024;

#[derive(PartialEq, Eq)]
pub(crate) enum Route {
    Configured,
    Oidc,
    PreviousApi,
}

pub(crate) struct Response {
    pub status: u16,
    pub body: Vec<u8>,
    pub retry_after: Option<String>,
}

pub(crate) fn endpoint(api: &str, path: &str) -> Option<Url> {
    let (_, authority_and_path) = api.split_once("://")?;
    let authority = authority_and_path.split('/').next()?;
    let base = Url::parse(api).ok()?;
    if authority.is_empty()
        || authority.contains('@')
        || api.contains('\\')
        || !matches!(base.scheme(), "http" | "https")
        || !base.has_host()
        || base.port() == Some(0)
        || base.query().is_some()
        || base.fragment().is_some()
    {
        return None;
    }
    Url::parse(&format!(
        "{}/api/{path}",
        base.as_str().trim_end_matches('/')
    ))
    .ok()
}

async fn tcp(
    url: &Url,
    method: &Method,
    headers: &header::HeaderMap,
    body: Option<&str>,
    current: &impl Fn() -> bool,
) -> Option<Response> {
    let target = get_tcp_proxy_addr();
    if target.is_empty() || !can_fallback_to_raw_tcp(url.as_str()) || !current() {
        return None;
    }
    let headers = headers
        .iter()
        .map(|(name, value)| {
            Some(HeaderEntry {
                name: name.to_string(),
                value: value.to_str().ok()?.to_owned(),
                ..Default::default()
            })
        })
        .collect::<Option<Vec<_>>>()?;
    timeout(CONNECT_TIMEOUT + READ_TIMEOUT, async {
        let mut conn = socket_client::connect_tcp(target.as_str(), CONNECT_TIMEOUT)
            .await
            .ok()?;
        let key = crate::get_key(true).await;
        if !key_exchange(&mut conn, &key, false).await.ok()?
            || !current()
            || get_tcp_proxy_addr() != target
            || !can_fallback_to_raw_tcp(url.as_str())
        {
            return None;
        }
        let mut request = HttpProxyRequest::new();
        request.method = method.to_string();
        request.path = url[url::Position::BeforePath..url::Position::AfterQuery].to_owned();
        request.headers = headers.into();
        request.body = body.unwrap_or_default().as_bytes().to_vec().into();
        let mut message = RendezvousMessage::new();
        message.set_http_proxy_request(request);
        conn.send(&message).await.ok()?;
        let bytes = conn.next().await?.ok()?;
        let response = RendezvousMessage::parse_from_bytes(&bytes).ok()?;
        let Some(rendezvous_message::Union::HttpProxyResponse(response)) = response.union else {
            return None;
        };
        if !response.error.is_empty() {
            return None;
        }
        Some(Response {
            status: u16::try_from(response.status).ok()?,
            body: if response.body.len() <= MAX_REPLY {
                response.body.to_vec()
            } else {
                Vec::new()
            },
            retry_after: response
                .headers
                .iter()
                .find(|header| header.name.eq_ignore_ascii_case("retry-after"))
                .map(|header| header.value.clone()),
        })
    })
    .await
    .ok()
    .flatten()
}

pub(crate) async fn request(
    url: Url,
    headers: header::HeaderMap,
    body: Option<String>,
    route: Route,
    current: impl Fn() -> bool,
) -> Option<Response> {
    let method = if body.is_some() {
        Method::POST
    } else {
        Method::GET
    };
    let proxy = Config::get_socks();
    let rust_transport = route == Route::Oidc
        || proxy.is_some()
        || config::option2bool(
            OPTION_ENABLE_FLUTTER_HTTP_ON_RUST,
            &LocalConfig::get_option(OPTION_ENABLE_FLUTTER_HTTP_ON_RUST),
        );
    // The rendezvous proxy sends a path and always forwards to its configured API.
    let allow_tcp = rust_transport && route != Route::PreviousApi;
    let use_tcp = || tcp(&url, &method, &headers, body.as_deref(), &current);
    if allow_tcp && should_use_raw_tcp_for_api(url.as_str()) {
        return use_tcp().await;
    }

    let tls_url = crate::hbbs_http::get_url_for_tls(url.as_str(), &proxy);
    let cached_tls = rust_transport
        .then(|| get_cached_tls_type(tls_url))
        .flatten();
    let invalid_cert =
        rust_transport && get_cached_tls_accept_invalid_cert(tls_url).unwrap_or(false);
    let mut tls = cached_tls.unwrap_or(if rust_transport {
        TlsType::Rustls
    } else {
        TlsType::NativeTls
    });
    let mut response = loop {
        let mut request = client(tls, invalid_cert, proxy.as_ref())?
            .request(method.clone(), url.clone())
            .headers(headers.clone())
            .timeout(Duration::from_secs(if rust_transport { 12 } else { 30 }));
        if let Some(body) = &body {
            request = request.body(body.clone());
        }
        if !current() {
            return None;
        }
        match request.send().await {
            Ok(response) => break response,
            Err(error)
                if rust_transport
                    && error.is_connect()
                    && cached_tls.is_none()
                    && matches!(tls, TlsType::Rustls) =>
            {
                tls = TlsType::NativeTls;
            }
            Err(error) => {
                return if allow_tcp && (method == Method::GET || error.is_connect()) {
                    use_tcp().await
                } else {
                    None
                };
            }
        }
    };
    if rust_transport {
        upsert_tls_cache(tls_url, tls, invalid_cert);
    }
    let status = response.status().as_u16();
    if allow_tcp && method == Method::GET && status >= 500 {
        if let Some(response) = use_tcp().await {
            return Some(response);
        }
    }
    let retry_after = response
        .headers()
        .get(header::RETRY_AFTER)
        .and_then(|header| header.to_str().ok())
        .map(str::to_owned);
    let mut bytes = Vec::new();
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) if bytes.len() + chunk.len() <= MAX_REPLY => {
                bytes.extend_from_slice(&chunk)
            }
            Ok(None) => break,
            _ => {
                bytes.clear();
                break;
            }
        }
    }
    Some(Response {
        status,
        body: bytes,
        retry_after,
    })
}
