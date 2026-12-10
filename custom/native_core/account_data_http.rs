use super::{
    can_fallback_to_raw_tcp, get_tcp_proxy_addr, key_exchange, md_profile_http::client,
    should_use_raw_tcp_for_api,
};
use crate::{get_key, hbbs_http::get_url_for_tls};
use hbb_common::{
    bytes::Bytes,
    config::{Config, CONNECT_TIMEOUT, READ_TIMEOUT},
    protobuf::Message,
    rendezvous_proto::{rendezvous_message, HeaderEntry, HttpProxyRequest, RendezvousMessage},
    socket_client, timeout,
    tls::{get_cached_tls_accept_invalid_cert, get_cached_tls_type, upsert_tls_cache, TlsType},
};
use reqwest::{header, Method};
use std::{io::Read, time::Duration};
use url::Url;

const MAX_REPLY: usize = 64 * 1024 * 1024;

pub(crate) struct Response {
    pub(crate) status: u16,
    pub(crate) body: String,
}

pub(crate) fn endpoint(api: &str, path: &[&str]) -> Option<Url> {
    let mut url = Url::parse(api.trim_end_matches('/')).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || path
            .iter()
            .any(|segment| matches!(*segment, "" | "." | ".."))
    {
        return None;
    }
    url.path_segments_mut()
        .ok()?
        .pop_if_empty()
        .push("api")
        .extend(path);
    Some(url)
}

pub(crate) async fn request(
    url: Url,
    method: Method,
    token: &str,
    body: Option<String>,
    address_book: bool,
    current: impl Fn() -> bool,
) -> Option<Response> {
    let mut bearer = header::HeaderValue::from_str(&format!("Bearer {token}")).ok()?;
    bearer.set_sensitive(true);
    let read = method == Method::GET || (method == Method::POST && body.is_none());
    let gzip = address_book && method == Method::GET;
    let empty_post = method == Method::POST && body.is_none();
    let proxy = || async {
        let tcp_addr = get_tcp_proxy_addr();
        if tcp_addr.is_empty() || !current() {
            return None;
        }
        let mut headers = vec![proxy_header("Authorization", bearer.to_str().ok()?)];
        if address_book {
            headers.push(proxy_header("Content-Type", "application/json"));
        }
        if gzip {
            headers.push(proxy_header("Accept-Encoding", "gzip"));
        }
        if empty_post {
            headers.push(proxy_header("Content-Length", "0"));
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
            req.path = match url.query() {
                Some(query) => format!("{}?{query}", url.path()),
                None => url.path().to_owned(),
            };
            req.headers = headers.into();
            req.body = body
                .as_ref()
                .map(|value| Bytes::copy_from_slice(value.as_bytes()))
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
                    let body = decode_proxy_body(&response.body)?;
                    Some(Response { status, body })
                }
                _ => None,
            }
        })
        .await
        .ok()
        .flatten()
    };

    if should_use_raw_tcp_for_api(url.as_str()) {
        return proxy().await;
    }
    let proxy_conf = Config::get_socks();
    let tls_url = get_url_for_tls(url.as_str(), &proxy_conf);
    let tls = get_cached_tls_type(tls_url).unwrap_or(TlsType::Rustls);
    let allow_invalid_cert = get_cached_tls_accept_invalid_cert(tls_url).unwrap_or(false);
    let client = client(tls, allow_invalid_cert, proxy_conf.as_ref())?;
    let mut request = client
        .request(method.clone(), url.clone())
        .header(header::AUTHORIZATION, bearer.clone())
        .timeout(Duration::from_secs(12));
    if address_book {
        request = request.header(header::CONTENT_TYPE, "application/json");
    }
    if gzip {
        request = request.header(header::ACCEPT_ENCODING, "gzip");
    }
    if empty_post {
        request = request.header(header::CONTENT_LENGTH, "0");
    }
    if let Some(body) = &body {
        request = request.body(body.clone());
    }
    if !current() {
        return None;
    }
    let mut response = match request.send().await {
        Ok(response) => response,
        Err(err) if (read || err.is_connect()) && can_fallback_to_raw_tcp(url.as_str()) => {
            return proxy().await;
        }
        Err(_) => return None,
    };
    upsert_tls_cache(tls_url, tls, allow_invalid_cert);
    let status = response.status().as_u16();
    if read && status >= 500 && can_fallback_to_raw_tcp(url.as_str()) {
        if let Some(response) = proxy().await {
            return Some(response);
        }
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if chunk.len() > MAX_REPLY - bytes.len() {
            return None;
        }
        bytes.extend_from_slice(&chunk);
    }
    Some(Response {
        status,
        body: String::from_utf8_lossy(&bytes).into_owned(),
    })
}

fn proxy_header(name: &str, value: &str) -> HeaderEntry {
    HeaderEntry {
        name: name.into(),
        value: value.into(),
        ..Default::default()
    }
}

fn decode_proxy_body(bytes: &[u8]) -> Option<String> {
    if bytes.starts_with(&[0x1f, 0x8b]) {
        let mut decoded = Vec::new();
        flate2::read::MultiGzDecoder::new(bytes)
            .take((MAX_REPLY + 1) as u64)
            .read_to_end(&mut decoded)
            .ok()?;
        return (decoded.len() <= MAX_REPLY)
            .then(|| String::from_utf8_lossy(&decoded).into_owned());
    }
    (bytes.len() <= MAX_REPLY).then(|| String::from_utf8_lossy(bytes).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn legacy_response_accepts_gzip_through_the_tcp_proxy() {
        let body = br#"{"data":"{\"peers\":[]}"}"#;
        let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        gzip.write_all(body).unwrap();
        assert_eq!(
            decode_proxy_body(&gzip.finish().unwrap()).unwrap(),
            std::str::from_utf8(body).unwrap()
        );
    }
}
