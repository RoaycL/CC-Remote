use super::{http, Failure, Reply};
use reqwest::header::{self, HeaderMap, HeaderValue};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use url::Url;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Fields {
    username: String,
    email: String,
    password: String,
    confirm_password: String,
    captcha_id: String,
    captcha: String,
}

fn endpoint(api: &str, requested: &str, submit: bool) -> Option<Url> {
    let path = if submit {
        "mydesk/auth/register"
    } else {
        "mydesk/auth/captcha"
    };
    let url = http::endpoint(api.trim(), path)?;
    let host = url.host_str()?;
    if host.strip_suffix('.').unwrap_or(host) == "admin.rustdesk.com"
        || url.port() == Some(0)
        || Url::parse(requested).ok()? != url
    {
        return None;
    }
    Some(url)
}

pub(super) async fn request(
    api: &str,
    requested: &str,
    fields: Option<Fields>,
    current: impl Fn() -> bool,
) -> Reply {
    let url = endpoint(api, requested, fields.is_some()).ok_or(Failure::Stale)?;
    let mut headers =
        HeaderMap::from_iter([(header::ACCEPT, HeaderValue::from_static("application/json"))]);
    let body = if let Some(fields) = fields {
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
        Some(serde_json::to_string(&fields).map_err(|_| Failure::Network)?)
    } else {
        None
    };
    let response = http::request(url, headers, body, false, current)
        .await
        .ok_or(Failure::Network)?;
    Ok(legacy_reply(response))
}

fn legacy_reply(response: http::Response) -> Value {
    json!({"result": "ok", "value": {
        "status": response.status,
        "retryAfter": response.retry_after,
        "body": String::from_utf8(response.body).unwrap_or_default(),
    }})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registration_retains_dart_wire_format_and_checks_the_effective_api() {
        let fixture: Value =
            serde_json::from_str(include_str!("registration_fixtures.json")).unwrap();
        for (submit, path) in [(false, "captchaPath"), (true, "registerPath")] {
            let path = fixture[path].as_str().unwrap();
            let api = fixture["api"].as_str().unwrap();
            let requested = format!("{api}{path}");
            assert_eq!(
                endpoint(api, &requested, submit).unwrap().as_str(),
                requested
            );
            assert!(endpoint(fixture["nextApi"].as_str().unwrap(), &requested, submit).is_none());
            let public = fixture["publicApi"].as_str().unwrap();
            assert!(endpoint(public, &format!("{public}{path}"), submit).is_none());
        }
        let fields: Fields = serde_json::from_value(fixture["fields"].clone()).unwrap();
        assert_eq!(serde_json::to_value(fields).unwrap(), fixture["fields"]);
        for case in fixture["responses"].as_array().unwrap() {
            let body = case["body"].to_string();
            let reply = legacy_reply(http::Response {
                status: case["status"].as_u64().unwrap() as u16,
                retry_after: case["retryAfter"].as_str().map(str::to_owned),
                body: body.as_bytes().to_vec(),
            });
            assert_eq!(
                reply["value"],
                json!({
                    "body": body, "status": case["status"], "retryAfter": case["retryAfter"],
                })
            );
        }
    }
}
