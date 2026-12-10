use super::{
    account_data::{send, Data, Failure},
    profile::Scope,
};
use crate::common::md_account_data_http::{endpoint, Response};
use hbb_common::{config::Ab, tokio};
use reqwest::Method;
use serde_json::{json, Map, Value};
use std::{collections::HashMap, future::Future};
use url::Url;

const PAGE_SIZE: u64 = 100;

pub(super) async fn load_cache(scope: &Scope) -> Data {
    let token = scope.token.clone();
    let stamp = scope.stamp();
    let entries = tokio::task::spawn_blocking(move || {
        let cache = Ab::load();
        (cache.access_token == token
            && (cache.md_native_scope.is_empty() || cache.md_native_scope == stamp))
            .then_some(cache.ab_entries)
    })
    .await;
    match entries {
        Ok(Some(entries)) => Data::new(json!(entries)),
        Ok(None) => Data::new(Value::Null),
        Err(_) => Data::new(json!({"error": "Failed to load address book cache"})),
    }
}

pub(super) async fn save_cache(scope: &Scope, entries: Vec<Value>) -> Data {
    let stamp = scope.stamp();
    let saved = tokio::task::spawn_blocking(move || {
        if let Some(scope) = Scope::read().filter(|scope| scope.stamp() == stamp) {
            Ab::store(
                json!({
                    "access_token": scope.token, "ab_entries": entries, "md_native_scope": stamp
                })
                .to_string(),
            );
        }
    })
    .await;
    Data::new(if saved.is_ok() {
        Value::Null
    } else {
        json!({"error": "Failed to save address book cache"})
    })
}

async fn read(scope: &Scope, url: Url) -> Result<Response, Failure> {
    send(scope, url, Method::POST, None, true).await
}

async fn post(scope: &Scope, path: &[&str]) -> Result<Response, Failure> {
    let url = endpoint(&scope.api, path).ok_or_else(Failure::unavailable)?;
    read(scope, url).await
}

pub(super) fn decode_map(response: &Response) -> Result<Map<String, Value>, Failure> {
    let map: Map<String, Value> =
        serde_json::from_str(&response.body).map_err(|_| Failure::decode(response))?;
    if let Some(error) = map.get("error") {
        return Err(Failure {
            status: Some(response.status),
            message: error
                .as_str()
                .map_or_else(|| error.to_string(), str::to_owned),
        });
    }
    Ok(map)
}

pub(super) fn success_map(response: &Response) -> Result<Map<String, Value>, Failure> {
    let map = decode_map(response)?;
    if response.status != 200 {
        return Err(Failure::status(response.status));
    }
    Ok(map)
}

fn expires(error: Option<&Failure>) -> bool {
    error.is_some_and(|error| error.status == Some(401))
}

pub(super) async fn catalog(scope: &Scope, settings: bool) -> Data {
    let personal = async {
        let response = post(scope, &["ab", "personal"]).await?;
        if response.status == 404 {
            return Ok(None);
        }
        match success_map(&response)?.remove("guid") {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(guid)) => Ok(Some(guid)),
            _ => Err(Failure::decode(&response)),
        }
    }
    .await;
    let guid = match personal {
        Ok(Some(guid)) => guid,
        Ok(None) => return Data::new(json!({"legacy": true})),
        Err(failure) => {
            return Data {
                expire: expires(Some(&failure)),
                value: json!({"error": failure.message}),
            }
        }
    };
    let mut failure = None;
    let mut limit = None;
    if settings {
        match post(scope, &["ab", "settings"]).await.and_then(|resp| {
            if resp.status == 404 {
                return Ok(None);
            }
            match success_map(&resp)?.remove("max_peer_one_ab") {
                None | Some(Value::Null) => Ok(Some(0)),
                Some(value) => value
                    .as_i64()
                    .map(Some)
                    .ok_or_else(|| Failure::decode(&resp)),
            }
        }) {
            Ok(value) => limit = value,
            Err(error) => failure = Some(error),
        }
    }
    if expires(failure.as_ref()) {
        return Data {
            value: Value::Null,
            expire: true,
        };
    }
    let url = endpoint(&scope.api, &["ab", "shared", "profiles"]);
    let (profiles, profile_failure, _) =
        pages(url, true, profile_key, |url| read(scope, url)).await;
    let failure = profile_failure.or(failure);
    Data {
        expire: expires(failure.as_ref()),
        value: json!({
            "guid": guid, "limit": limit, "profiles": profiles,
            "error": failure.map(|error| error.message),
        }),
    }
}

pub(super) async fn legacy(scope: &Scope, reset_on_unauthorized: bool) -> Data {
    let result = async {
        let url = endpoint(&scope.api, &["ab"]).ok_or_else(Failure::unavailable)?;
        let resp = send(scope, url, Method::GET, None, true).await?;
        decode_legacy(resp)
    }
    .await;
    match result {
        Ok(value) => Data::new(value),
        Err(error) => Data {
            expire: reset_on_unauthorized && expires(Some(&error)),
            value: json!({"error": error.message}),
        },
    }
}

fn decode_legacy(response: Response) -> Result<Value, Failure> {
    if response.body.eq_ignore_ascii_case("null") {
        return Ok(json!({"clear": true, "initialized": false}));
    }
    if response.body.is_empty() {
        return Ok(json!({"initialized": false}));
    }
    let map = decode_map(&response)?;
    let Some(data) = map.get("data") else {
        return Ok(json!({"initialized": false}));
    };
    let nested: Value =
        serde_json::from_str(data.as_str().ok_or_else(|| Failure::decode(&response))?)
            .map_err(|_| Failure::decode(&response))?;
    if !nested.is_null() && !nested.is_object() {
        return Err(Failure::decode(&response));
    }
    Ok(json!({
        "initialized": true, "book": nested,
        "limit": map.get("licensed_devices").and_then(Value::as_i64),
    }))
}

pub(super) async fn book(scope: &Scope, guid: &str, reset_on_unauthorized: bool) -> Data {
    let url = endpoint(&scope.api, &["ab", "peers"]).map(|mut url| {
        url.query_pairs_mut().append_pair("ab", guid);
        url
    });
    let (peers, peer_failure, peer_status) =
        pages(url, false, peer_key, |url| read(scope, url)).await;
    if reset_on_unauthorized && expires(peer_failure.as_ref()) {
        return Data {
            value: Value::Null,
            expire: true,
        };
    }
    let mut tags = Rows::default();
    let mut tag_status = None;
    let tag_result = async {
        let resp = post(scope, &["ab", "tags", guid]).await?;
        tag_status = Some(resp.status);
        let values: Vec<Value> =
            serde_json::from_str(&resp.body).map_err(|_| Failure::decode(&resp))?;
        if resp.status != 200 {
            return Err(Failure::status(resp.status));
        }
        tags.extend(values, tag_key)
            .map_err(|_| Failure::decode(&resp))
    }
    .await;
    let failure = tag_result.err().or(peer_failure);
    Data {
        expire: reset_on_unauthorized
            && failure.is_some()
            && tag_status.or(peer_status) == Some(401),
        value: json!({
            "peers": peers, "tags": tags.values,
            "error": failure.map(|error| error.message),
        }),
    }
}

#[derive(Default)]
struct Rows {
    values: Vec<Value>,
    indexes: HashMap<String, usize>,
}

impl Rows {
    fn extend(&mut self, values: Vec<Value>, key: fn(&Value) -> Option<&str>) -> Result<(), ()> {
        for row in values {
            let id = key(&row).ok_or(())?;
            if let Some(&index) = self.indexes.get(id) {
                self.values[index] = row;
            } else {
                self.indexes.insert(id.to_owned(), self.values.len());
                self.values.push(row);
            }
        }
        Ok(())
    }
}

pub(super) async fn pages<Fut: Future<Output = Result<Response, Failure>>>(
    url: Option<Url>,
    skip_404: bool,
    key: fn(&Value) -> Option<&str>,
    mut fetch: impl FnMut(Url) -> Fut,
) -> (Vec<Value>, Option<Failure>, Option<u16>) {
    let mut rows = Rows::default();
    let mut status = None;
    let result = async {
        let url = url.ok_or_else(Failure::unavailable)?;
        let mut total = 0;
        for page in 1u64.. {
            let mut url = url.clone();
            url.query_pairs_mut()
                .append_pair("current", &page.to_string())
                .append_pair("pageSize", &PAGE_SIZE.to_string());
            let resp = fetch(url).await?;
            status = Some(resp.status);
            if skip_404 && resp.status == 404 {
                return Ok(());
            }
            let mut body = success_map(&resp)?;
            if let Some(value) = body.remove("total") {
                if total == 0 {
                    total = value.as_i64().ok_or_else(|| Failure::decode(&resp))?;
                }
                if let Some(Value::Array(values)) = body.remove("data") {
                    rows.extend(values, key)
                        .map_err(|_| Failure::decode(&resp))?;
                }
            }
            if page * PAGE_SIZE >= total.max(0) as u64 {
                break;
            }
        }
        Ok(())
    }
    .await;
    (rows.values, result.err(), status)
}

pub(super) fn strings(value: &Value, fields: &[&str]) -> bool {
    value.is_object()
        && fields
            .iter()
            .all(|&key| value[key].is_null() || value[key].is_string())
}

fn profile_key(profile: &Value) -> Option<&str> {
    (strings(profile, &["name", "guid", "owner", "note"])
        && (profile["rule"].is_null() || profile["rule"].is_i64()))
    .then(|| profile["name"].as_str().unwrap_or_default())
}

fn peer_key(peer: &Value) -> Option<&str> {
    (strings(
        peer,
        &[
            "id",
            "hash",
            "password",
            "username",
            "hostname",
            "platform",
            "alias",
            "rdpPort",
            "rdpUsername",
            "loginName",
            "device_group_name",
        ],
    ) && (peer["tags"].is_null() || peer["tags"].is_array())
        && (peer["same_server"].is_null() || peer["same_server"].is_boolean()))
    .then(|| peer["id"].as_str().unwrap_or_default())
}

fn tag_key(tag: &Value) -> Option<&str> {
    (strings(tag, &["name"]) && tag["color"].is_i64())
        .then(|| tag["name"].as_str().unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::future::ready;

    #[test]
    fn legacy_read_preserves_dart_empty_and_nested_replies() {
        let fixtures: Value =
            serde_json::from_str(include_str!("address_book_fixtures.json")).unwrap();
        for fixture in fixtures["legacy"].as_array().unwrap() {
            let response = Response {
                status: 200,
                body: fixture["body"].as_str().unwrap().to_owned(),
            };
            assert_eq!(decode_legacy(response).ok().unwrap(), fixture["expected"]);
        }
    }

    #[tokio::test]
    async fn personal_or_shared_read_keeps_earlier_pages_after_a_failure() {
        let fixtures: Value =
            serde_json::from_str(include_str!("address_book_fixtures.json")).unwrap();
        let fixture = &fixtures["partial"];
        let mut replies = fixture["pages"].as_array().unwrap().iter();
        let mut query = Vec::new();
        let (peers, failure, _) = pages(
            Url::parse("https://fixture.invalid/api/ab/peers?ab=fixture%26book").ok(),
            false,
            peer_key,
            |url| {
                query.push(url.query().unwrap().to_owned());
                let page = replies.next().unwrap();
                ready(Ok(Response {
                    status: page["status"].as_u64().unwrap() as u16,
                    body: page["body"].to_string(),
                }))
            },
        )
        .await;
        assert_eq!(json!(peers), fixture["expected"]);
        assert_eq!(failure.unwrap().status, Some(403));
        assert_eq!(
            query,
            [
                "ab=fixture%26book&current=1&pageSize=100",
                "ab=fixture%26book&current=2&pageSize=100",
                "ab=fixture%26book&current=3&pageSize=100",
            ]
        );
    }
}
