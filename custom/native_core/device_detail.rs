use super::Locale;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Deserialize)]
pub(super) struct Context {
    id: String,
    hero: Hero,
    tools: Vec<Value>,
    #[serde(rename = "moreMenu")]
    more_menu: Vec<Value>,
    sessions: Option<Value>,
    #[serde(rename = "swiftUI", default)]
    swift_ui: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Hero {
    platform: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    wallpaper: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    wallpaper_preview: Option<String>,
    online: bool,
    #[serde(rename = "self")]
    is_self: bool,
    connected: bool,
    can_wake: bool,
    waking: bool,
    caption: String,
    caption_error: bool,
}

#[derive(Deserialize)]
#[serde(
    tag = "id",
    content = "value",
    rename_all = "camelCase",
    deny_unknown_fields
)]
pub(super) enum Action {
    Enter,
    ShowWindow,
    Wake,
    Tool(String),
    More,
    MoreMenu(u64),
    Disconnect(String),
    DisconnectAll,
}

impl Context {
    pub(super) fn project(self, locale: Locale) -> Value {
        let tr = |key| locale.translate(key, &[]);
        let mut hero = json!(self.hero);
        hero["enter"] = json!(tr("进入桌面"));
        hero["connectedText"] = json!(tr("已建立远程连接"));
        hero["showWindow"] = json!(tr("显示远控窗口"));
        hero["selfText"] = json!(tr("这是本机，不能远程控制自己"));
        hero["powerTip"] = json!(tr(if self.hero.waking {
            "正在开机…"
        } else {
            "远程开机"
        }));
        let mut page = json!({
            "kind": "device", "id": self.id, "hero": hero, "tools": self.tools,
            "more": tr("更多工具"), "moreMenu": self.more_menu,
        });
        if let Some(sessions) = self.sessions {
            page["sessions"] = sessions;
        }
        if self.swift_ui {
            page["swiftUI"] = json!(true);
        }
        page
    }

    pub(super) fn accepts(&self, action: &Action) -> bool {
        let hero = &self.hero;
        match action {
            Action::Enter => hero.online && !hero.is_self && !hero.connected,
            Action::ShowWindow => hero.online && !hero.is_self && hero.connected,
            Action::Wake => !hero.online && !hero.is_self && hero.can_wake && !hero.waking,
            Action::Tool(id) => self
                .tools
                .iter()
                .any(|item| item["id"] == id.as_str() && item["enabled"] == true),
            Action::More => self.more_menu.is_empty(),
            Action::MoreMenu(id) => self
                .more_menu
                .iter()
                .any(|item| item["t"] == "item" && item["id"] == *id && item["enabled"] != false),
            Action::DisconnectAll => self
                .sessions
                .as_ref()
                .is_some_and(|s| s["allBusy"] == false),
            Action::Disconnect(id) => self.sessions.as_ref().is_some_and(|s| {
                s["allBusy"] == false
                    && s["groups"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .flat_map(|group| group["rows"].as_array().into_iter().flatten())
                        .any(|row| row["id"] == id.as_str() && row["busy"] == false)
            }),
        }
    }
}
