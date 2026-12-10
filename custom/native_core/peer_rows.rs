use serde_json::Value;
use url::Url;

pub(crate) const OWNED_PAGE_LIMIT: usize = 100;

pub(crate) fn build_peers_page_url(api_server: &str, page: usize) -> Result<String, String> {
    let base = api_server.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err("api server is not configured".to_owned());
    }
    let mut url = Url::parse(&format!("{base}/api/peers"))
        .map_err(|_| "invalid api server URL".to_owned())?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("invalid api server URL".to_owned());
    }
    let page = page.to_string();
    url.query_pairs_mut()
        .clear()
        // v2.7 reads page. RustDesk Pro uses current.
        .append_pair("page", &page)
        .append_pair("current", &page)
        .append_pair("pageSize", "100")
        .append_pair("accessible", "")
        .append_pair("status", "1");
    Ok(url.into())
}

pub(crate) fn map_platform(os: Option<&Value>, use_unknown_platform: bool) -> String {
    let field_owned;
    let field = match os {
        None | Some(Value::Null) => return String::new(),
        Some(Value::String(s)) => s.as_str(),
        Some(other) => {
            field_owned = other.to_string();
            field_owned.as_str()
        }
    };
    let first = field.split(" / ").next().unwrap_or_default();
    match first.to_lowercase().as_str() {
        "windows" => "Windows",
        "linux" => "Linux",
        "macos" => "Mac OS",
        "android" => "Android",
        _ if field.to_lowercase().contains("linux") => "Linux",
        _ if use_unknown_platform => first.trim(),
        _ => "",
    }
    .to_owned()
}

pub(crate) struct OwnedPage {
    pub(crate) total: i64,
    pub(crate) raw_count: usize,
    pub(crate) rows: Vec<Value>,
}

pub(crate) fn parse_owned_page(body: &str, username: &str) -> Option<OwnedPage> {
    let mut body: Value = serde_json::from_str(body).ok()?;
    let total = body["total"].as_i64()?;
    let Value::Array(mut rows) = body["data"].take() else {
        return None;
    };
    let raw_count = rows.len();
    rows.retain(|row| row["user_name"].as_str() == Some(username));
    Some(OwnedPage {
        total,
        raw_count,
        rows,
    })
}
