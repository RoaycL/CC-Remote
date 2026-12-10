use super::{
    devices::{is_this_device, platform_symbol},
    Status,
};
use base::config::keys::{
    OPTION_MD_ADD_DEVICE_BANNER_DISMISSED, OPTION_MD_COMPUTER_GROUP_COLLAPSED,
    OPTION_MD_MOBILE_GROUP_COLLAPSED,
};
use hbb_common::config::LocalConfig;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;

pub(super) const MAX_REPLY: usize = 1024 * 1024;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    self_id: String,
    self_peer: Option<Peer>,
    #[serde(default)]
    signed_in: bool,
    #[serde(default)]
    address_book: Vec<Peer>,
    favorites: Vec<Peer>,
    recent: Vec<Peer>,
    #[serde(default)]
    account: Vec<Peer>,
    #[serde(rename = "swiftUI")]
    swift_ui: bool,
    tip_dismissed: bool,
    #[serde(default)]
    persist_preferences: bool,
    computer_open: bool,
    mobile_open: bool,
    labels: Labels,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Peer {
    id: String,
    alias: String,
    hostname: String,
    platform: String,
    online: bool,
    file_transfer: bool,
    os_password_saved: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Labels {
    computer: String,
    mobile: String,
    unnamed: String,
    self_tag: String,
    connect: String,
    online: String,
    offline: String,
    tip_title: String,
    tip_body: String,
    close: String,
    empty_title: String,
    empty_hint: String,
    file_transfer: String,
    refresh: String,
    rename: String,
    info: String,
    os_password: String,
    os_password_saved: String,
    favorite: String,
    unfavorite: String,
    copy: String,
    delete: String,
}

#[derive(Deserialize, Serialize)]
#[serde(
    tag = "id",
    content = "value",
    rename_all = "lowercase",
    deny_unknown_fields
)]
pub(super) enum Action {
    Tip,
    Group(String),
    Open(String),
    Info(String),
    Connect(String),
    Menu(String, String),
}

pub(super) struct Page {
    pub(super) snapshot: Value,
    persist_preferences: bool,
}

struct Preference {
    key: &'static str,
    collapsed_or_dismissed: bool,
}

impl Preference {
    fn value(&self) -> &'static str {
        if self.collapsed_or_dismissed {
            "Y"
        } else {
            ""
        }
    }

    fn persist(&self) {
        // Duplicate clicks on the same revision request the same stored state.
        let stored = LocalConfig::get_option(self.key) == "Y";
        if stored != self.collapsed_or_dismissed {
            LocalConfig::set_option(self.key.to_owned(), self.value().to_owned());
        }
    }
}

impl Context {
    fn is_self(&self, id: &str) -> bool {
        if self.signed_in {
            id == self.self_id
        } else {
            is_this_device(id, &self.self_id)
        }
    }

    pub(super) fn project(&self) -> Result<Page, Status> {
        let mut seen = HashSet::new();
        let favorite_ids: HashSet<_> = self.favorites.iter().map(|p| &p.id).collect();
        let mut peers: Vec<_> = self
            .address_book
            .iter()
            .chain(&self.favorites)
            .chain(&self.recent)
            .chain(&self.account)
            .filter(|peer| {
                let id = if self.is_self(&peer.id) {
                    &self.self_id
                } else {
                    &peer.id
                };
                !id.is_empty() && seen.insert(id.as_str())
            })
            .collect();
        if !self.self_id.is_empty() {
            if let Some(i) = peers.iter().position(|peer| self.is_self(&peer.id)) {
                peers[..=i].rotate_right(1);
            } else if let Some(peer) = self.self_peer.as_ref().filter(|p| p.id == self.self_id) {
                peers.insert(0, peer);
            }
        }
        if !self.signed_in {
            peers.sort_by_key(|peer| !peer.online);
        }

        let (mut computers, mut mobiles) = (Vec::new(), Vec::new());
        let mut remaining = MAX_REPLY;
        for peer in peers {
            let row = self.row(peer, favorite_ids.contains(&peer.id));
            // Shared labels are copied into every row, so the input cap alone cannot bound this.
            remaining = remaining
                .checked_sub(row.to_string().len())
                .ok_or(Status::Invalid)?;
            let rows = if is_mobile(&peer.platform) {
                &mut mobiles
            } else {
                &mut computers
            };
            rows.push(row);
        }
        let labels = &self.labels;
        let groups: Vec<_> = [
            ("computer", &labels.computer, self.computer_open, computers),
            ("mobile", &labels.mobile, self.mobile_open, mobiles),
        ]
        .into_iter()
        .filter(|(_, _, _, rows)| !rows.is_empty())
        .map(|(kind, label, open, rows)| {
            json!({"id": kind, "label": label, "count": rows.len(), "open": open, "rows": rows})
        })
        .collect();
        let mut page = json!({
            "kind": "allDevices",
            "empty": {"title": labels.empty_title, "hint": labels.empty_hint},
            "groups": groups,
        });
        if !self.tip_dismissed {
            page["tip"] =
                json!({"title": labels.tip_title, "body": labels.tip_body, "close": labels.close});
        }
        if self.swift_ui {
            if !self.signed_in {
                page["useReportedPresence"] = json!(true);
            }
            page["swiftUI"] = json!({"connect": labels.connect, "online": labels.online, "offline": labels.offline});
        }
        Ok(Page {
            snapshot: page,
            persist_preferences: self.persist_preferences,
        })
    }

    fn row(&self, peer: &Peer, favorite: bool) -> Value {
        let labels = &self.labels;
        let is_self = self.is_self(&peer.id);
        let name = if !peer.alias.is_empty() {
            &peer.alias
        } else if !peer.hostname.is_empty() {
            &peer.hostname
        } else {
            &labels.unnamed
        };
        let mut row = json!({
            "id": peer.id, "name": name, "symbol": platform_symbol(&peer.platform), "self": is_self,
            "online": self.signed_in || peer.online, "canConnect": !is_self && peer.online, "tooltip": labels.info,
        });
        if is_self {
            row["tag"] = json!(labels.self_tag);
        }
        if self.swift_ui {
            if self.signed_in {
                row["useLocalName"] = json!(false);
            }
            let mut menu = json!({
                "refresh": labels.refresh, "rename": labels.rename, "info": labels.info,
                "fav": if favorite { &labels.unfavorite } else { &labels.favorite }, "copy": labels.copy,
            });
            if !is_self {
                menu["delete"] = json!(labels.delete);
                if peer.file_transfer {
                    menu["fileTransfer"] = json!(labels.file_transfer);
                }
                if let Some(saved) = peer.os_password_saved {
                    menu["os-password"] = json!(if saved {
                        &labels.os_password_saved
                    } else {
                        &labels.os_password
                    });
                }
            }
            row["menu"] = menu;
        }
        row
    }
}

impl Page {
    pub(super) fn activate(&self, action: &Action) -> Result<Value, Status> {
        self.validate(action)?;
        let mut reply = json!(action);
        if let Some(preference) = self.preference(action) {
            preference.persist();
            reply["preferenceReadback"] = json!(true);
        }
        Ok(reply)
    }

    fn preference(&self, action: &Action) -> Option<Preference> {
        if !self.persist_preferences {
            return None;
        }
        let (key, collapsed_or_dismissed) = match action {
            Action::Tip if self.snapshot.get("tip").is_some() => {
                (OPTION_MD_ADD_DEVICE_BANNER_DISMISSED, true)
            }
            Action::Group(kind) => {
                let key = match kind.as_str() {
                    "computer" => OPTION_MD_COMPUTER_GROUP_COLLAPSED,
                    "mobile" => OPTION_MD_MOBILE_GROUP_COLLAPSED,
                    _ => return None,
                };
                let group = self.snapshot["groups"]
                    .as_array()?
                    .iter()
                    .find(|group| group["id"] == kind.as_str())?;
                (key, group["open"].as_bool()?)
            }
            _ => return None,
        };
        Some(Preference {
            key,
            collapsed_or_dismissed,
        })
    }

    pub(super) fn validate(&self, action: &Action) -> Result<(), Status> {
        let groups = self.snapshot["groups"].as_array().into_iter().flatten();
        let visible_row = |id: &str| {
            groups
                .clone()
                .filter(|group| group["open"] == true)
                .flat_map(|group| group["rows"].as_array().into_iter().flatten())
                .find(|row| row["id"] == id)
        };
        let allowed = match action {
            Action::Tip => self.snapshot.get("tip").is_some(),
            Action::Group(kind) => groups.clone().any(|group| group["id"] == kind.as_str()),
            Action::Open(id) => visible_row(id).is_some_and(|row| row["self"] == false),
            Action::Info(id) => visible_row(id).is_some(),
            Action::Connect(id) => visible_row(id).is_some_and(|row| row["canConnect"] == true),
            Action::Menu(id, action) => visible_row(id).is_some_and(|row| {
                row["menu"].get(action).is_some()
                    && (action != "fileTransfer" || row["canConnect"] == true)
            }),
        };
        allowed.then_some(()).ok_or(Status::Invalid)
    }
}

fn is_mobile(platform: &str) -> bool {
    // Match Dart's simple lowercase and the ASCII boundaries around "ios".
    let platform: String = platform
        .chars()
        .map(|c| c.to_lowercase().next().unwrap_or(c))
        .collect();
    platform.contains("android")
        || platform.contains("iphone")
        || platform.contains("ipad")
        || platform
            .split(|c: char| !c.is_ascii_lowercase())
            .any(|word| word == "ios")
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Event, Status};
    use super::{Action, Context};
    use serde_json::{json, Value};

    #[test]
    fn signed_in_sidebar_and_all_devices_match_the_dart_merge() {
        let data: Value = serde_json::from_str(include_str!("directory_fixtures.json")).unwrap();
        let signed_in = &data["signedIn"];
        let mut inputs = fixture(true);
        inputs["signedIn"] = json!(true);
        inputs["selfId"] = json!("self");
        for key in ["addressBook", "favorites", "recent", "account"] {
            inputs[key] = signed_in[key].clone();
        }
        let context: Context = serde_json::from_value(inputs.clone()).unwrap();
        let page = context.project().ok().unwrap().snapshot;
        let computer = &page["groups"][0]["rows"];
        let ids = |rows: &Value| {
            json!(rows
                .as_array()
                .unwrap()
                .iter()
                .map(|row| &row["id"])
                .collect::<Vec<_>>())
        };
        assert_eq!(ids(computer), signed_in["expectedComputerRows"]);
        assert_eq!(
            ids(&page["groups"][1]["rows"]),
            signed_in["expectedMobileRows"]
        );
        assert_eq!(computer[1]["name"], "Book alias");
        assert_eq!(computer[1]["online"], true);
        assert_eq!(computer[1]["canConnect"], false);
        assert_eq!(computer[1]["menu"]["fav"], inputs["labels"]["unfavorite"]);
        assert_eq!(computer[1]["useLocalName"], false);
        assert_eq!(computer[0]["self"], true);
        for (key, value) in [
            ("locale", json!("en")),
            ("open", json!(true)),
            ("selected", json!("all")),
        ] {
            inputs[key] = value;
        }
        let sidebar: crate::native_core::devices::Context = serde_json::from_value(inputs).unwrap();
        assert_eq!(
            ids(&sidebar.project().1["items"]),
            signed_in["expectedSidebar"]
        );
    }

    const TIP_BODY: &str = "Install CC Remote on your other devices and sign in with the same account, or add devices to Favorites, for quick remote control and file transfer.";
    const EMPTY_HINT: &str = "No devices yet. Devices you've connected to, favorites and address book devices appear here.";

    fn peer(id: &str, alias: &str, host: &str, platform: &str, online: bool) -> Value {
        json!({"id": id, "alias": alias, "hostname": host, "platform": platform, "online": online,
               "fileTransfer": id != "self", "osPasswordSaved": null})
    }

    fn fixture(swift_ui: bool) -> Value {
        let mut favorite = peer("favorite", " Lab PC ", "Ignored", "Windows", false);
        favorite["osPasswordSaved"] = json!(true);
        let mut mac = peer("mac", "", "MacBook", "Mac OS", true);
        mac["osPasswordSaved"] = json!(false);
        mac["fileTransfer"] = json!(false);
        json!({
            "selfId": "self",
            "selfPeer": peer("self", "", "Synthetic self", "Mac OS", true),
            "favorites": [
                peer("phone", "", "Pixel", "ANDROID", false),
                peer("", "", "Missing ID", "Mac OS", true),
                favorite,
            ],
            "recent": [
                peer("favorite", "Recent copy", "", "Android", true),
                mac,
                peer("self", "Stored self", "", "Mac OS", true),
                peer("bios", "", "", "BIOS", false),
                peer("ios", "", "iPhone", "\u{0130}OS 17", true),
                peer("ipad", "", "Tablet", "iPad", true),
            ],
            "swiftUI": swift_ui, "tipDismissed": false, "computerOpen": true, "mobileOpen": false,
            "labels": {
                "computer": "Computers", "mobile": "Phones & tablets", "unnamed": "Remote device",
                "selfTag": "This device", "connect": "Connect", "online": "Online", "offline": "Offline",
                "tipTitle": "Add your other devices", "tipBody": TIP_BODY, "close": "Close",
                "emptyTitle": "No devices", "emptyHint": EMPTY_HINT,
                "fileTransfer": "File transfer", "refresh": "Refresh", "rename": "Rename",
                "info": "Device info", "osPassword": "Lock-screen password…",
                "osPasswordSaved": "Lock-screen password (saved)", "favorite": "Favorites",
                "unfavorite": "Remove from favorites", "copy": "Copy device ID", "delete": "Delete device",
            },
        })
    }

    fn event(op: &str, revision: u64, payload: Value) -> Event {
        serde_json::from_value(json!({"op": op, "revision": revision, "payload": payload})).unwrap()
    }

    #[test]
    fn preference_effects_match_dart_for_displayed_controls() {
        let cases: Value =
            serde_json::from_str(include_str!("all_devices_preference_fixtures.json")).unwrap();
        for case in cases.as_array().unwrap() {
            let mut inputs = fixture(false);
            inputs["persistPreferences"] = json!(true);
            inputs["tipDismissed"] = case["tipDismissed"].clone();
            inputs["computerOpen"] = case["computerOpen"].clone();
            inputs["mobileOpen"] = case["mobileOpen"].clone();
            let project = |inputs| {
                serde_json::from_value::<Context>(inputs)
                    .unwrap()
                    .project()
                    .unwrap()
            };
            let page = project(inputs.clone());
            let action: Action = serde_json::from_value(case["action"].clone()).unwrap();
            let effect = page
                .preference(&action)
                .map(|p| json!({"key": p.key, "value": p.value()}));
            assert_eq!(
                effect.unwrap_or(Value::Null),
                case["dart"],
                "{}",
                case["action"]
            );
            if case["dart"].is_null() {
                assert_eq!(page.activate(&action), Err(Status::Invalid));
            }
            inputs.as_object_mut().unwrap().remove("persistPreferences");
            assert!(project(inputs).preference(&action).is_none());
        }
    }

    #[test]
    fn swift_ui_projection_matches_dart_order_groups_and_menus() {
        let result = Controller::default()
            .event(event("all_devices_context", 7, fixture(true)))
            .unwrap();
        let page = &result["payload"];
        assert_eq!(result["op"], "snapshot");
        assert_eq!(result["revision"], 7);
        assert_eq!(page["kind"], "allDevices");
        assert_eq!(page["useReportedPresence"], true);
        assert_eq!(
            page["tip"],
            json!({
                "title": "Add your other devices", "body": TIP_BODY, "close": "Close",
            })
        );
        assert_eq!(
            page["swiftUI"],
            json!({"connect": "Connect", "online": "Online", "offline": "Offline"})
        );
        let groups = page["groups"].as_array().unwrap();
        assert_eq!(groups.len(), 2);
        let rows = |index: usize| groups[index]["rows"].as_array().unwrap();
        for (index, (id, label, open, count)) in [
            ("computer", "Computers", true, 4),
            ("mobile", "Phones & tablets", false, 3),
        ]
        .into_iter()
        .enumerate()
        {
            assert_eq!(
                groups[index],
                json!({"id": id, "label": label, "open": open, "count": count, "rows": rows(index)})
            );
            assert_eq!(rows(index).len(), count);
        }
        let expected = [
            (
                "self",
                "Stored self",
                "apple.logo",
                true,
                false,
                false,
                false,
                None,
            ),
            (
                "mac",
                "MacBook",
                "apple.logo",
                true,
                true,
                false,
                false,
                Some("Lock-screen password…"),
            ),
            (
                "favorite",
                " Lab PC ",
                "square.grid.2x2.fill",
                false,
                false,
                true,
                true,
                Some("Lock-screen password (saved)"),
            ),
            (
                "bios",
                "Remote device",
                "iphone",
                false,
                false,
                false,
                true,
                None,
            ),
            ("ios", "iPhone", "iphone", true, true, false, true, None),
            (
                "ipad",
                "Tablet",
                "square.grid.2x2.fill",
                true,
                true,
                false,
                true,
                None,
            ),
            (
                "phone",
                "Pixel",
                "candybarphone",
                false,
                false,
                true,
                true,
                None,
            ),
        ];
        for (row, (id, name, symbol, online, can_connect, favorite, file_transfer, password)) in
            rows(0).iter().chain(rows(1)).zip(expected)
        {
            let is_self = id == "self";
            let mut menu = json!({
                "refresh": "Refresh", "rename": "Rename", "info": "Device info", "copy": "Copy device ID",
                "fav": if favorite { "Remove from favorites" } else { "Favorites" },
            });
            if !is_self {
                menu["delete"] = json!("Delete device");
            }
            if file_transfer {
                menu["fileTransfer"] = json!("File transfer");
            }
            if let Some(password) = password {
                menu["os-password"] = json!(password);
            }
            let mut expected = json!({
                "id": id, "name": name, "symbol": symbol, "self": is_self, "online": online,
                "canConnect": can_connect, "tooltip": "Device info", "menu": menu,
            });
            if is_self {
                expected["tag"] = json!("This device");
            }
            assert_eq!(*row, expected);
        }
    }

    #[test]
    fn appkit_projection_matches_dart_empty_and_synthetic_self() {
        let mut inputs = fixture(false);
        inputs["selfId"] = json!("");
        let self_peer = inputs["selfPeer"].take();
        inputs["recent"] = json!([]);
        inputs["favorites"] = json!([]);
        inputs["tipDismissed"] = json!(true);
        let mut controller = Controller::default();
        let expected_empty = json!({"kind": "allDevices", "groups": [],
                                    "empty": {"title": "No devices", "hint": EMPTY_HINT}});
        let reply = controller
            .event(event("all_devices_context", 1, inputs.clone()))
            .unwrap();
        assert_eq!(reply["payload"], expected_empty);

        inputs["selfId"] = json!("self");
        inputs["selfPeer"] = self_peer;
        let mut expected_self = expected_empty;
        expected_self["groups"] = json!([{
            "id": "computer", "label": "Computers", "count": 1, "open": true,
            "rows": [{"id": "self", "name": "Synthetic self", "symbol": "apple.logo", "self": true,
                      "tag": "This device", "online": true, "canConnect": false, "tooltip": "Device info"}],
        }]);
        for (revision, online) in [(2, true), (3, false)] {
            inputs["selfPeer"]["online"] = json!(online);
            expected_self["groups"][0]["rows"][0]["online"] = json!(online);
            let reply = controller
                .event(event("all_devices_context", revision, inputs.clone()))
                .unwrap();
            assert_eq!(reply["payload"], expected_self);
        }
    }

    #[test]
    fn offline_self_moves_after_online_peers_on_the_next_report() {
        let mut controller = Controller::default();
        for (revision, online, ids, self_index) in [
            (1, true, ["s elf", "mac", "favorite", "bios"], 0),
            (2, false, ["mac", "s elf", "favorite", "bios"], 1),
        ] {
            let mut inputs = fixture(false);
            inputs["selfPeer"]["online"] = json!(online);
            inputs["recent"][2]["id"] = json!("s elf");
            inputs["recent"][2]["online"] = json!(online);
            inputs["recent"].as_array_mut().unwrap().push(peer(
                "self",
                "",
                "Duplicate self",
                "Mac OS",
                online,
            ));
            let reply = controller
                .event(event("all_devices_context", revision, inputs))
                .unwrap();
            let rows = reply["payload"]["groups"][0]["rows"].as_array().unwrap();
            assert_eq!(
                rows.iter()
                    .map(|row| row["id"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                ids,
            );
            assert_eq!(rows[self_index]["self"], true);
            assert_eq!(rows[self_index]["online"], online);
            assert_eq!(rows[self_index]["canConnect"], false);
        }
    }

    #[test]
    fn actions_require_the_current_visible_control() {
        let activate = |revision, action| event("all_devices_activate", revision, action);
        let mut controller = Controller::default();
        controller
            .event(event("all_devices_context", 7, fixture(true)))
            .unwrap();
        for action in [
            json!({"id": "tip"}),
            json!({"id": "group", "value": "mobile"}),
            json!({"id": "info", "value": "self"}),
            json!({"id": "open", "value": "favorite"}),
            json!({"id": "connect", "value": "mac"}),
            json!({"id": "menu", "value": ["favorite", "rename"]}),
            json!({"id": "menu", "value": ["favorite", "delete"]}),
        ] {
            assert_eq!(
                controller.event(activate(7, action.clone())).unwrap(),
                json!({"op": "page_action", "revision": 7, "payload": action}),
            );
        }
        for action in [
            json!({"id": "group", "value": "missing"}),
            json!({"id": "open", "value": "self"}),
            json!({"id": "info", "value": "ios"}),
            json!({"id": "info", "value": "missing"}),
            json!({"id": "connect", "value": "favorite"}),
            json!({"id": "menu", "value": ["favorite", "fileTransfer"]}),
            json!({"id": "menu", "value": ["mac", "fileTransfer"]}),
            json!({"id": "menu", "value": ["self", "delete"]}),
            json!({"id": "menu", "value": ["mac", "unknown"]}),
        ] {
            assert_eq!(controller.event(activate(7, action)), Err(Status::Invalid));
        }
        let mut appkit = fixture(false);
        appkit["tipDismissed"] = json!(true);
        controller
            .event(event("all_devices_context", 8, appkit))
            .unwrap();
        assert_eq!(
            controller.event(activate(7, json!({"id": "tip"}))),
            Err(Status::Stale)
        );
        assert_eq!(
            controller.event(activate(8, json!({"id": "tip"}))),
            Err(Status::Invalid)
        );
        assert_eq!(
            controller.event(activate(
                8,
                json!({"id": "menu", "value": ["mac", "rename"]})
            )),
            Err(Status::Invalid)
        );
    }

    #[test]
    fn oversized_snapshot_leaves_the_current_revision_available() {
        let mut controller = Controller::default();
        controller
            .event(event("all_devices_context", 7, fixture(true)))
            .unwrap();
        let mut oversized = fixture(true);
        oversized["labels"]["info"] = json!("i".repeat(128 * 1024));
        assert_eq!(
            controller.event(event("all_devices_context", 8, oversized)),
            Err(Status::Invalid)
        );
        let action = json!({"id": "info", "value": "mac"});
        assert_eq!(
            controller
                .event(event("all_devices_activate", 7, action.clone()))
                .unwrap(),
            json!({"op": "page_action", "revision": 7, "payload": action})
        );
        assert!(controller
            .event(event("all_devices_context", 8, fixture(true)))
            .is_ok());
    }
}
