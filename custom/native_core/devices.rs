use super::{Locale, Status};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashSet;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    locale: Locale,
    selected: Option<String>,
    open: bool,
    self_id: String,
    #[serde(default)]
    pub(super) signed_in: bool,
    #[serde(default)]
    address_book: Vec<Peer>,
    favorites: Vec<Peer>,
    recent: Vec<Peer>,
    #[serde(default)]
    account: Vec<Peer>,
}

#[derive(Deserialize)]
struct Peer {
    id: String,
    alias: String,
    hostname: String,
    platform: String,
    online: bool,
    badge: u64,
}

pub(super) struct Section {
    open: bool,
    peer_ids: Vec<String>,
}

impl Context {
    pub(super) fn project(&self) -> (Section, Value) {
        let (title, all, default_name) = match self.locale {
            Locale::SimplifiedChinese => ("我的设备", "全部设备", "远程设备"),
            Locale::TraditionalChinese => ("我的裝置", "全部裝置", "遠端裝置"),
            Locale::English => ("My devices", "All devices", "Remote device"),
        };
        let selected = self.selected.as_deref();
        let mut seen = HashSet::new();
        let (online, offline): (Vec<_>, Vec<_>) = self
            .address_book
            .iter()
            .chain(&self.favorites)
            .chain(&self.recent)
            .chain(&self.account)
            .filter(|p| {
                let is_self = if self.signed_in {
                    p.id == self.self_id
                } else {
                    is_this_device(&p.id, &self.self_id)
                };
                !p.id.is_empty() && !is_self && seen.insert(p.id.as_str())
            })
            .partition(|p| p.online);
        let mut peer_ids = Vec::new();
        let mut items = Vec::new();
        for peer in online.into_iter().chain(offline).take(8) {
            let id = format!("device:{}", peer.id);
            let label = if !peer.alias.is_empty() {
                &peer.alias
            } else if !peer.hostname.is_empty() {
                &peer.hostname
            } else {
                default_name
            };
            let badge = peer.badge;
            let tooltip = match self.locale {
                Locale::SimplifiedChinese => format!("{badge} 个远程连接"),
                Locale::TraditionalChinese => format!("{badge} 個遠端連線"),
                Locale::English => format!("{badge} remote connections"),
            };
            items.push(json!({
                "id": id,
                "kind": "device",
                "label": label,
                "online": peer.online,
                "dim": !peer.online,
                "symbol": platform_symbol(&peer.platform),
                "fallback": "desktopcomputer",
                "selected": selected == Some(id.as_str()),
                "badge": badge,
                "badgeTooltip": tooltip,
            }));
            peer_ids.push(id);
        }
        items.push(json!({
            "id": "all", "kind": "grid", "label": all, "selected": selected == Some("all"),
        }));
        let section = Section {
            open: self.open,
            peer_ids,
        };
        let snapshot = json!({
            "id": "devices", "title": title, "symbol": "macbook.and.iphone",
            "fallback": "desktopcomputer", "open": self.open, "items": items,
        });
        (section, snapshot)
    }
}

impl Section {
    pub(super) fn action(&self, id: &str) -> Result<&'static str, Status> {
        if id == "devices" {
            return Ok("toggle");
        }
        if self.open && (id == "all" || self.peer_ids.iter().any(|peer_id| peer_id == id)) {
            return Ok("navigate");
        }
        Err(Status::Invalid)
    }
}

pub(super) fn is_this_device(id: &str, self_id: &str) -> bool {
    !self_id.is_empty() && id.bytes().filter(|&b| b != b' ').eq(self_id.bytes())
}

pub(super) fn platform_symbol(platform: &str) -> &'static str {
    // Dart uses simple lowercase, so dotted capital I becomes a single `i`.
    let platform: String = platform
        .chars()
        .map(|c| c.to_lowercase().next().unwrap_or(c))
        .collect();
    if platform.contains("mac") {
        "apple.logo"
    } else if platform.contains("ios") {
        "iphone"
    } else if platform.contains("android") {
        "candybarphone"
    } else if platform.contains("linux") {
        "terminal.fill"
    } else {
        "square.grid.2x2.fill"
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Event, Status};
    use serde_json::{json, Value};

    fn peer(
        id: &str,
        alias: &str,
        hostname: &str,
        platform: &str,
        online: bool,
        badge: u64,
    ) -> Value {
        json!({"id": id, "alias": alias, "hostname": hostname, "platform": platform,
               "online": online, "badge": badge})
    }

    fn fixture(revision: u64, open: bool) -> Value {
        json!({"op": "devices_context", "revision": revision, "payload": {
            "locale": "en", "selfId": "self", "open": open, "selected": "device:duplicate",
            "favorites": [
                peer("", "No ID", "", "Mac", true, 0),
                peer("s elf", "This Mac", "", "Mac", true, 0),
                peer("duplicate", "Favorite alias", "Unused", "Mac OS", false, 0),
                peer("duplicate", "Later favorite", "", "Android", true, 0),
                peer("phone", "", "iPhone", "\u{0130}OS", true, 2),
                peer("unnamed", "", "", "Unknown", false, 0),
            ],
            "recent": [
                peer("tablet", "", "Tablet", "ANDROID", true, 1),
                peer("duplicate", "Recent alias", "", "Android", true, 5),
                peer("self", "This Mac", "", "Mac", true, 0),
                peer("linux", "", "Linux", "LINUX", true, 0),
                peer("offline-a", "", "A", "Windows", false, 0),
                peer("windows", "", "Windows", "Windows", true, 0),
                peer("offline-b", "", "B", "Windows", false, 0),
                peer("truncated", "", "C", "Windows", false, 0),
            ],
        }})
    }

    fn event(value: Value) -> Event {
        serde_json::from_value(value).unwrap()
    }

    #[test]
    fn devices_matches_dart_precedence_order_and_limit() {
        let mut controller = Controller::default();
        let reply = controller.event(event(fixture(1, true))).unwrap();
        let section = &reply["payload"];
        assert_eq!(section["id"], "devices");
        assert_eq!(section["open"], true);
        assert_eq!(section["symbol"], "macbook.and.iphone");
        assert_eq!(section["fallback"], "desktopcomputer");
        let items = section["items"].as_array().unwrap();
        let expected = [
            ("phone", "iPhone", "iphone", true, 2),
            ("tablet", "Tablet", "candybarphone", true, 1),
            ("linux", "Linux", "terminal.fill", true, 0),
            ("windows", "Windows", "square.grid.2x2.fill", true, 0),
            ("duplicate", "Favorite alias", "apple.logo", false, 0),
            ("unnamed", "Remote device", "square.grid.2x2.fill", false, 0),
            ("offline-a", "A", "square.grid.2x2.fill", false, 0),
            ("offline-b", "B", "square.grid.2x2.fill", false, 0),
        ];
        assert_eq!(items.len(), expected.len() + 1);
        for (item, (id, label, symbol, online, badge)) in items.iter().zip(expected) {
            assert_eq!(
                *item,
                json!({"id": format!("device:{id}"), "kind": "device", "label": label,
                       "symbol": symbol, "fallback": "desktopcomputer", "online": online,
                       "dim": !online, "selected": id == "duplicate", "badge": badge,
                       "badgeTooltip": format!("{badge} remote connections")})
            );
        }
        assert_eq!(
            items[8],
            json!({"id": "all", "kind": "grid", "label": "All devices", "selected": false})
        );
        let mut offline_self = fixture(2, true);
        offline_self["payload"]["favorites"][1]["online"] = json!(false);
        offline_self["payload"]["recent"][2]["online"] = json!(false);
        assert_eq!(
            controller.event(event(offline_self)).unwrap()["payload"],
            *section
        );
    }

    #[test]
    fn devices_matches_dart_strings_and_all_selection() {
        let mut controller = Controller::default();
        for (i, (locale, title, all, unnamed, tooltip)) in [
            ("zhCN", "我的设备", "全部设备", "远程设备", "0 个远程连接"),
            ("zhTW", "我的裝置", "全部裝置", "遠端裝置", "0 個遠端連線"),
            (
                "en",
                "My devices",
                "All devices",
                "Remote device",
                "0 remote connections",
            ),
        ]
        .into_iter()
        .enumerate()
        {
            let reply = controller
                .event(event(
                    json!({"op": "devices_context", "revision": i + 1, "payload": {
                        "locale": locale, "selfId": "", "open": false, "selected": "all",
                        "favorites": [], "recent": [peer("unknown", "", "", "", false, 0)],
                    }}),
                ))
                .unwrap();
            let section = &reply["payload"];
            assert_eq!(section["title"], title);
            assert_eq!(section["open"], false);
            assert_eq!(section["items"][0]["label"], unnamed);
            assert_eq!(section["items"][0]["badgeTooltip"], tooltip);
            assert_eq!(section["items"][0]["selected"], false);
            assert_eq!(section["items"][1]["label"], all);
            assert_eq!(section["items"][1]["selected"], true);
        }
    }

    #[test]
    fn devices_actions_require_the_current_projected_section() {
        let mut controller = Controller::default();
        let activate = |revision, id| {
            event(json!({
                "op": "devices_activate", "revision": revision, "payload": {"id": id},
            }))
        };
        assert_eq!(controller.event(activate(7, "devices")), Err(Status::Stale));
        controller
            .event(event(json!({"op": "context", "revision": 1, "payload": {
                "locale": "en", "selected": "assist", "open": true,
            }})))
            .unwrap();
        controller.event(event(fixture(7, true))).unwrap();
        for id in ["all", "device:duplicate"] {
            assert_eq!(
                controller.event(activate(7, id)).unwrap(),
                json!({"op": "navigate", "revision": 7, "payload": {"id": id}})
            );
        }
        for id in [
            "device:self",
            "device:s elf",
            "device:",
            "device:truncated",
            "favorites",
        ] {
            assert_eq!(controller.event(activate(7, id)), Err(Status::Invalid));
        }
        controller.event(event(fixture(8, false))).unwrap();
        assert_eq!(controller.event(activate(8, "all")), Err(Status::Invalid));
        assert_eq!(
            controller.event(activate(7, "device:duplicate")),
            Err(Status::Stale)
        );
        assert_eq!(
            controller.event(event(fixture(7, true))),
            Err(Status::Stale)
        );
        assert_eq!(
            controller.event(activate(8, "devices")).unwrap(),
            json!({"op": "toggle", "revision": 8, "payload": {"id": "devices"}})
        );
        assert_eq!(
            controller
                .event(event(json!({"op": "activate", "revision": 1,
                                                "payload": {"id": "assist"}})))
                .unwrap(),
            json!({"op": "navigate", "revision": 1, "payload": {"id": "assist"}})
        );
    }
}
