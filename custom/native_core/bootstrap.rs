use super::{
    account, assist_page, device_detail, incoming, locale::Locale, lock_cover, port_forward,
    service_notice, Context, Selection, Status,
};
use serde::Deserialize;
use serde_json::{json, Value};

pub(crate) fn encode_launch_query(value: &str) -> String {
    url::form_urlencoded::byte_serialize(value.as_bytes()).collect()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Request {
    locale: Locale,
    windows: bool,
    incoming_only: bool,
    locked: bool,
    unlocking: bool,
    unlock_failed: bool,
    assist: Option<assist_page::Context>,
    #[serde(default)]
    assist_revision: u64,
    assist_action: Option<assist_page::Action>,
    incoming: Option<incoming::Context>,
    incoming_clock: Option<incoming::Clock>,
    service_notice: Option<service_notice::Context>,
    #[serde(default)]
    account_open: bool,
    #[serde(default)]
    devices: Option<DevicesRoute>,
    #[serde(default)]
    port_forward_peers: Vec<String>,
    port_forward_command: Option<port_forward::Command>,
    detail: Option<device_detail::Context>,
    detail_action: Option<device_detail::Action>,
    #[serde(default)]
    settings_available: bool,
    #[serde(default)]
    lock_available: bool,
    #[serde(default)]
    update_pending: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DevicesRoute {
    page: Page,
    assist_open: bool,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
enum Page {
    Assist,
    AllDevices,
    Favorites,
    Device,
    PortForward,
}

impl Request {
    pub(super) fn project(self) -> Result<Value, Status> {
        if let Some(command) = self.port_forward_command {
            return if !self.locked
                && !self.incoming_only
                && !self.account_open
                && self
                    .devices
                    .is_some_and(|route| route.page == Page::PortForward)
                && !self
                    .incoming
                    .as_ref()
                    .is_some_and(incoming::Context::is_covering)
                && self
                    .port_forward_peers
                    .iter()
                    .any(|id| id == command.peer_id())
            {
                Ok(port_forward::execute(command))
            } else {
                Err(Status::Invalid)
            };
        }
        let tool = if self.locked
            || self.incoming_only
            || self.assist_action.is_some()
            || self.detail_action.is_some()
        {
            Value::Null
        } else {
            account::Context::bootstrap_tool(self.locale)?
        };
        self.with_account(tool)
    }

    fn with_account(self, tool: Value) -> Result<Value, Status> {
        let tr = |source| self.locale.translate(source, &[]);
        if let Some(action) = self.detail_action {
            let accepted = !self.locked
                && !self.incoming_only
                && !self.account_open
                && self.devices.is_some_and(|route| route.page == Page::Device)
                && !self
                    .incoming
                    .as_ref()
                    .is_some_and(incoming::Context::is_covering)
                && self.detail.is_some_and(|detail| detail.accepts(&action));
            return Ok(json!(accepted));
        }
        if let Some(action) = self.assist_action {
            let accepted = !self.locked
                && !self.account_open
                && self
                    .devices
                    .as_ref()
                    .map_or(true, |route| route.page == Page::Assist)
                && self.assist_revision > 0
                && !self
                    .incoming
                    .as_ref()
                    .is_some_and(incoming::Context::is_covering)
                && (!self.incoming_only || !action.is_connect())
                && self
                    .assist
                    .is_some_and(|assist| assist.project().0.accepts(&action));
            return Ok(json!(accepted));
        }
        if self.locked {
            let brand = tr("CC远程");
            let cover = lock_cover::Context::bootstrap(
                self.unlocking,
                self.unlock_failed,
                tr("已安全锁定").into_owned(),
                self.locale.translate(
                    "{0} 已锁定，解锁前无法在本机操作。远程连接服务仍在运行，不影响他人连接本机。",
                    &[brand.as_ref()],
                ).into_owned(),
                tr("解锁").into_owned(),
                tr("解锁未成功，请重试").into_owned(),
            );
            let key = if self.windows { "page" } else { "full" };
            let mut report = json!({
                "on": true,
                "hideFlutter": true,
                "appName": brand,
                "sections": [],
                "bar": {"minimize": tr("最小化"), "close": tr("关闭")},
                "tools": [],
            });
            report[key] = cover;
            return Ok(report);
        }

        if self.assist_revision == 0 {
            return Err(Status::Invalid);
        }
        let menu = self.menu();
        let mut page = Value::Null;
        if let Some(assist) = self.assist {
            page = assist.project().1;
            page["nativeCoreAssistRevision"] = json!(self.assist_revision);
            page["bootstrapAssist"] = json!(true);
            if self.incoming_only {
                if let Some(fields) = page.as_object_mut() {
                    fields.remove("partner");
                }
            }
        }
        let mut report = shell(self.locale);
        report["bar"]["minimize"] = json!(tr("最小化"));
        report["bar"]["close"] = json!(tr("关闭"));
        let account_open = self.account_open && tool["id"] == "account";
        if let Some(route) = self.devices.filter(|_| !self.incoming_only) {
            let selected = if account_open {
                Selection::Other
            } else {
                match route.page {
                    Page::Assist => Selection::Assist,
                    Page::Favorites => Selection::Favorites,
                    _ => Selection::Other,
                }
            };
            report["sections"][0] = Context {
                locale: self.locale,
                selected,
                open: route.assist_open,
            }
            .section();
            if !account_open {
                match route.page {
                    Page::AllDevices => {
                        report["bar"]["title"] = json!(tr("全部设备"));
                        page = json!({"kind": "allDevices"});
                    }
                    Page::Favorites => {
                        report["bar"]["title"] = json!(tr("收藏设备"));
                        page = json!({"kind": "favorites"});
                    }
                    Page::Device => {
                        page = self.detail.map_or_else(
                            || json!({"kind": "device"}),
                            |detail| detail.project(self.locale),
                        );
                    }
                    Page::PortForward => {
                        report["bar"]["title"] = json!(tr("端口映射"));
                        page = json!({"kind": "portForward", "rules": []});
                        if port_forward::available() {
                            page["rules"] = port_forward::list(&self.port_forward_peers);
                        }
                    }
                    Page::Assist => {}
                }
            }
            if let Some(tools) = report["tools"].as_array_mut() {
                tools.insert(0, json!({"id": "refresh", "symbol": "arrow.clockwise", "tooltip": tr("刷新设备")}));
            }
            if self.windows && self.settings_available {
                report["settings"] = json!({"label": tr("设置"), "selected": false});
            }
        }
        if account_open {
            report["bar"]["title"] = json!(tr("我的"));
            report["sections"][0]["items"][0]["selected"] = json!(false);
            page = json!({"kind": "account"});
        }
        if let Some(tools) = report["tools"].as_array_mut() {
            if !tool.is_null() {
                tools.push(tool);
            }
            tools.push(menu);
        }
        if page.is_null() {
            return Err(Status::Invalid);
        }
        report["page"] = page;
        if let Some(notice) = self.service_notice.filter(|_| !self.windows) {
            let notice = notice.snapshot()["notice"].take();
            if !notice.is_null() {
                report["notice"] = notice;
            }
        }
        if let Some(incoming) = self.incoming {
            let mut snapshot = incoming.snapshot();
            if !snapshot["banner"].is_null() {
                report["banner"] = snapshot["banner"].take();
            }
            if !snapshot["full"].is_null() {
                let timers = incoming.timers(self.incoming_clock.ok_or(Status::Invalid)?)?;
                let mut full = snapshot["full"].take();
                full["title"] = timers["title"].clone();
                if let Some(rows) = full["sessions"].as_array_mut() {
                    for row in rows {
                        let id = row["id"].to_string();
                        row["duration"] = timers["durations"][id].clone();
                    }
                }
                report["full"] = full;
            }
        }
        Ok(report)
    }

    fn menu(&self) -> Value {
        let tr = |key| self.locale.translate(key, &[]);
        let item = |id, label, symbol| json!({"t": "item", "id": id, "label": tr(label), "symbol": symbol});
        let mut menu = Vec::new();
        if self.settings_available && !self.incoming_only {
            menu.push(item(1, "设置", "gearshape"));
            menu.push(item(2, "服务器设置", "server.rack"));
        }
        if self.lock_available {
            menu.push(item(3, "安全锁定", "lock"));
        }
        if !menu.is_empty() {
            menu.push(json!({"t": "sep"}));
        }
        let mut update = item(4, "检查更新", "arrow.down.circle");
        if self.update_pending {
            update["hint"] = json!(tr("新版本"));
        }
        menu.push(update);
        menu.push(item(5, "关于", "info.circle"));
        let mut tool = json!({
            "id": "menu", "symbol": "line.3.horizontal", "tooltip": tr("菜单"), "menu": menu,
        });
        if self.update_pending {
            tool["badge"] = json!(true);
        }
        tool
    }
}

pub(super) fn shell(locale: Locale) -> Value {
    let tr = |source| locale.translate(source, &[]);
    let assist = Context {
        locale,
        selected: Selection::Assist,
        open: true,
    };
    let mut section = assist.section();
    if let Some(items) = section["items"].as_array_mut() {
        items.truncate(1);
    }
    json!({
        "on": true,
        "hideFlutter": true,
        "appName": tr("CC远程"),
        "sections": [section],
        "bar": {"title": tr("开始协助")},
        "tools": [{
            "id": "bootstrapHome",
            "symbol": "rectangle.on.rectangle",
            "tooltip": tr("显示主界面"),
        }],
        "page": {
            "kind": "assist",
            "partnerOnly": true,
            "partner": {
                "title": tr("远控伙伴设备"),
                "subtitle": tr("输入对方的设备 ID，连接时再输入对方的验证码"),
                "label": tr("伙伴的设备 ID"),
                "placeholder": tr("请输入设备 ID"),
                "connect": tr("连接"),
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Case {
        locale: Locale,
        dart: Value,
        device: Value,
        captions: Value,
        lock: Value,
        menu: Value,
        #[serde(rename = "profileTitle")]
        profile_title: String,
        #[serde(rename = "deviceRoutes")]
        device_routes: Value,
    }

    impl Case {
        fn request(&self, windows: bool) -> Value {
            json!({
                "locale": self.dart_locale(),
                "windows": windows,
                "incomingOnly": false,
                "locked": false,
                "unlocking": false,
                "unlockFailed": false,
                "assistRevision": 1,
                "assist": {
                    "id": "fixture-device", "method": "both", "serviceStopped": false,
                    "setup": {"other": []}, "device": self.device, "partner": self.dart[4],
                },
                "settingsAvailable": true,
                "lockAvailable": true,
            })
        }

        fn dart_locale(&self) -> &'static str {
            match self.locale {
                Locale::SimplifiedChinese => "zhCN",
                Locale::TraditionalChinese => "zhTW",
                Locale::English => "en",
            }
        }
    }

    fn fixtures() -> Vec<Case> {
        serde_json::from_str(include_str!("bootstrap_fixtures.json")).unwrap()
    }

    fn project(input: Value, tool: Value) -> Value {
        serde_json::from_value::<Request>(input)
            .unwrap()
            .with_account(tool)
            .unwrap()
    }

    #[test]
    fn startup_labels_match_dart_assist() {
        for case in fixtures() {
            let report = shell(case.locale);
            assert_eq!(
                json!([
                    report["appName"],
                    report["bar"]["title"],
                    report["sections"][0]["title"],
                    report["tools"][0]["tooltip"],
                    report["page"]["partner"],
                ]),
                case.dart
            );
        }
    }

    #[test]
    fn startup_projected_routes_and_lock_match_dart() {
        for case in fixtures() {
            for windows in [false, true] {
                let mut input = case.request(windows);
                let report = project(input.clone(), Value::Null);
                let device = &report["page"]["device"];
                for key in [
                    "title",
                    "allow",
                    "idLabel",
                    "methodLabel",
                    "share",
                    "copyId",
                ] {
                    assert_eq!(device[key], case.device[key]);
                }
                assert_eq!(device["method"], case.device["methods"][2]);
                assert_eq!(device["temp"], true);
                assert!(device.get("code").is_none());
                assert_eq!(report["page"]["partner"], case.dart[4]);
                assert_eq!(report["tools"][1]["menu"], case.menu);
                assert_eq!(report["bar"]["minimize"], case.captions["minimize"]);
                assert_eq!(report["bar"]["close"], case.captions["close"]);

                input["accountOpen"] = json!(true);
                let account_tool = json!({"id": "account"});
                let account = project(input.clone(), account_tool.clone());
                assert_eq!(account["page"], json!({"kind": "account"}));
                assert_eq!(account["bar"]["title"], case.profile_title);

                input["locked"] = json!(true);
                let locked = project(input, account_tool);
                let surface = if windows { "page" } else { "full" };
                assert_eq!(locked[surface], case.lock);
                assert_eq!(locked["sections"], json!([]));
                assert_eq!(locked["tools"], json!([]));
            }
        }
    }

    #[test]
    fn standalone_devices_match_dart_routes_and_controls() {
        for case in fixtures() {
            for windows in [true, false] {
                let mut input = case.request(windows);
                input["assist"] = Value::Null;
                for (route, label, favorites) in [
                    ("allDevices", "all", false),
                    ("favorites", "favorites", true),
                ] {
                    input["devices"] = json!({"page": route, "assistOpen": false});
                    let report = project(input.clone(), Value::Null);
                    assert_eq!(report["page"], json!({"kind": route}));
                    assert_eq!(report["bar"]["title"], case.device_routes[label]);
                    let assist = &report["sections"][0];
                    assert_eq!(assist["open"], false);
                    assert_eq!(assist["items"][1]["selected"], favorites);
                    assert_eq!(assist["items"][1]["label"], case.device_routes["favorites"]);
                    assert_eq!(report["tools"][0]["tooltip"], case.device_routes["refresh"]);
                    assert_eq!(report["settings"].is_object(), windows);
                    let mut click = input.clone();
                    click["assistAction"] = json!({"id": "connect", "value": "fixture-only"});
                    assert_eq!(project(click, Value::Null), false);
                }
            }
        }
    }

    #[test]
    fn port_forward_projects_its_own_page_and_rejects_unlisted_peers() {
        let mut input = fixtures()[0].request(true);
        input["assist"] = Value::Null;
        input["devices"] = json!({"page": "portForward", "assistOpen": true});
        assert_eq!(
            project(input.clone(), Value::Null)["page"],
            json!({"kind": "portForward", "rules": []})
        );

        input["portForwardCommand"] = json!({
            "op": "create", "peerId": "fixture-peer", "platform": "Windows",
            "localPort": 8123, "remotePort": 80, "name": "test"
        });
        assert!(serde_json::from_value::<Request>(input.clone()).is_err());
        input["portForwardCommand"]["scope"] = json!("fixture-scope");
        let request = serde_json::from_value::<Request>(input).unwrap();
        assert_eq!(request.project(), Err(Status::Invalid));
    }

    #[test]
    fn standalone_detail_matches_dart_and_validates_live_controls() {
        for case in fixtures() {
            let mut input = case.request(false);
            input["assist"] = Value::Null;
            input["devices"] = json!({"page": "device", "assistOpen": true});
            let detail = json!({
                "id": "fixture-device", "swiftUI": true,
                "hero": {"platform": "mac", "wallpaper": "fixture-image", "online": true,
                    "self": false, "connected": true, "canWake": false, "waking": false,
                    "caption": case.device_routes["powerTip"], "captionError": false},
                "tools": [{"id": "terminal", "symbol": "terminal", "label": "fixture", "enabled": false}],
                "moreMenu": [{"t": "sep"}, {"t": "item", "id": 1000, "label": "fixture"}],
                "sessions": {"allBusy": false, "groups": [{"rows": [
                    {"id": "active", "busy": false}, {"id": "pending", "busy": true}
                ]}]},
            });
            input["detail"] = detail.clone();
            let mut dart = detail;
            dart["kind"] = json!("device");
            dart["more"] = case.device_routes["more"].clone();
            for key in [
                "enter",
                "connectedText",
                "showWindow",
                "selfText",
                "powerTip",
            ] {
                dart["hero"][key] = case.device_routes[key].clone();
            }
            assert_eq!(project(input.clone(), Value::Null)["page"], dart);
            for (action, enabled) in [
                (json!({"id": "enter"}), false),
                (json!({"id": "showWindow"}), true),
                (json!({"id": "wake"}), false),
                (json!({"id": "tool", "value": "terminal"}), false),
                (json!({"id": "moreMenu", "value": 1000}), true),
                (json!({"id": "disconnect", "value": "active"}), true),
                (json!({"id": "disconnect", "value": "pending"}), false),
                (json!({"id": "disconnect", "value": "missing"}), false),
                (json!({"id": "disconnectAll"}), true),
            ] {
                input["detailAction"] = action;
                assert_eq!(project(input.clone(), Value::Null), enabled);
            }
            input["locked"] = json!(true);
            assert_eq!(project(input.clone(), Value::Null), false);
            input["locked"] = json!(false);
            input["detailAction"] = Value::Null;
            input["detail"]["hero"]["waking"] = json!(true);
            assert_eq!(
                project(input, Value::Null)["page"]["hero"]["powerTip"],
                case.device_routes["wakingTip"]
            );
        }
    }

    #[test]
    fn incoming_only_startup_keeps_local_assist_and_disallows_outgoing_actions() {
        let case = fixtures().pop().unwrap();
        let mut input = case.request(true);
        input["incomingOnly"] = json!(true);
        let report = project(input.clone(), Value::Null);
        assert!(report["page"].get("partner").is_none());
        assert_eq!(report["page"]["device"]["service"], true);
        input["assistAction"] = json!({"id": "connect", "value": "fixture-peer"});
        assert_eq!(project(input.clone(), Value::Null), false);
        input["assistAction"] = json!({"id": "service", "value": false});
        assert_eq!(project(input.clone(), Value::Null), true);
        let incoming: Vec<Value> =
            serde_json::from_str(include_str!("incoming_fixtures.json")).unwrap();
        for row in incoming.iter().filter(|row| row.get("timers").is_some()) {
            let context = &row["context"]["payload"];
            input["windows"] = context["windows"].clone();
            input["incoming"] = context.clone();
            input["incomingClock"] = row["timers"]["clock"].clone();
            assert_eq!(project(input.clone(), Value::Null), false);

            let mut request = input.clone();
            request["assistAction"] = Value::Null;
            let report = project(request.clone(), Value::Null);
            assert_eq!(report["banner"], row["dart"]["banner"]);
            let mut full = report["full"].clone();
            assert_eq!(full["title"].take(), row["timers"]["dart"]["title"]);
            for session in full["sessions"].as_array_mut().unwrap() {
                let id = session["id"].to_string();
                assert_eq!(
                    session["duration"].take(),
                    row["timers"]["dart"]["durations"][id]
                );
                session.as_object_mut().unwrap().remove("duration");
            }
            full.as_object_mut().unwrap().remove("title");
            assert_eq!(full, row["dart"]["full"]);

            request["locked"] = json!(true);
            let locked = project(request, Value::Null);
            let surface = if context["windows"] == true {
                "page"
            } else {
                "full"
            };
            assert_eq!(locked[surface], case.lock);
            assert!(locked.get("banner").is_none());
        }
    }

    #[test]
    fn forwarded_launch_query_preserves_one_opaque_credential() {
        let password = " a+%&#?台 ";
        let query = format!("password={}", encode_launch_query(password));
        let values: Vec<_> = url::form_urlencoded::parse(query.as_bytes()).collect();
        assert_eq!(values, [("password".into(), password.into())]);
    }
}
