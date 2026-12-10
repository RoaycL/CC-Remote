use super::{
    account_data::{send, Data, Failure},
    address_book,
    profile::Scope,
};
use crate::common::md_account_data_http::{endpoint, Response};
use hbb_common::tokio;
use reqwest::Method;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    time::Duration,
};

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Action {
    Legacy,
    AddPeer,
    UpdatePeer,
    SyncPeers,
    DeletePeers,
    AddTag,
    RenameTag,
    UpdateTag,
    DeleteTags,
}

#[derive(Deserialize)]
pub(super) struct Edit {
    guid: Option<String>,
    action: Action,
    bodies: Vec<Value>,
}

#[derive(Clone, Copy)]
enum Access {
    Personal,
    Shared,
    Legacy,
}

#[derive(Default)]
pub(super) struct Writer {
    scope: String,
    legacy: bool,
    writable: HashMap<String, Access>,
    unread: HashSet<Option<String>>,
}

impl Writer {
    pub(super) fn set_scope(&mut self, scope: &str) {
        if self.scope != scope {
            *self = Self {
                scope: scope.to_owned(),
                ..Self::default()
            };
        }
    }

    pub(super) fn catalog(&mut self, catalog: &Value) {
        if catalog["legacy"] == true {
            self.legacy = true;
            self.writable.clear();
        } else if let Some(guid) = catalog["guid"].as_str() {
            self.legacy = false;
            self.writable.clear();
            self.writable.insert(guid.to_owned(), Access::Personal);
            if let Some(profiles) = catalog["profiles"].as_array() {
                for profile in profiles {
                    if matches!(profile["rule"].as_i64(), Some(2 | 3)) {
                        if let Some(guid) = profile["guid"].as_str() {
                            self.writable
                                .entry(guid.to_owned())
                                .or_insert(Access::Shared);
                        }
                    }
                }
            }
        }
    }

    pub(super) fn when_read(&mut self, guid: Option<&str>, readback: &Value) {
        if read_complete(guid, readback) {
            self.unread.retain(|key| key.as_deref() != guid);
        }
    }

    pub(super) async fn edit(&mut self, scope: &Scope, edit: Edit) -> Data {
        let guid = edit.guid.as_deref();
        let access = match guid {
            Some(guid) => self.writable.get(guid).copied(),
            None if self.legacy => Some(Access::Legacy),
            _ => None,
        };
        let Some(access) = access else {
            return Data::new(json!({"error": "No permission"}));
        };
        let (method, route) = route(edit.action);
        if matches!(edit.action, Action::Legacy) != guid.is_none() {
            return Data::new(json!({"error": "Invalid address book edit"}));
        }
        let mut path = route.to_vec();
        path.extend(guid);
        let Some(url) = endpoint(&scope.api, &path) else {
            return Data::new(json!({"error": "Invalid address book edit"}));
        };
        let error = if self.unread.contains(&edit.guid) {
            Some("Refresh the address book and try again".to_owned())
        } else {
            let write = async {
                let mut failure = None;
                for body in edit.bodies {
                    let body = request_body(edit.action, access, body);
                    let response =
                        send(scope, url.clone(), method.clone(), Some(body), true).await?;
                    if let Err(error) = mutation_result(response, edit.action) {
                        if !matches!(edit.action, Action::SyncPeers)
                            || matches!(error.status, Some(401 | 403))
                        {
                            return Err(error);
                        }
                        failure.get_or_insert(error);
                    }
                }
                failure.map_or(Ok(()), Err)
            };
            match tokio::time::timeout(Duration::from_secs(60), write).await {
                Ok(Ok(())) => None,
                Ok(Err(error)) => Some(error.message),
                Err(_) => Some("Address book update timed out".to_owned()),
            }
        };
        self.unread.insert(edit.guid.clone());
        let readback = tokio::time::timeout(Duration::from_secs(45), async {
            match guid {
                Some(guid) => address_book::book(scope, guid, false).await,
                None => address_book::legacy(scope, false).await,
            }
        })
        .await
        .map(|data| data.value)
        .unwrap_or(Value::Null);
        self.when_read(guid, &readback);
        let error = if self.unread.contains(&edit.guid) {
            error.or_else(|| Some("Unable to confirm the address book update".to_owned()))
        } else {
            error
        };
        Data::new(json!({
            "error": error,
            "readback": if read_complete(guid, &readback) { readback } else { Value::Null },
        }))
    }
}

fn read_complete(guid: Option<&str>, value: &Value) -> bool {
    if guid.is_none() {
        value["initialized"] == true && value["book"].is_object() || value["clear"] == true
    } else {
        value["error"].is_null() && value["peers"].is_array() && value["tags"].is_array()
    }
}

fn route(action: Action) -> (Method, &'static [&'static str]) {
    match action {
        Action::Legacy => (Method::POST, &["ab"]),
        Action::AddPeer => (Method::POST, &["ab", "peer", "add"]),
        Action::UpdatePeer | Action::SyncPeers => (Method::PUT, &["ab", "peer", "update"]),
        Action::DeletePeers => (Method::DELETE, &["ab", "peer"]),
        Action::AddTag => (Method::POST, &["ab", "tag", "add"]),
        Action::RenameTag => (Method::PUT, &["ab", "tag", "rename"]),
        Action::UpdateTag => (Method::PUT, &["ab", "tag", "update"]),
        Action::DeleteTags => (Method::DELETE, &["ab", "tag"]),
    }
}

fn request_body(action: Action, access: Access, mut body: Value) -> String {
    if matches!(action, Action::Legacy) {
        return json!({"data": body.to_string()}).to_string();
    }
    if matches!(
        action,
        Action::AddPeer | Action::UpdatePeer | Action::SyncPeers
    ) {
        if let Some(peer) = body.as_object_mut() {
            match access {
                Access::Personal => peer.remove("password"),
                Access::Shared => peer.remove("hash"),
                Access::Legacy => None,
            };
        }
    }
    body.to_string()
}

fn mutation_result(response: Response, action: Action) -> Result<(), Failure> {
    if response.status == 200 && response.body.is_empty() {
        return Ok(());
    }
    if matches!(action, Action::Legacy) {
        if response.status == 200 && response.body.eq_ignore_ascii_case("null") {
            return Ok(());
        }
        return address_book::success_map(&response).map(|_| ());
    }
    let message = serde_json::from_str::<Value>(&response.body)
        .ok()
        .filter(Value::is_object)
        .map(|value| {
            let error = &value["error"];
            error
                .as_str()
                .map_or_else(|| error.to_string(), str::to_owned)
        })
        .filter(|message| !message.is_empty())
        .unwrap_or_else(|| match (response.status, response.body.is_empty()) {
            (200, true) => "unknown error".to_owned(),
            (200, false) => response.body,
            (status, true) => format!("HTTP {status}"),
            (status, false) => format!("HTTP {status}, {}", response.body),
        });
    Err(Failure {
        status: Some(response.status),
        message,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_match_dart_methods_shapes_and_book_credentials() {
        let fixtures: Value =
            serde_json::from_str(include_str!("address_book_fixtures.json")).unwrap();
        for fixture in fixtures["writes"].as_array().unwrap() {
            let action: Action = serde_json::from_value(fixture["action"].clone()).unwrap();
            let access = match fixture["book"].as_str().unwrap() {
                "personal" => Access::Personal,
                "shared" => Access::Shared,
                _ => Access::Legacy,
            };
            let (method, path) = route(action);
            assert_eq!(method.as_str(), fixture["method"].as_str().unwrap());
            assert_eq!(path.join("/"), fixture["path"].as_str().unwrap());
            let body = request_body(action, access, fixture["body"].clone());
            let body: Value = serde_json::from_str(&body).unwrap();
            if matches!(action, Action::Legacy) {
                let nested = |body: &Value| {
                    serde_json::from_str::<Value>(body["data"].as_str().unwrap()).unwrap()
                };
                assert_eq!(nested(&body), nested(&fixture["expected"]));
            } else {
                assert_eq!(body, fixture["expected"]);
            }
        }
    }

    #[test]
    fn an_expired_write_is_an_error_and_a_partial_read_does_not_confirm_it() {
        let failure = mutation_result(
            Response {
                status: 401,
                body: String::new(),
            },
            Action::UpdatePeer,
        );
        assert_eq!(failure.err().unwrap().status, Some(401));
        assert!(!read_complete(
            Some("fixture"),
            &json!({"peers": [], "tags": [], "error": "HTTP 401"})
        ));
        assert!(read_complete(
            Some("fixture"),
            &json!({"peers": [], "tags": []})
        ));
        assert!(read_complete(
            None,
            &json!({"clear": true, "initialized": false})
        ));
    }
}
