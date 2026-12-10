use crate::{get_local_option, ipc, ui_interface};
use base::config::keys::{
    OPTION_ALLOW_REMOVE_WALLPAPER, OPTION_HIDE_SECURITY_SETTINGS,
    OPTION_KEEP_AWAKE_DURING_INCOMING_SESSIONS, OPTION_KEEP_AWAKE_DURING_OUTGOING_SESSIONS,
    OPTION_MD_AUTO_LAUNCH, OPTION_MD_CLOSE_WINDOW, OPTION_MD_DRAG_OVERLAY, OPTION_MD_IDLE_PAUSE,
    OPTION_MD_NATIVE_CORE,
};
use hbb_common::{
    config::{self, Config, LocalConfig},
    log,
};
use serde::Deserialize;
use serde_json::{json, Value};

const IDLE_MINUTES: [i64; 4] = [0, 10, 30, 60];
const DEFAULT_IDLE_MINUTES: i64 = 30;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Context {
    can_manage_service: bool,
    service_installed: bool,
    supports_remove_wallpaper: bool,
    wake_enabled: bool,
    wake_footer: String,
    language: String,
    languages: Vec<(String, String)>,
}

fn toggle(id: &str, title: &str, value: bool, desc: Option<&str>) -> Value {
    let mut row = json!({"t": "toggle", "id": id, "title": title, "value": value});
    if let Some(desc) = desc {
        row["desc"] = json!(desc);
    }
    row
}

fn button(id: &str, label: &str, title: &str, desc: &str) -> Value {
    json!({
        "t": "button",
        "title": title,
        "desc": desc,
        "buttons": [{"id": id, "label": label, "enabled": true}],
    })
}

fn idle_minutes(raw: &str) -> i64 {
    let raw = raw.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
    let digits = raw.strip_prefix(['+', '-']).unwrap_or(raw);
    if let Some(hex) = digits
        .strip_prefix("0x")
        .or_else(|| digits.strip_prefix("0X"))
    {
        if hex.starts_with('+') {
            return DEFAULT_IDLE_MINUTES;
        }
        let Ok(value) = u64::from_str_radix(hex, 16) else {
            return DEFAULT_IDLE_MINUTES;
        };
        return if raw.starts_with('-') {
            i64::try_from(-i128::from(value)).unwrap_or(DEFAULT_IDLE_MINUTES)
        } else {
            value as i64
        };
    }
    raw.parse().unwrap_or(DEFAULT_IDLE_MINUTES)
}

fn project(
    context: Context,
    macos: bool,
    local: impl Fn(&str) -> String,
    server: impl Fn(&str) -> String,
) -> Vec<Value> {
    let mut groups = Vec::new();
    if context.can_manage_service {
        let row = if context.service_installed {
            toggle(
                "service",
                if macos {
                    "开机自启动"
                } else {
                    "开机自动启动"
                },
                local(OPTION_MD_AUTO_LAUNCH) != "N",
                None,
            )
        } else {
            button(
                "install",
                "安装",
                "安装后台服务",
                "安装后可开机自启，并在锁屏或未登录时接受远程协助。",
            )
        };
        groups.push(json!({"rows": [row]}));
    }

    let mut rows = vec![
        toggle(
            "awakeIn",
            if macos {
                "被控时保持这台 Mac 唤醒"
            } else {
                "被控时防止电脑休眠"
            },
            config::option2bool(
                OPTION_KEEP_AWAKE_DURING_INCOMING_SESSIONS,
                &server(OPTION_KEEP_AWAKE_DURING_INCOMING_SESSIONS),
            ),
            Some("有人远程协助本机时，屏幕不会自动熄灭或进入睡眠。"),
        ),
        toggle(
            "awakeOut",
            "远控他人时保持唤醒",
            config::option2bool(
                OPTION_KEEP_AWAKE_DURING_OUTGOING_SESSIONS,
                &local(OPTION_KEEP_AWAKE_DURING_OUTGOING_SESSIONS),
            ),
            Some("远程控制其他设备期间，本机不会进入睡眠。"),
        ),
        toggle(
            "dragOverlay",
            "被控时拖拽文件显示发送浮窗",
            server(OPTION_MD_DRAG_OVERLAY) != "N",
            Some("开启后，可在被控时向主控端发送文件。"),
        ),
    ];
    if context.supports_remove_wallpaper {
        rows.push(toggle(
            "wallpaper",
            "被控时隐藏桌面壁纸",
            server(OPTION_ALLOW_REMOVE_WALLPAPER) == "Y",
            Some("有人远程协助本机时，暂时换成纯色背景，画面更流畅；结束后自动恢复。"),
        ));
    }
    rows.push(json!({
        "t": "select",
        "id": "closeWindow",
        "title": "关闭窗口时",
        "options": [if macos { "隐藏到菜单栏" } else { "隐藏至菜单栏" }, "退出主程序"],
        "index": i32::from(local(OPTION_MD_CLOSE_WINDOW) == "quit"),
    }));
    let minutes = idle_minutes(&local(OPTION_MD_IDLE_PAUSE));
    rows.push(json!({
        "t": "select",
        "id": "idlePause",
        "title": "空闲时暂停远控画面",
        "desc": "远控他人时长时间没有操作，自动暂停画面以节省流量，点击即可恢复。",
        "options": IDLE_MINUTES,
        "index": IDLE_MINUTES.iter().position(|&n| n == minutes).map_or(-1, |i| i as i32),
    }));
    groups.push(json!({"rows": rows}));
    groups.push(json!({
        "header": "远程开机",
        "footer": context.wake_footer,
        "rows": [
            toggle("wakeAgent", "作为唤醒代理", context.wake_enabled, Some("需要保持 {0} 运行并登录账号。")),
            button("wakeSetup", "检查", "远程开机准备", "检查这台电脑能否被远程开机，或能否为其他电脑开机，并一键修复。"),
        ],
    }));

    let language_index = context
        .languages
        .iter()
        .position(|(code, _)| code == &context.language)
        .map_or(-1, |i| i as i32);
    groups.push(json!({"rows": [{
        "t": "select",
        "id": "lang",
        "title": "语言",
        "options": context.languages.into_iter().map(|(_, label)| label).collect::<Vec<_>>(),
        "index": language_index,
    }]}));
    groups
}

fn enabled() -> bool {
    get_local_option(OPTION_MD_NATIVE_CORE) == "Y"
}

pub(crate) fn snapshot(input: &str) -> String {
    if !enabled() {
        return String::new();
    }
    let Ok(context) = serde_json::from_str(input) else {
        log::trace!("Invalid native General settings context");
        return String::new();
    };
    let outgoing_only = config::is_outgoing_only();
    let groups = project(
        context,
        cfg!(target_os = "macos"),
        get_local_option,
        |key| {
            if outgoing_only {
                String::new()
            } else {
                ui_interface::get_option(key)
            }
        },
    );
    Value::Array(groups).to_string()
}

#[derive(Deserialize)]
#[serde(tag = "id", content = "value", rename_all = "camelCase")]
enum Action {
    DragOverlay(bool),
    Wallpaper(bool),
    IdlePause(usize),
}

impl Action {
    fn option(self) -> Option<(&'static str, String)> {
        match self {
            Self::DragOverlay(on) => {
                Some((OPTION_MD_DRAG_OVERLAY, if on { "Y" } else { "N" }.into()))
            }
            Self::Wallpaper(on) => Some((
                OPTION_ALLOW_REMOVE_WALLPAPER,
                if on { "Y" } else { "N" }.into(),
            )),
            Self::IdlePause(index) => {
                Some((OPTION_MD_IDLE_PAUSE, IDLE_MINUTES.get(index)?.to_string()))
            }
        }
    }
}

pub(crate) const SERVER_OPTION_PREFIX: &str = "md-native-general-option:";

pub(crate) fn server_option_key(name: &str) -> Option<&str> {
    let key = name.strip_prefix(SERVER_OPTION_PREFIX)?;
    matches!(key, OPTION_MD_DRAG_OVERLAY | OPTION_ALLOW_REMOVE_WALLPAPER).then_some(key)
}

fn server_options_allowed() -> bool {
    !config::is_outgoing_only()
        && !config::is_disable_settings()
        && ui_interface::get_builtin_option(OPTION_HIDE_SECURITY_SETTINGS) != "Y"
}

pub(crate) fn server_option(name: String, value: Option<String>) -> ipc::Data {
    let Some(key) = server_option_key(&name) else {
        return ipc::Data::SecurityConfigError("General setting is unavailable".into());
    };
    if let Some(value) = value {
        if !matches!(value.as_str(), "Y" | "N")
            || ui_interface::is_option_fixed(key)
            || !server_options_allowed()
        {
            return ipc::Data::SecurityConfigError("General setting is unavailable".into());
        }
        if Config::get_option(key) != value {
            Config::set_option(key.to_owned(), value);
        }
    }
    let actual = Config::get_option(key);
    ipc::Data::Config((name, Some(actual)))
}

pub(crate) fn write(input: &str) -> &'static str {
    if !enabled() {
        return "disabled";
    }
    let Ok(action) = serde_json::from_str::<Action>(input) else {
        return "invalid action";
    };
    let Some((key, value)) = action.option() else {
        return "invalid selection";
    };
    if ui_interface::is_option_fixed(key) {
        return "fixed option";
    }
    if key == OPTION_MD_IDLE_PAUSE {
        if idle_minutes(&get_local_option(key)).to_string() != value
            && LocalConfig::refresh_from_file(Some((key, &value))).is_err()
        {
            return "write failed";
        }
        return if idle_minutes(&get_local_option(key)).to_string() == value {
            "ok"
        } else {
            "readback failed"
        };
    }
    if !server_options_allowed()
        || (key == OPTION_ALLOW_REMOVE_WALLPAPER && !ui_interface::support_remove_wallpaper())
    {
        return "unavailable option";
    }
    if ui_interface::set_native_general_option(key, value).is_ok() {
        "ok"
    } else {
        "write unconfirmed"
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[derive(Deserialize)]
    struct Fixture {
        name: String,
        macos: bool,
        context: Context,
        local: HashMap<String, String>,
        server: HashMap<String, String>,
        groups: Vec<Value>,
    }

    #[test]
    fn general_groups_match_dart() {
        // Captured from Dart's _general using source labels before tr().
        let fixtures: Vec<Fixture> =
            serde_json::from_str(include_str!("general_fixtures.json")).unwrap();
        for fixture in fixtures {
            let groups = project(
                fixture.context,
                fixture.macos,
                |key| fixture.local.get(key).cloned().unwrap_or_default(),
                |key| fixture.server.get(key).cloned().unwrap_or_default(),
            );
            assert_eq!(groups, fixture.groups, "{}", fixture.name);
        }
    }

    #[test]
    fn general_actions_accept_only_supported_values() {
        let option = |request| {
            serde_json::from_value::<Action>(request)
                .ok()
                .and_then(Action::option)
        };
        for (id, input, key, expected) in [
            ("dragOverlay", json!(false), OPTION_MD_DRAG_OVERLAY, "N"),
            ("wallpaper", json!(true), OPTION_ALLOW_REMOVE_WALLPAPER, "Y"),
            ("idlePause", json!(0), OPTION_MD_IDLE_PAUSE, "0"),
            ("idlePause", json!(3), OPTION_MD_IDLE_PAUSE, "60"),
        ] {
            assert_eq!(
                option(json!({"id": id, "value": input})),
                Some((key, expected.into()))
            );
        }
        for (id, input) in [
            ("dragOverlay", json!("false")),
            ("wallpaper", json!(1)),
            ("idlePause", json!(-1)),
            ("idlePause", json!(4)),
            ("awakeIn", json!(false)),
            ("closeWindow", json!(1)),
            ("lang", json!(0)),
        ] {
            assert_eq!(option(json!({"id": id, "value": input})), None);
        }
    }
}
