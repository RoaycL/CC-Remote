use super::settings_grant as grant;
use crate::{common, ipc, ui_interface};
use base::config::keys::{
    OPTION_ACCESS_MODE, OPTION_APPROVE_MODE, OPTION_DISABLE_CHANGE_PERMANENT_PASSWORD,
    OPTION_DISABLE_UNLOCK_PIN, OPTION_ENABLE_AUDIO, OPTION_ENABLE_BLOCK_INPUT,
    OPTION_ENABLE_CAMERA, OPTION_ENABLE_CLIPBOARD, OPTION_ENABLE_FILE_TRANSFER,
    OPTION_ENABLE_KEYBOARD, OPTION_ENABLE_PRIVACY_MODE, OPTION_ENABLE_RECORD_SESSION,
    OPTION_ENABLE_REMOTE_RESTART, OPTION_ENABLE_TERMINAL, OPTION_ENABLE_TUNNEL,
    OPTION_HIDE_SECURITY_SETTINGS, OPTION_MD_AUTO_UNLOCK, OPTION_MD_REMOTE_POWER,
    OPTION_MD_SAME_ACCOUNT, OPTION_MD_TOUCH_ID, OPTION_MD_VIRTUAL_DISPLAY,
    OPTION_TEMPORARY_PASSWORD_LENGTH, OPTION_VERIFICATION_METHOD, OPTION_WHITELIST,
};
use hbb_common::{
    config::{self, Config, LocalConfig},
    password_security,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::net::IpAddr;

const PERMANENT: &str = "permanent-password";
const PIN: &str = "unlock-pin";
const PIN_IPC: &str = "md-native-settings-option:unlock-pin";
const APPROVAL: [&str; 3] = ["password-click", "password", "click"];
const VERIFICATION: [&str; 3] = [
    "use-both-passwords",
    "use-temporary-password",
    "use-permanent-password",
];
const LENGTHS: [&str; 3] = ["6", "8", "10"];
const PERMISSIONS: [(&str, &str, &str); 11] = [
    ("keyboard", OPTION_ENABLE_KEYBOARD, "控制键盘和鼠标"),
    ("clipboard", OPTION_ENABLE_CLIPBOARD, "使用剪贴板"),
    ("files", OPTION_ENABLE_FILE_TRANSFER, "传输文件"),
    ("audio", OPTION_ENABLE_AUDIO, "听到本机声音"),
    ("camera", OPTION_ENABLE_CAMERA, "打开摄像头"),
    ("terminal", OPTION_ENABLE_TERMINAL, "使用终端"),
    ("tunnel", OPTION_ENABLE_TUNNEL, "端口映射"),
    ("restart", OPTION_ENABLE_REMOTE_RESTART, "重启本机"),
    ("record", OPTION_ENABLE_RECORD_SESSION, "录制画面"),
    ("blockInput", OPTION_ENABLE_BLOCK_INPUT, "屏蔽本机输入"),
    ("privacy", OPTION_ENABLE_PRIVACY_MODE, "防窥模式"),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Live {
    window: u64,
    supports_privacy: bool,
    touch_available: bool,
    wallpaper: bool,
    vault: String,
    vault_busy: bool,
    vault_requests: Vec<String>,
}

#[derive(Clone, Copy)]
struct Capabilities {
    macos: bool,
    locked: bool,
    can_edit_password: bool,
    can_use_pin: bool,
    has_pin: bool,
}

pub(super) fn group(locked: bool, rows: Vec<Value>) -> Value {
    let mut group = json!({"rows": rows});
    if locked {
        group["locked"] = json!(true);
    }
    group
}

pub(super) fn toggle(id: &str, title: &str, on: bool, desc: Option<&str>) -> Value {
    let mut row = json!({"t": "toggle", "id": id, "title": title, "value": on});
    if let Some(desc) = desc {
        row["desc"] = json!(desc);
    }
    row
}

fn select(id: &str, title: &str, index: usize, options: [&str; 3]) -> Value {
    json!({"t": "select", "id": id, "title": title, "index": index, "options": options})
}

pub(super) fn action(id: &str, label: &str, enabled: bool, primary: bool) -> Value {
    let mut button = json!({"id": id, "label": label, "enabled": enabled});
    if primary {
        button["primary"] = json!(true);
    }
    button
}

pub(super) fn buttons(title: &str, desc: &str, actions: Vec<Value>) -> Value {
    json!({"t": "button", "title": title, "desc": desc, "buttons": actions})
}

fn index(options: [&str; 3], value: &str) -> usize {
    options
        .iter()
        .position(|&option| option == value)
        .unwrap_or_default()
}

fn vault_group(live: &Live, locked: bool) -> Option<Value> {
    let ready = !live.vault_busy;
    let rows = match live.vault.as_str() {
        "none" => vec![buttons(
            "保险箱",
            "这个账号还没有保险箱。",
            vec![action("vaultCreate", "创建", ready, true)],
        )],
        "locked" | "joining" => {
            let mut reset = buttons(
                "忘记口令",
                "清空后保险箱里的内容无法恢复。",
                vec![action("vaultReset", "清空保险箱", ready, false)],
            );
            reset["muted"] = json!(true);
            vec![
                buttons(
                    "保险箱",
                    "本机尚未解锁。",
                    vec![
                        action("vaultJoin", "从其他设备取得", ready, false),
                        action("vaultUnlock", "输入口令解锁", ready, true),
                    ],
                ),
                reset,
            ]
        }
        "unlocked" => {
            let mut rows = vec![buttons(
                "保险箱",
                "本机已解锁。",
                vec![
                    action("vaultChange", "修改口令", ready, false),
                    action("vaultLock", "在本机锁定", ready, false),
                ],
            )];
            rows.extend(live.vault_requests.iter().enumerate().map(|(i, name)| {
                let mut row = buttons(
                    "「{0}」请求使用保险箱",
                    "核对对方屏幕上的校验码后再允许。",
                    vec![action(
                        &format!("vaultRequest:{i}"),
                        "核对并处理",
                        ready,
                        true,
                    )],
                );
                row["titleArgs"] = json!([name]);
                row
            }));
            rows
        }
        _ => return None,
    };
    let mut group = group(locked, rows);
    group["header"] = json!("端对端加密保险箱");
    group["footer"] = json!("保存在这里的内容先在本机加密再同步，服务器和其他人都无法读取。新设备需要输入保险箱口令，或由已解锁的设备核对校验码后允许。");
    Some(group)
}

fn project(
    live: &Live,
    caps: Capabilities,
    server: impl Fn(&str) -> String,
    local: impl Fn(&str) -> String,
) -> Vec<Value> {
    let locked = caps.locked;
    let mut groups = vec![group(locked, vec![
        toggle("sameAccount", "允许同账号设备直接控制", server(OPTION_MD_SAME_ACCOUNT) != "N",
            Some("登录同一账号的设备连接本机时，无需验证码，也无需本机确认。")),
        toggle("autoUnlock", "连接时自动解锁", local(OPTION_MD_AUTO_UNLOCK) != "N",
            Some("对方电脑锁屏时，用你为它保存的锁屏密码自动解锁并进入桌面。在设备的「⋯」菜单或远控中的「控制中心」里设置锁屏密码。")),
        toggle("remotePower", "允许同账号设备远程重启/关机", server(OPTION_MD_REMOTE_POWER) != "N",
            Some("登录同一账号的设备可以在「更多工具」中让本机重启或关机。")),
        toggle("wallpaper", "向同账号设备展示本机壁纸", live.wallpaper,
            Some("在「我的设备」中用本机壁纸作为设备图片，仅同账号可见。")),
    ])];
    let approve = index(APPROVAL, &server(OPTION_APPROVE_MODE));
    let verify = index(VERIFICATION, &server(OPTION_VERIFICATION_METHOD));
    let mut verification = vec![select(
        "approve",
        "连接本设备的确认方式",
        approve,
        ["验证码或本机确认", "仅验证码", "仅本机点击确认"],
    )];
    if approve != 2 {
        verification.push(select(
            "verify",
            "验证码类型",
            verify,
            ["同时使用两种验证码", "仅一次性验证码", "仅固定验证码"],
        ));
        if verify != 2 {
            let length = server(OPTION_TEMPORARY_PASSWORD_LENGTH);
            let length = length.trim();
            let unsigned = length.strip_prefix('+').unwrap_or(length);
            let parsed = unsigned
                .strip_prefix("0x")
                .or_else(|| unsigned.strip_prefix("0X"))
                .map_or_else(|| length.parse::<u8>(), |hex| u8::from_str_radix(hex, 16));
            let length = parsed.unwrap_or_default().to_string();
            verification.push(select(
                "tempLength",
                "一次性验证码长度",
                index(LENGTHS, &length),
                LENGTHS,
            ));
        }
        if verify != 1 {
            let mut row = buttons(
                "固定验证码",
                "设置后可用它随时连接本机，请妥善保管。",
                vec![action("permanent", "修改", caps.can_edit_password, false)],
            );
            if caps.can_edit_password {
                row["allowWhileLocked"] = json!(true);
            }
            verification.push(row);
        }
    }
    groups.push(group(locked, verification));
    groups.extend(vault_group(live, locked));

    let access = server(OPTION_ACCESS_MODE);
    let rows = PERMISSIONS
        .iter()
        .filter(|(id, _, _)| match *id {
            "blockInput" => !caps.macos,
            "privacy" => live.supports_privacy,
            _ => true,
        })
        .map(|(id, option, title)| {
            let on = match access.as_str() {
                "full" => true,
                "view" => false,
                _ => config::option2bool(option, &server(option)),
            };
            toggle(id, title, on, None)
        })
        .collect();
    let mut permissions = group(locked, rows);
    permissions["header"] = json!("被远程协助时允许对方");
    groups.push(permissions);

    let whitelist = server(OPTION_WHITELIST);
    let entries: Vec<_> = whitelist
        .split(',')
        .map(str::trim)
        .filter(|ip| !ip.is_empty())
        .collect();
    let mut whitelist = if entries.is_empty() {
        buttons(
            "IP 白名单",
            "只允许指定的 IP 地址或网段连接本机。",
            vec![action("whitelist", "设置", true, false)],
        )
    } else {
        buttons(
            "IP 白名单",
            "仅允许：{0}",
            vec![action("whitelist", "修改", true, false)],
        )
    };
    if !entries.is_empty() {
        whitelist["descArgs"] = json!([entries.join("，")]);
    }
    groups.push(group(locked, vec![whitelist]));
    if caps.macos {
        groups.push(group(locked, vec![toggle("virtualDisplay", "无显示器时使用虚拟显示器",
            local(OPTION_MD_VIRTUAL_DISPLAY) == "Y",
            Some("Mac 没有接显示器（如 Mac mini）时，远程连接会临时创建一个虚拟显示器，断开后自动移除。需要 macOS 12 或更高版本。"))]));
    }
    if caps.can_use_pin {
        let mut rows = vec![buttons(
            "客户端锁定",
            "设置解锁 PIN，防止他人修改安全和网络设置。",
            vec![action(
                "pin",
                if caps.has_pin {
                    "修改 PIN"
                } else {
                    "设置 PIN"
                },
                true,
                false,
            )],
        )];
        if live.touch_available {
            rows.push(toggle(
                "touchId",
                "启用触控ID保护密码信息",
                local(OPTION_MD_TOUCH_ID) == "Y",
                Some(
                    "开启后，使用已保存的锁屏密码解锁对方电脑、解除客户端锁定前，需要验证触控 ID。",
                ),
            ));
        }
        groups.push(group(locked, rows));
    }
    groups
}

fn can_write_security() -> bool {
    !config::is_outgoing_only()
        && !config::is_disable_settings()
        && ui_interface::get_builtin_option(OPTION_HIDE_SECURITY_SETTINGS) != "Y"
}

fn can_edit_password() -> bool {
    can_write_security()
        && !ui_interface::is_option_fixed(PERMANENT)
        && ui_interface::get_builtin_option(OPTION_DISABLE_CHANGE_PERMANENT_PASSWORD) != "Y"
}

fn can_use_pin() -> bool {
    can_write_security()
        && ui_interface::is_installed()
        && ui_interface::get_builtin_option(OPTION_DISABLE_UNLOCK_PIN) != "Y"
}

fn apply_control_policy(
    groups: &mut [Value],
    writable: bool,
    access: &str,
    fixed: impl Fn(&str) -> bool,
) {
    for rows in groups
        .iter_mut()
        .filter_map(|group| group["rows"].as_array_mut())
    {
        for row in rows {
            let enabled = match row["id"].as_str() {
                Some("sameAccount") => !fixed(OPTION_MD_SAME_ACCOUNT),
                Some("autoUnlock") => !fixed(OPTION_MD_AUTO_UNLOCK),
                Some("remotePower") => !fixed(OPTION_MD_REMOTE_POWER),
                Some("approve") => !fixed(OPTION_APPROVE_MODE),
                Some("verify") => !fixed(OPTION_VERIFICATION_METHOD),
                Some("tempLength") => !fixed(OPTION_TEMPORARY_PASSWORD_LENGTH),
                Some("virtualDisplay") => !fixed(OPTION_MD_VIRTUAL_DISPLAY),
                Some("touchId") => !fixed(OPTION_MD_TOUCH_ID),
                Some(id) => PERMISSIONS
                    .iter()
                    .find(|&&(action, _, _)| action == id)
                    .map_or(true, |&(_, key, _)| {
                        !matches!(access, "full" | "view") && !fixed(key)
                    }),
                None => true,
            };
            if !writable || !enabled {
                row["enabled"] = json!(false);
            }
            if let Some(buttons) = row.get_mut("buttons").and_then(Value::as_array_mut) {
                for button in buttons {
                    let fixed = match button["id"].as_str() {
                        Some("whitelist") => fixed(OPTION_WHITELIST),
                        Some("pin") => fixed(PIN),
                        _ => false,
                    };
                    if !writable || fixed {
                        button["enabled"] = json!(false);
                    }
                }
            }
        }
    }
}

pub(crate) fn snapshot(input: &str) -> String {
    let Ok(live) = serde_json::from_str::<Live>(input) else {
        return String::new();
    };
    let status = grant::status(live.window);
    if status == "closed" {
        return String::new();
    }
    let caps = Capabilities {
        macos: cfg!(target_os = "macos"),
        locked: !matches!(status, "none" | "unlocked"),
        can_edit_password: can_edit_password(),
        can_use_pin: can_use_pin(),
        has_pin: matches!(status, "locked" | "unlocked"),
    };
    let server = |key: &str| {
        if config::is_outgoing_only() {
            String::new()
        } else {
            ui_interface::get_option(key)
        }
    };
    let mut groups = project(&live, caps, server, LocalConfig::get_option);
    apply_control_policy(
        &mut groups,
        can_write_security(),
        &server(OPTION_ACCESS_MODE),
        ui_interface::is_option_fixed,
    );
    json!({"locked": caps.locked, "groups": groups}).to_string()
}

#[derive(Deserialize)]
struct Request {
    window: u64,
    id: String,
    value: Value,
}

fn valid_network(raw: &str) -> bool {
    let (address, prefix) = raw
        .split_once('/')
        .map_or((raw, None), |(a, p)| (a, Some(p)));
    let Ok(ip) = address.parse::<IpAddr>() else {
        return false;
    };
    match prefix {
        None => true,
        Some(p) => {
            !p.starts_with('0')
                && p.bytes().all(|c| c.is_ascii_digit())
                && p.parse::<u8>()
                    .is_ok_and(|n| n > 0 && n <= if ip.is_ipv4() { 32 } else { 128 })
        }
    }
}

fn server_option(id: &str, value: &Value, custom: bool) -> Option<(&'static str, String)> {
    let yn = |b| if b { "Y" } else { "N" };
    let key_value = match id {
        "sameAccount" => (OPTION_MD_SAME_ACCOUNT, yn(value.as_bool()?)),
        "remotePower" => (OPTION_MD_REMOTE_POWER, yn(value.as_bool()?)),
        "approve" => (
            OPTION_APPROVE_MODE,
            match *APPROVAL.get(value.as_u64()? as usize)? {
                "password-click" if !custom => "",
                mode => mode,
            },
        ),
        "verify" => (
            OPTION_VERIFICATION_METHOD,
            *VERIFICATION.get(value.as_u64()? as usize)?,
        ),
        "tempLength" => (
            OPTION_TEMPORARY_PASSWORD_LENGTH,
            *LENGTHS.get(value.as_u64()? as usize)?,
        ),
        "whitelist" => {
            let entries: Vec<_> = value
                .as_array()?
                .iter()
                .map(Value::as_str)
                .collect::<Option<_>>()?;
            if !entries.iter().all(|entry| valid_network(entry)) {
                return None;
            }
            return Some((
                OPTION_WHITELIST,
                if custom && entries.is_empty() {
                    ",".into()
                } else {
                    entries.join(",")
                },
            ));
        }
        _ => {
            let (_, key, _) = PERMISSIONS.iter().find(|(action, _, _)| *action == id)?;
            (
                *key,
                if !value.as_bool()? {
                    "N"
                } else if custom {
                    "Y"
                } else {
                    ""
                },
            )
        }
    };
    Some((key_value.0, key_value.1.into()))
}

pub(crate) fn server_change(name: &str, value: Option<String>) -> ipc::Data {
    let reply_key = format!("md-native-settings-option:{name}");
    if name == PIN {
        let Some(pin) = value.filter(|pin| {
            pin == pin.trim()
                && (pin.is_empty()
                    || (4..=ui_interface::max_encrypt_len()).contains(&pin.chars().count()))
        }) else {
            return ipc::Data::SecurityConfigError("Invalid Settings PIN".into());
        };
        if !can_use_pin() || ui_interface::is_option_fixed(PIN) {
            return ipc::Data::SecurityConfigError("Settings PIN is unavailable".into());
        }
        Config::set_unlock_pin(&pin);
        return if Config::get_unlock_pin() == pin {
            ipc::Data::Config((reply_key, Some("ok".into())))
        } else {
            ipc::Data::SecurityConfigError("Settings PIN was not confirmed".into())
        };
    }
    if let Some(value) = value {
        let permission = PERMISSIONS.iter().any(|(_, key, _)| *key == name);
        let valid = match name {
            OPTION_APPROVE_MODE => value.is_empty() || APPROVAL.contains(&value.as_str()),
            OPTION_VERIFICATION_METHOD => VERIFICATION.contains(&value.as_str()),
            OPTION_TEMPORARY_PASSWORD_LENGTH => LENGTHS.contains(&value.as_str()),
            OPTION_WHITELIST => {
                value.is_empty() || value == "," || value.split(',').all(valid_network)
            }
            _ => matches!(value.as_str(), "" | "Y" | "N"),
        };
        if !can_write_security()
            || ui_interface::is_option_fixed(name)
            || !valid
            || (permission
                && matches!(
                    Config::get_option(OPTION_ACCESS_MODE).as_str(),
                    "full" | "view"
                ))
            || (matches!(
                name,
                OPTION_VERIFICATION_METHOD | OPTION_TEMPORARY_PASSWORD_LENGTH
            ) && Config::get_option(OPTION_APPROVE_MODE) == "click")
            || (name == OPTION_TEMPORARY_PASSWORD_LENGTH
                && Config::get_option(OPTION_VERIFICATION_METHOD) == VERIFICATION[2])
        {
            return ipc::Data::SecurityConfigError("Security setting is unavailable".into());
        }
        if name == OPTION_VERIFICATION_METHOD
            && value == VERIFICATION[2]
            && !Config::has_permanent_password()
        {
            return ipc::Data::SecurityConfigError("Fixed verification code is unset".into());
        }
        if Config::get_option(name) != value {
            Config::set_option(name.to_owned(), value.clone());
            if Config::get_option(name) != value {
                return ipc::Data::SecurityConfigError("Security setting was not confirmed".into());
            }
            if name == OPTION_TEMPORARY_PASSWORD_LENGTH {
                password_security::update_temporary_password();
            }
        }
    }
    ipc::Data::Config((reply_key, Some(Config::get_option(name))))
}

pub(crate) fn is_server_option(name: &str) -> bool {
    matches!(
        name,
        PIN | OPTION_MD_SAME_ACCOUNT
            | OPTION_MD_REMOTE_POWER
            | OPTION_APPROVE_MODE
            | OPTION_VERIFICATION_METHOD
            | OPTION_TEMPORARY_PASSWORD_LENGTH
            | OPTION_WHITELIST
    ) || PERMISSIONS.iter().any(|(_, key, _)| *key == name)
}

pub(crate) fn write(input: &str) -> &'static str {
    let Ok(Request { window, id, value }) = serde_json::from_str::<Request>(input) else {
        return "invalid";
    };
    let _write = grant::WRITE.lock().unwrap();
    if id == "permanent" {
        let Some(code) = value.as_str().filter(|s| {
            (8..=16).contains(&s.len())
                && s.bytes().all(|c| c.is_ascii_alphanumeric())
                && s.bytes().any(|c| c.is_ascii_alphabetic())
                && s.bytes().any(|c| c.is_ascii_digit())
        }) else {
            return "invalid";
        };
        return if can_edit_password()
            && grant::authorize_code(window)
            && ui_interface::set_permanent_password_with_result(code.to_owned())
        {
            "ok"
        } else {
            "failed"
        };
    }
    if !can_write_security() || !grant::authorized(window) {
        return "denied";
    }
    if id == "pin" {
        if !can_use_pin() || ui_interface::is_option_fixed(PIN) {
            return "denied";
        }
        let Some(pin) = value.as_str().map(str::trim) else {
            return "invalid";
        };
        let confirmed = ipc::set_config(PIN_IPC, pin.to_owned()).is_ok();
        if confirmed {
            Config::set_unlock_pin(pin);
        }
        grant::pin_updated(window, confirmed.then_some(pin));
        return if confirmed { "ok" } else { "failed" };
    }
    if let Some(key) = match id.as_str() {
        "autoUnlock" => Some(OPTION_MD_AUTO_UNLOCK),
        "virtualDisplay" if cfg!(target_os = "macos") && can_write_security() => {
            Some(OPTION_MD_VIRTUAL_DISPLAY)
        }
        "touchId" if cfg!(target_os = "macos") && can_use_pin() => Some(OPTION_MD_TOUCH_ID),
        _ => None,
    } {
        let Some(on) = value.as_bool() else {
            return "invalid";
        };
        if ui_interface::is_option_fixed(key) {
            return "denied";
        }
        let new_value = if on { "Y" } else { "N" };
        let expected = LocalConfig::option_values([key]);
        return match LocalConfig::update_options_if([key], &expected, &[(key, new_value.into())]) {
            Ok(true) => "ok",
            _ => "failed",
        };
    }
    let Some((key, value)) = server_option(&id, &value, common::is_custom_client()) else {
        return "invalid";
    };
    if (key == OPTION_ENABLE_BLOCK_INPUT && !cfg!(target_os = "windows"))
        || ui_interface::is_option_fixed(key)
    {
        return "denied";
    }
    if ui_interface::set_native_settings_option(key, value).is_err() {
        return "failed";
    }
    "ok"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn security_rows_match_dart() {
        let fixtures: Vec<Value> =
            serde_json::from_str(include_str!("security_fixtures.json")).unwrap();
        for case in fixtures {
            let live = Live::deserialize(&case["live"]).unwrap();
            let flags = &case["capabilities"];
            let caps = Capabilities {
                macos: flags["macos"] == true,
                locked: flags["locked"] == true,
                can_edit_password: flags["editPassword"] == true,
                can_use_pin: flags["usePin"] == true,
                has_pin: flags["hasPin"] == true,
            };
            let groups = project(
                &live,
                caps,
                |key| case["server"][key].as_str().unwrap_or_default().to_owned(),
                |key| case["local"][key].as_str().unwrap_or_default().to_owned(),
            );
            let rows: Vec<_> = groups
                .iter()
                .flat_map(|group| group["rows"].as_array().unwrap())
                .collect();
            let shape = json!({
                "lockGroups": groups.iter().filter(|g| g["locked"] == true).count(),
                "enabled": rows.iter().filter(|r| r["value"] == true).map(|r| &r["id"]).collect::<Vec<_>>(),
                "disabled": rows.iter().filter(|r| r["value"] == false).map(|r| &r["id"]).collect::<Vec<_>>(),
                "selects": rows.iter().filter(|r| r["t"] == "select").map(|r| json!([r["id"], r["index"]])).collect::<Vec<_>>(),
                "buttons": rows.iter().filter_map(|r| r["buttons"].as_array()).flatten()
                    .map(|b| json!([b["id"], b["enabled"]])).collect::<Vec<_>>(),
            });
            assert_eq!(shape, case["form"]);
        }
    }

    #[test]
    fn security_writes_preserve_defaults_and_reject_invalid_whitelists() {
        assert_eq!(
            server_option("keyboard", &json!(true), false),
            Some((OPTION_ENABLE_KEYBOARD, String::new()))
        );
        assert_eq!(
            server_option("approve", &json!(0), true),
            Some((OPTION_APPROVE_MODE, "password-click".into()))
        );
        assert_eq!(
            server_option("whitelist", &json!([]), true),
            Some((OPTION_WHITELIST, ",".into()))
        );
        assert!(server_option("whitelist", &json!(["2001:db8::1/129"]), false).is_none());
        assert!(server_option("tempLength", &json!(3), false).is_none());
    }

    #[test]
    fn policy_disables_fixed_controls_and_access_mode_permissions() {
        let mut groups = [group(
            false,
            vec![
                toggle("keyboard", "Keyboard", true, None),
                select("approve", "Approval", 0, APPROVAL),
                select("verify", "Verification", 0, VERIFICATION),
                buttons(
                    "Whitelist",
                    "",
                    vec![action("whitelist", "Edit", true, false)],
                ),
            ],
        )];
        apply_control_policy(&mut groups, true, "full", |key| {
            matches!(key, OPTION_APPROVE_MODE | OPTION_WHITELIST)
        });
        let rows = groups[0]["rows"].as_array().unwrap();
        assert_eq!(rows[0]["enabled"], false);
        assert_eq!(rows[1]["enabled"], false);
        assert_ne!(rows[2]["enabled"], false);
        assert_eq!(rows[3]["buttons"][0]["enabled"], false);
    }
}
