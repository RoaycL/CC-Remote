use super::{all_devices::MAX_REPLY, devices::platform_symbol, Status};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Deserialize)]
pub(super) struct Context {
    favorites: Vec<Peer>,
    #[serde(rename = "swiftUI")]
    swift_ui: bool,
    #[serde(rename = "showPresence")]
    show_presence: Option<bool>,
    labels: Labels,
}

#[derive(Deserialize)]
struct Peer {
    id: String,
    alias: String,
    hostname: String,
    platform: String,
    online: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Labels {
    add: String,
    connect: String,
    rename: String,
    remove: String,
    unnamed: String,
    empty_title: String,
    empty_hint: String,
    online: String,
    offline: String,
}

#[derive(Deserialize, Serialize)]
#[serde(
    tag = "id",
    content = "value",
    rename_all = "lowercase",
    deny_unknown_fields
)]
pub(super) enum Action {
    Add,
    Open(String),
    Connect(String),
    Menu { peer: String, choice: u64 },
}

pub(super) struct Page(pub(super) Value);

impl Context {
    pub(super) fn project(&self) -> Result<Page, Status> {
        let labels = &self.labels;
        let mut rows = Vec::with_capacity(self.favorites.len());
        let mut remaining = MAX_REPLY;
        for peer in &self.favorites {
            let name = if !peer.alias.is_empty() {
                &peer.alias
            } else if !peer.hostname.is_empty() {
                &peer.hostname
            } else {
                &labels.unnamed
            };
            let mut row = json!({
                "id": peer.id, "name": name, "symbol": platform_symbol(&peer.platform),
            });
            if self.show_presence.unwrap_or(true) {
                row["online"] = json!(peer.online);
            }
            remaining = remaining
                .checked_sub(row.to_string().len())
                .ok_or(Status::Invalid)?;
            rows.push(row);
        }
        let mut page = json!({
            "kind": "favorites",
            "add": labels.add,
            "connect": labels.connect,
            "menu": [
                {"t": "item", "id": 0, "label": labels.rename},
                {"t": "item", "id": 1, "label": labels.remove},
            ],
            "rows": rows,
            "empty": {"title": labels.empty_title, "hint": labels.empty_hint},
        });
        if self.swift_ui {
            page["swiftUI"] = json!({"online": labels.online, "offline": labels.offline});
        }
        Ok(Page(page))
    }
}

impl Page {
    pub(super) fn validate(&self, action: &Action) -> Result<(), Status> {
        let has_peer = |id: &str| {
            self.0["rows"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|row| row["id"] == id)
        };
        let allowed = match action {
            Action::Add => true,
            Action::Open(id) | Action::Connect(id) => has_peer(id),
            Action::Menu { peer, choice } => {
                has_peer(peer)
                    && self.0["menu"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .any(|item| item["id"] == *choice)
            }
        };
        allowed.then_some(()).ok_or(Status::Invalid)
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Event, Status};
    use serde_json::{json, Value};

    const EMPTY_HINT: &str =
        "Use “Add favorite” at the top right to keep devices you use often here";

    fn context(revision: u64, swift_ui: bool, favorites: Value) -> Event {
        serde_json::from_value(json!({
            "op": "favorites_context",
            "revision": revision,
            "payload": {
                "favorites": favorites,
                "swiftUI": swift_ui,
                "labels": {
                    "add": "Add favorite", "connect": "Connect", "rename": "Edit note",
                    "remove": "Remove from favorites", "unnamed": "Remote device",
                    "emptyTitle": "No favorite devices", "emptyHint": EMPTY_HINT,
                    "online": "Online", "offline": "Offline",
                },
            },
        }))
        .unwrap()
    }

    fn dart_report(rows: Value, swift_ui: bool) -> Value {
        let mut page = json!({
            "kind": "favorites",
            "add": "Add favorite",
            "connect": "Connect",
            "menu": [
                {"t": "item", "id": 0, "label": "Edit note"},
                {"t": "item", "id": 1, "label": "Remove from favorites"},
            ],
            "rows": rows,
            "empty": {"title": "No favorite devices", "hint": EMPTY_HINT},
        });
        if swift_ui {
            page["swiftUI"] = json!({"online": "Online", "offline": "Offline"});
        }
        page
    }

    #[test]
    fn projection_matches_dart_order_names_and_renderer_payloads() {
        let mut favorites = json!([
            {"id": "987654", "alias": "", "hostname": "", "platform": "", "online": false},
            {"id": "self", "alias": " Studio Mac ", "hostname": "ignored", "platform": "Mac OS", "online": true},
            {"id": "123456", "alias": "", "hostname": "Pixel", "platform": "ANDROID", "online": true},
        ]);
        let mut rows = json!([
            {"id": "987654", "name": "Remote device", "symbol": "square.grid.2x2.fill", "online": false},
            {"id": "self", "name": " Studio Mac ", "symbol": "apple.logo", "online": true},
            {"id": "123456", "name": "Pixel", "symbol": "candybarphone", "online": true},
        ]);
        let mut controller = Controller::default();
        for (revision, (swift_ui, self_online)) in
            [(false, true), (false, false), (true, true), (true, false)]
                .into_iter()
                .enumerate()
        {
            let revision = revision as u64 + 1;
            favorites[1]["online"] = json!(self_online);
            rows[1]["online"] = json!(self_online);
            assert_eq!(
                controller
                    .event(context(revision, swift_ui, favorites.clone()))
                    .unwrap(),
                json!({"op": "snapshot", "revision": revision, "payload": dart_report(rows.clone(), swift_ui)})
            );
        }
    }

    #[test]
    fn empty_projection_matches_dart() {
        let reply = Controller::default()
            .event(context(1, true, json!([])))
            .unwrap();
        assert_eq!(reply["payload"], dart_report(json!([]), true));
    }

    #[test]
    fn actions_require_current_revision_peer_and_menu_choice() {
        let mut controller = Controller::default();
        controller
            .event(context(
                7,
                false,
                json!([{"id": "987654", "alias": "", "hostname": "", "platform": "", "online": false}]),
            ))
            .unwrap();
        let activate = |revision, payload: &Value| {
            serde_json::from_value(json!({
                "op": "favorites_activate", "revision": revision, "payload": payload,
            }))
            .unwrap()
        };
        for payload in [
            json!({"id": "add"}),
            json!({"id": "open", "value": "987654"}),
            json!({"id": "connect", "value": "987654"}),
            json!({"id": "menu", "value": {"peer": "987654", "choice": 0}}),
            json!({"id": "menu", "value": {"peer": "987654", "choice": 1}}),
        ] {
            assert_eq!(
                controller.event(activate(7, &payload)),
                Ok(json!({"op": "page_action", "revision": 7, "payload": payload}))
            );
        }
        for payload in [
            json!({"id": "open", "value": "missing"}),
            json!({"id": "menu", "value": {"peer": "missing", "choice": 0}}),
            json!({"id": "menu", "value": {"peer": "987654", "choice": 2}}),
        ] {
            assert_eq!(
                controller.event(activate(7, &payload)),
                Err(Status::Invalid)
            );
        }
        controller.event(context(8, false, json!([]))).unwrap();
        let connect = json!({"id": "connect", "value": "987654"});
        assert_eq!(controller.event(activate(7, &connect)), Err(Status::Stale));
        assert_eq!(
            controller.event(activate(8, &connect)),
            Err(Status::Invalid)
        );
        assert!(controller.event(activate(8, &json!({"id": "add"}))).is_ok());
    }
}
