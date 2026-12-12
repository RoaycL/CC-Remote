use super::{account, Locale, Status};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    title: String,
    window_title: Option<String>,
    captions: Option<Captions>,
    peer: Option<Peer>,
    account: account::Context,
    lock_available: bool,
    update_pending: bool,
    labels: Labels,
    locale: Option<Locale>,
    copy_peer_id: Option<String>,
    bootstrap_tools: Option<Vec<Value>>,
    ui_style: Option<String>,
}

#[derive(Deserialize)]
struct Captions {
    minimize: String,
    close: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Peer {
    online: bool,
    dim: bool,
    os_password_saved: Option<bool>,
    favorite: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Labels {
    refresh_devices: String,
    menu: String,
    settings: String,
    server: String,
    lock: String,
    update: String,
    new_version: String,
    about: String,
    online: String,
    offline: String,
    more: String,
    refresh: String,
    rename: String,
    info: String,
    os_password: String,
    os_password_saved: String,
    add_favorite: String,
    remove_favorite: String,
    copy: String,
    delete: String,
}

#[derive(Deserialize, Serialize)]
pub(super) struct Action {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<u64>,
}

pub(super) struct TopBar {
    pub(super) snapshot: Value,
    copy: Option<CopyPeerId>,
}

#[derive(Serialize)]
struct CopyPeerId {
    text: String,
    copied: String,
    failed: String,
}

impl TopBar {
    pub(super) fn activate(&self, action: Action) -> Value {
        if !action.enabled(&self.snapshot) {
            return json!({"rejected": true});
        }
        let is_copy = action.id == "peerMenu"
            && self.snapshot["bar"]["peerMenu"]
                .as_array()
                .is_some_and(|items| {
                    items.iter().any(|item| {
                        item["id"].as_u64() == action.value && item["symbol"] == "doc.on.doc"
                    })
                });
        let mut reply = json!(action);
        if let Some(copy) = self.copy.as_ref().filter(|_| is_copy) {
            reply["copyPeerId"] = json!(copy);
        }
        reply
    }
}

fn item(id: usize, label: &str, symbol: &str) -> Value {
    json!({"t": "item", "id": id, "label": label, "symbol": symbol})
}

fn peer_menu(peer: &Peer, labels: &Labels) -> Vec<Value> {
    let mut nodes = Vec::new();
    let mut push = |label, symbol| {
        let mut node = item(nodes.len(), label, symbol);
        node["enabled"] = json!(true);
        nodes.push(node);
    };
    push(&labels.refresh, "arrow.clockwise");
    push(&labels.rename, "pencil");
    push(&labels.info, "info.circle");
    if let Some(saved) = peer.os_password_saved {
        push(
            if saved {
                &labels.os_password_saved
            } else {
                &labels.os_password
            },
            "key",
        );
    }
    if peer.favorite {
        push(&labels.remove_favorite, "star.slash");
    } else {
        push(&labels.add_favorite, "star");
    }
    push(&labels.copy, "doc.on.doc");
    nodes.push(json!({"t": "sep"}));
    let mut delete = item(nodes.len(), &labels.delete, "trash");
    delete["enabled"] = json!(true);
    nodes.push(delete);
    nodes
}

impl Context {
    pub(super) fn load(self) -> Result<TopBar, Status> {
        if self.bootstrap_tools.is_some() {
            // Bootstrap supplied the tool cluster, including the recovery action.
            return Ok(self.with_account(Value::Null));
        }
        let mut account = self.account.snapshot()?;
        Ok(self.with_account(account["tool"].take()))
    }

    fn with_account(self, account: Value) -> TopBar {
        let mut snapshot = self.project(account);
        if let Some(tools) = self.bootstrap_tools {
            snapshot["tools"] = json!(tools);
        }
        let copy = self
            .locale
            .zip(self.copy_peer_id)
            .filter(|(_, id)| self.peer.is_some() && !id.is_empty() && !id.contains('\0'))
            .map(|(locale, text)| CopyPeerId {
                text,
                copied: locale.translate("已复制设备 ID", &[]).into_owned(),
                failed: locale.translate("操作失败", &[]).into_owned(),
            });
        TopBar { snapshot, copy }
    }

    fn project(&self, account: Value) -> Value {
        let labels = &self.labels;
        let mut bar = json!({"title": self.title});
        if let Some(captions) = &self.captions {
            bar["minimize"] = json!(captions.minimize);
            bar["close"] = json!(captions.close);
        }
        if let Some(peer) = &self.peer {
            let (status, label) = if peer.online {
                ("online", &labels.online)
            } else {
                ("offline", &labels.offline)
            };
            bar["status"] = json!(status);
            bar["statusText"] = json!(label);
            bar["dim"] = json!(peer.dim);
            bar["peerMenu"] = json!(peer_menu(peer, labels));
            bar["peerMenuTooltip"] = json!(labels.more);
        }

        let mut menu = vec![
            item(1, &labels.settings, "gearshape"),
            item(2, &labels.server, "server.rack"),
        ];
        if self.lock_available {
            menu.push(item(3, &labels.lock, "lock"));
        }
        menu.push(json!({"t": "sep"}));
        let mut update = item(4, &labels.update, "arrow.down.circle");
        if self.update_pending {
            update["hint"] = json!(labels.new_version);
        }
        menu.push(update);
        menu.push(item(5, &labels.about, "info.circle"));
        if let (Some(selected), Some(locale)) = (self.ui_style.as_deref(), self.locale) {
            for style in super::ui_style::DESKTOP.iter().filter(|s| s.id != selected) {
                menu.push(item(
                    usize::from(style.action),
                    &locale.translate(style.switch_label, &[]),
                    "rectangle.3.group",
                ));
            }
        }
        let mut menu_tool = json!({
            "id": "menu", "symbol": "line.3.horizontal", "tooltip": labels.menu, "menu": menu,
        });
        if self.update_pending {
            menu_tool["badge"] = json!(true);
        }
        let mut tools = vec![json!({
            "id": "refresh", "symbol": "arrow.clockwise", "tooltip": labels.refresh_devices,
        })];
        if !account.is_null() {
            tools.push(account);
        }
        tools.push(menu_tool);
        json!({"bar": bar, "tools": tools, "windowTitle": self.window_title})
    }
}

impl Action {
    fn enabled(&self, snapshot: &Value) -> bool {
        let menu = if self.id == "peerMenu" {
            &snapshot["bar"]["peerMenu"]
        } else {
            let Some(tool) = snapshot["tools"]
                .as_array()
                .and_then(|tools| tools.iter().find(|tool| tool["id"] == self.id))
            else {
                return false;
            };
            if tool.get("menu").is_none() {
                return self.value.is_none();
            }
            &tool["menu"]
        };
        self.value.is_some_and(|id| {
            menu.as_array().is_some_and(|nodes| {
                nodes.iter().any(|node| {
                    node["t"] == "item"
                        && node["id"].as_u64() == Some(id)
                        && node["enabled"] != false
                })
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn style_actions_only_target_other_layouts_in_the_current_menu() {
        let cases: Value = serde_json::from_str(include_str!("top_bar_fixtures.json")).unwrap();
        for case in cases.as_array().unwrap() {
            for selected in super::super::ui_style::DESKTOP {
                let mut input = case["input"].clone();
                input["locale"] = case["locale"].clone();
                input["uiStyle"] = json!(selected.id);
                let bar = serde_json::from_value::<Context>(input)
                    .unwrap()
                    .with_account(Value::Null);
                let choices = bar.snapshot["tools"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|t| t["id"] == "menu")
                    .unwrap()["menu"]
                    .as_array()
                    .unwrap();
                for target in super::super::ui_style::DESKTOP {
                    let value = u64::from(target.action);
                    let result = bar.activate(Action {
                        id: "menu".into(),
                        value: Some(value),
                    });
                    if target == selected {
                        assert_eq!(result, json!({"rejected": true}));
                    } else {
                        assert_eq!(result, json!({"id": "menu", "value": value}));
                        let label = choices.iter().find(|t| t["id"] == value).unwrap()["label"]
                            .as_str()
                            .unwrap();
                        if case["locale"] != "zhCN" {
                            assert_ne!(label, target.switch_label);
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn top_bar_matches_dart_and_actions_require_enabled_controls() {
        let cases: Value = serde_json::from_str(include_str!("top_bar_fixtures.json")).unwrap();
        for case in cases.as_array().unwrap() {
            let context: Context = serde_json::from_value(case["input"].clone()).unwrap();
            let expected = &case["dart"];
            // The existing account fixture tests the independent account projection.
            let account = expected["tools"]
                .as_array()
                .unwrap()
                .iter()
                .find(|tool| matches!(tool["id"].as_str(), Some("account" | "login")))
                .cloned()
                .unwrap_or(Value::Null);
            let projected = context.project(account);
            assert_eq!(&projected, expected, "{}", case["locale"]);

            let enabled = |id: &str, value| {
                Action {
                    id: id.to_owned(),
                    value,
                }
                .enabled(&projected)
            };
            let locale = case["locale"].as_str().unwrap();
            assert!(enabled("refresh", None));
            assert!(!enabled("refresh", Some(1)));
            assert_eq!(enabled("login", None), locale == "en");
            assert!(!enabled("account", Some(0)));
            assert_eq!(enabled("account", Some(2)), locale == "zhCN");
            assert_eq!(enabled("menu", Some(3)), locale == "en");
            assert!(enabled("menu", Some(5)));
            assert!(!enabled("menu", None));
            assert!(!enabled("other", Some(1)));
            assert_eq!(enabled("peerMenu", Some(0)), locale != "zhTW");
            assert_eq!(enabled("peerMenu", Some(5)), locale == "en");
            assert_eq!(enabled("peerMenu", Some(6)), locale == "zhCN");
            assert_eq!(enabled("peerMenu", Some(7)), locale == "en");
        }
    }

    #[test]
    fn peer_copy_effect_matches_dart_and_requires_the_copy_item() {
        let cases: Value = serde_json::from_str(include_str!("peer_copy_fixtures.json")).unwrap();
        let projections: Value =
            serde_json::from_str(include_str!("top_bar_fixtures.json")).unwrap();
        for case in cases.as_array().unwrap() {
            let mut input = projections[0]["input"].clone();
            input["locale"] = case["locale"].clone();
            input["copyPeerId"] = case["dart"]["text"].clone();
            if case["osPasswordMenu"] == false {
                input["peer"]
                    .as_object_mut()
                    .unwrap()
                    .remove("osPasswordSaved");
            }
            let choice = case["choice"].as_u64().unwrap();
            let activate = |input: Value, value| {
                serde_json::from_value::<Context>(input)
                    .unwrap()
                    .with_account(Value::Null)
                    .activate(Action {
                        id: "peerMenu".into(),
                        value: Some(value),
                    })
            };
            assert_eq!(
                activate(input.clone(), choice),
                json!({"id": "peerMenu", "value": choice, "copyPeerId": case["dart"]})
            );
            let mut bootstrap = input.clone();
            let tools = json!([{"id": "bootstrapHome", "tooltip": "Show main window"}]);
            bootstrap["bootstrapTools"] = tools.clone();
            let bar = serde_json::from_value::<Context>(bootstrap)
                .unwrap()
                .load()
                .unwrap();
            assert_eq!(bar.snapshot["windowTitle"], input["windowTitle"]);
            assert_eq!(bar.snapshot["tools"], tools);
            assert_eq!(
                bar.activate(Action {
                    id: "peerMenu".into(),
                    value: Some(choice)
                })["copyPeerId"],
                case["dart"]
            );
            assert_eq!(
                activate(input.clone(), 0),
                json!({"id": "peerMenu", "value": 0})
            );
            assert_eq!(
                activate(input.clone(), choice + 1),
                json!({"rejected": true})
            );
            input.as_object_mut().unwrap().remove("copyPeerId");
            assert_eq!(
                activate(input, choice),
                json!({"id": "peerMenu", "value": choice})
            );
        }
    }
}
