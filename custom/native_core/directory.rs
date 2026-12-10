use super::{
    account_data::{send, Data, Failure},
    address_book::{pages, strings},
    profile::Scope,
};
use crate::{
    common::md_account_data_http::endpoint,
    md_peer_rows::{build_peers_page_url, map_platform, parse_owned_page, OWNED_PAGE_LIMIT},
};
use hbb_common::{config::Group, tokio};
use reqwest::Method;
use serde_json::{json, Value};
use std::{collections::HashMap, time::Duration};
use url::Url;

pub(super) async fn load_cache(scope: &Scope) -> Data {
    let token = scope.token.clone();
    let stamp = scope.stamp();
    let cache = tokio::task::spawn_blocking(move || {
        let cache = Group::load();
        if cache.access_token != token
            || (!cache.md_native_scope.is_empty() && cache.md_native_scope != stamp)
        {
            return Value::Null;
        }
        json!({"device_groups": cache.device_groups, "users": cache.users, "peers": cache.peers})
    })
    .await;
    Data::new(cache.unwrap_or(Value::Null))
}

pub(super) async fn save_cache(scope: &Scope, mut data: Value) -> Data {
    let stamp = scope.stamp();
    let saved = tokio::task::spawn_blocking(move || {
        Scope::store_cache(&stamp, |scope| {
            let Some(cache) = data.as_object_mut() else {
                return Ok(());
            };
            cache.insert("access_token".into(), json!(scope.token));
            cache.insert("md_native_scope".into(), json!(stamp));
            Group::store_native(data.to_string())
        })
    })
    .await;
    Data::new(if matches!(saved, Ok(Ok(()))) {
        Value::Null
    } else {
        json!({"error": "Failed to save group cache"})
    })
}

fn named(row: &Value) -> Option<&str> {
    strings(row, &["name"]).then(|| row["name"].as_str().unwrap_or_default())
}

fn user_key(row: &Value) -> Option<&str> {
    strings(
        row,
        &["display_name", "avatar", "email", "note", "verifier"],
    )
    .then(|| named(row))
    .flatten()
}

fn peer_key(row: &Value) -> Option<&str> {
    if !strings(
        row,
        &["id", "user", "user_name", "device_group_name", "note"],
    ) || (!row["status"].is_null() && !row["status"].is_i64())
    {
        return None;
    }
    let info = &row["info"];
    if info.is_object() && !strings(info, &["username", "device_name"]) {
        return None;
    }
    Some(row["id"].as_str().unwrap_or_default())
}

fn peer_projection(row: &Value, owned: bool) -> Value {
    let info = &row["info"];
    json!({
        "id": row["id"],
        "loginName": row["user_name"],
        "username": info["username"],
        "platform": map_platform(info.get("os"), owned),
        "hostname": info["device_name"],
        "device_group_name": row["device_group_name"],
        "note": row["note"],
    })
}

fn accessible(api: &str, path: &[&str]) -> Option<Url> {
    let mut url = endpoint(api, path)?;
    url.query_pairs_mut()
        .append_pair("accessible", "")
        .append_pair("status", "1");
    Some(url)
}

pub(super) async fn groups(scope: &Scope, previous_status: u16) -> Data {
    groups_with(&scope.api, &scope.name, previous_status, |url| {
        send(scope, url, Method::GET, None, false)
    })
    .await
}

async fn groups_with<Fut>(
    api: &str,
    name: &str,
    previous_status: u16,
    mut fetch: impl FnMut(Url) -> Fut,
) -> Data
where
    Fut: std::future::Future<
        Output = Result<crate::common::md_account_data_http::Response, Failure>,
    >,
{
    let (mut groups, _, group_status) = pages(
        endpoint(api, &["device-group", "accessible"]),
        false,
        named,
        &mut fetch,
    )
    .await;
    let (mut users, user_failure, user_status) =
        pages(accessible(api, &["users"]), false, user_key, &mut fetch).await;
    let mut status = user_status.or(group_status).unwrap_or(previous_status);
    if let Some(failure) = user_failure {
        let message = if failure.message == "Admin required!"
            || failure.message.contains("ambiguous column name: status")
        {
            "upgrade_rustdesk_server_pro_to_{1.1.10}_tip".to_owned()
        } else {
            failure.message
        };
        return group_error(status, message);
    }
    let (peers, peer_failure, peer_status) =
        pages(accessible(api, &["peers"]), false, peer_key, fetch).await;
    status = peer_status.unwrap_or(status);
    if let Some(failure) = peer_failure {
        return group_error(status, failure.message);
    }
    groups.sort_by(|a, b| {
        a["name"]
            .as_str()
            .unwrap_or_default()
            .encode_utf16()
            .cmp(b["name"].as_str().unwrap_or_default().encode_utf16())
    });
    if let Some(pos) = users.iter().position(|user| user["name"] == name) {
        users[..=pos].rotate_right(1);
    }
    let peers: Vec<_> = peers
        .iter()
        .map(|row| peer_projection(row, false))
        .collect();
    Data::new(json!({
        "status": status, "device_groups": groups, "users": users, "peers": peers,
    }))
}

fn group_error(status: u16, message: String) -> Data {
    Data {
        value: json!({"status": status, "error": message}),
        expire: status == 401,
    }
}

pub(super) async fn owned(scope: &Scope) -> Data {
    let result = tokio::time::timeout(
        Duration::from_secs(115),
        owned_with(&scope.api, &scope.name, |url| {
            send(scope, url, Method::GET, None, false)
        }),
    )
    .await
    .unwrap_or_else(|_| Err(Failure::unavailable()));
    match result {
        Ok(peers) => Data::new(Value::Array(peers)),
        Err(error) => Data::new(json!({"status": error.status})),
    }
}

async fn owned_with<Fut>(
    api: &str,
    name: &str,
    mut fetch: impl FnMut(Url) -> Fut,
) -> Result<Vec<Value>, Failure>
where
    Fut: std::future::Future<
        Output = Result<crate::common::md_account_data_http::Response, Failure>,
    >,
{
    let mut seen = 0;
    let mut peers = Vec::new();
    let mut indexes = HashMap::new();
    if name.is_empty() {
        return Err(Failure::unavailable());
    }
    for page in 1..=OWNED_PAGE_LIMIT {
        let url = build_peers_page_url(api, page)
            .ok()
            .and_then(|url| Url::parse(&url).ok())
            .ok_or_else(Failure::unavailable)?;
        let response = fetch(url).await?;
        if response.status != 200 {
            return Err(Failure::status(response.status));
        }
        let page =
            parse_owned_page(&response.body, name).ok_or_else(|| Failure::decode(&response))?;
        seen += page.raw_count;
        for row in page.rows {
            let id = peer_key(&row).ok_or_else(|| Failure::decode(&response))?;
            if id.is_empty() {
                continue;
            }
            let peer =
                json!({"peer": peer_projection(&row, true), "info": row["info"].as_object()});
            if let Some(&i) = indexes.get(id) {
                peers[i] = peer;
            } else {
                indexes.insert(id.to_owned(), peers.len());
                peers.push(peer);
            }
        }
        if page.raw_count == 0 || seen >= page.total.max(0) as usize {
            break;
        }
    }
    Ok(peers)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::common::md_account_data_http::Response;
    use std::future::ready;

    fn fixtures() -> Value {
        serde_json::from_str(include_str!("directory_fixtures.json")).unwrap()
    }

    #[tokio::test]
    async fn owned_devices_match_dart_paging_and_admin_filter() {
        let fixtures = fixtures();
        let mut pages = fixtures["owned"]["pages"].as_array().unwrap().iter();
        let mut count = 0;
        let answer = owned_with(
            "https://fixture.invalid",
            fixtures["username"].as_str().unwrap(),
            |url| {
                count += 1;
                assert_eq!(
                    url.query().unwrap(),
                    format!("page={count}&current={count}&pageSize=100&accessible=&status=1"),
                );
                ready(Ok(Response {
                    status: 200,
                    body: pages.next().unwrap().to_string(),
                }))
            },
        )
        .await
        .ok()
        .unwrap();
        let summary: Vec<_> = answer
            .iter()
            .map(|row| {
                json!({
                    "id": row["peer"]["id"], "platform": row["peer"]["platform"],
                    "hostname": row["peer"]["hostname"], "memory": row["info"]["memory"],
                })
            })
            .collect();
        assert_eq!(json!(summary), fixtures["owned"]["expected"]);
        assert_eq!(count, 2);
    }

    #[tokio::test]
    async fn groups_match_dart_optional_access_sort_user_labels_and_empty_peers() {
        let fixtures = fixtures();
        let mut pages = fixtures["groups"]["pages"].as_array().unwrap().iter();
        let mut routes = Vec::new();
        let answer = groups_with(
            "https://fixture.invalid",
            fixtures["username"].as_str().unwrap(),
            200,
            |url| {
                routes.push(url.path().to_owned());
                let response = pages.next().unwrap();
                ready(Ok(Response {
                    status: response["status"].as_u64().unwrap() as u16,
                    body: response["body"].to_string(),
                }))
            },
        )
        .await;
        assert_eq!(answer.value, fixtures["groups"]["expected"]);
        assert_eq!(
            routes,
            [
                "/api/device-group/accessible",
                "/api/device-group/accessible",
                "/api/users",
                "/api/peers"
            ]
        );
    }
}
