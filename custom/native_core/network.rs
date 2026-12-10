use super::{
    security::{action, buttons, group, toggle},
    settings_grant as grant,
};
use crate::{common::CheckTestNatType, ipc, ui_interface};
use base::config::keys::{
    OPTION_DIRECT_SERVER, OPTION_HIDE_NETWORK_SETTINGS, OPTION_HIDE_PROXY_SETTINGS,
    OPTION_HIDE_SECURITY_SETTINGS, OPTION_MD_IP_DIRECT, OPTION_MD_NATIVE_CORE,
    OPTION_MD_TAILNET_ENABLED, OPTION_PROXY_URL,
};
use hbb_common::config::{self, Config, LocalConfig, Socks5Server};
use serde::Deserialize;
use serde_json::{json, Value};
use url::Url;

const SOCKS: &str = "socks";
const SOCKS_IPC: &str = "md-native-settings-option:socks";
const SOCKS_SUMMARY: &str = "socks-summary";
const SOCKS_SUMMARY_IPC: &str = "md-native-settings-option:socks-summary";

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Live {
    window: u64,
    busy: bool,
    logged_in: bool,
    built_in: bool,
    message: Option<String>,
    relay_error: Option<String>,
    proxy_summary: String,
    fingerprint_text: Option<String>,
    fingerprint_available: bool,
    tailnet: Tailnet,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Tailnet {
    state: String,
    enabled: bool,
    busy: bool,
    vault_key: bool,
    summary: String,
    error: String,
}

fn field(id: &str, label: &str, placeholder: &str, secure: bool) -> Value {
    let mut field = json!({"t": "field", "id": id, "label": label, "placeholder": placeholder});
    if secure {
        field["secure"] = json!(true);
    }
    field
}

fn tailnet_group(tailnet: &Tailnet, locked: bool) -> Option<Value> {
    if matches!(tailnet.state.as_str(), "unknown" | "unavailable") {
        return None;
    }
    let ready = !tailnet.busy;
    let mut rows = vec![toggle(
        "tailnetOn",
        "使用内置 Tailscale",
        tailnet.enabled,
        None,
    )];
    if tailnet.enabled {
        let status = match tailnet.state.as_str() {
            "running" => buttons(
                "已连接",
                &tailnet.summary,
                vec![action("tailnetLogout", "退出登录", ready, false)],
            ),
            "needs_login" => {
                let mut buttons_list = Vec::new();
                if tailnet.vault_key {
                    buttons_list.push(action("tailnetVault", "使用保险箱里的密钥", ready, false));
                }
                buttons_list.extend([
                    action("tailnetKey", "使用授权密钥", ready, false),
                    action("tailnetWeb", "网页登录", ready, true),
                ]);
                buttons(
                    "尚未登录",
                    "登录你的 Tailscale 账号，把本机加入 tailnet。",
                    buttons_list,
                )
            }
            "error" => buttons(
                "启动失败",
                &tailnet.error,
                vec![action("tailnetRetry", "重试", ready, false)],
            ),
            _ => json!({"t": "button", "title": "正在启动…", "buttons": [], "muted": true}),
        };
        rows.push(status);
    }
    let mut group = group(locked, rows);
    group["header"] = json!("内置 Tailscale");
    group["footer"] = json!("没有安装 Tailscale 应用的设备可以用它加入你的 tailnet。两台设备都在同一个 tailnet 时，按 ID 连接时会自动经 tailnet 直连，不需要中继。无需管理员权限，不会添加虚拟网卡。");
    Some(group)
}

fn project(live: &Live, locked: bool, ip_direct: bool, direct: bool) -> Vec<Value> {
    let mut relay = group(
        locked,
        vec![
            field("relay", "中继地址", "host 或 host:21117", false),
            field("relayKey", "中继密钥", "中继服务器的公钥，可留空", true),
        ],
    );
    relay["header"] = json!("中继服务器");
    relay["action"] = json!({"id": "relayGuide", "label": "如何部署"});
    relay["footer"] = json!(live.relay_error.as_deref().unwrap_or(if live.logged_in {
        "中继设置会自动同步到你登录的其他设备。由你发起连接时，对方也会使用你的中继。"
    } else {
        "只在设备之间无法直连时使用。登录账号后，中继设置会自动同步到你的其他设备。"
    }));

    let mut actions = vec![action("test", "测试连接", !live.busy, false)];
    if live.logged_in {
        actions.push(action("sync", "从账号同步", !live.busy, false));
    }
    actions.push(action("save", "保存", !live.busy, true));
    let mut server = group(
        locked,
        vec![
            field(
                "idServer",
                "ID 服务器",
                if live.built_in {
                    "留空使用内置服务器"
                } else {
                    "host 或 host:21116"
                },
                false,
            ),
            field("key", "Key", "服务器公钥", true),
            field("api", "账号服务器", "留空使用内置服务器", false),
            json!({
                "t": "button", "title": live.message.as_deref().unwrap_or(if live.busy { "正在处理…" } else { "" }),
                "muted": true, "buttons": actions,
            }),
        ],
    );
    server["header"] = json!("ID 服务器");
    server["footer"] = json!(if live.built_in {
        "当前使用内置 ID 服务器。如需使用自建服务器，填写地址和公钥后保存。"
    } else if live.logged_in {
        "保存后会同步到你的账号，在其他设备登录即可自动使用。"
    } else {
        "登录账号后，服务器设置会随账号同步到你的其他设备。"
    });

    let mut proxy = Vec::new();
    if !live.proxy_summary.is_empty() {
        proxy.push(action("clearProxy", "清除", true, false));
    }
    proxy.push(action("proxy", "设置", true, false));
    let mut access = vec![
        buttons("代理设置", if live.proxy_summary.is_empty() { "不使用代理" } else { &live.proxy_summary }, proxy),
        toggle("ipDirect", "允许通过 IP 地址连接", ip_direct,
            Some("其他设备可输入本机 IP 地址直接连接，连接全程加密。同一局域网内按 ID 连接时会自动直连，无需开启。")),
    ];
    if ip_direct {
        access.push(buttons(
            "本机身份指纹",
            live.fingerprint_text.as_deref().unwrap_or_default(),
            vec![action(
                "copyFingerprint",
                "复制",
                live.fingerprint_available,
                false,
            )],
        ));
    }
    access.push(toggle(
        "directAccess",
        "兼容旧版客户端",
        direct,
        Some("允许 RustDesk 等旧版客户端通过 IP 地址连接。这类连接不加密，只在可信的网络中开启。"),
    ));
    let mut groups = vec![relay, server, group(locked, access)];
    groups.extend(tailnet_group(&live.tailnet, locked));
    groups
}

fn allowed() -> bool {
    !config::is_disable_settings()
        && ui_interface::get_builtin_option(OPTION_HIDE_NETWORK_SETTINGS) != "Y"
}

fn can_read_proxy() -> bool {
    allowed() && ui_interface::get_builtin_option(OPTION_HIDE_PROXY_SETTINGS) != "Y"
}

fn can_proxy() -> bool {
    can_read_proxy() && !ui_interface::is_option_fixed(OPTION_PROXY_URL)
}

fn can_direct() -> bool {
    allowed()
        && !config::is_outgoing_only()
        && ui_interface::get_builtin_option(OPTION_HIDE_SECURITY_SETTINGS) != "Y"
}

pub(crate) fn snapshot(input: &str) -> String {
    let Ok(live) = serde_json::from_str::<Live>(input) else {
        return String::new();
    };
    let state = grant::status(live.window);
    if state == "closed" {
        return String::new();
    }
    let mut ip_direct = false;
    let mut direct = false;
    if !config::is_outgoing_only() {
        ip_direct = ui_interface::get_option(OPTION_MD_IP_DIRECT) == "Y";
        direct = config::option2bool(
            OPTION_DIRECT_SERVER,
            &ui_interface::get_option(OPTION_DIRECT_SERVER),
        );
    }
    let mut groups = project(
        &live,
        !matches!(state, "none" | "unlocked"),
        ip_direct,
        direct,
    );
    for rows in groups
        .iter_mut()
        .filter_map(|group| group["rows"].as_array_mut())
    {
        for row in rows {
            let enabled = match row["id"].as_str() {
                Some("ipDirect") => {
                    can_direct() && !ui_interface::is_option_fixed(OPTION_MD_IP_DIRECT)
                }
                Some("directAccess") => {
                    can_direct() && !ui_interface::is_option_fixed(OPTION_DIRECT_SERVER)
                }
                Some("tailnetOn") => {
                    allowed() && !ui_interface::is_option_fixed(OPTION_MD_TAILNET_ENABLED)
                }
                _ => true,
            };
            if !enabled {
                row["enabled"] = json!(false);
            }
            if let Some(buttons) = row.get_mut("buttons").and_then(Value::as_array_mut) {
                for button in buttons {
                    if matches!(button["id"].as_str(), Some("proxy" | "clearProxy")) && !can_proxy()
                    {
                        button["enabled"] = json!(false);
                    }
                }
            }
        }
    }
    json!(groups).to_string()
}

pub(crate) fn is_server_option(key: &str) -> bool {
    matches!(
        key,
        OPTION_MD_IP_DIRECT
            | OPTION_DIRECT_SERVER
            | OPTION_MD_TAILNET_ENABLED
            | SOCKS
            | SOCKS_SUMMARY
    )
}

pub(crate) fn server_change(key: &str, value: Option<String>) -> ipc::Data {
    let reply_key = format!("md-native-settings-option:{key}");
    if key == SOCKS_SUMMARY {
        return if value.is_none() && can_read_proxy() {
            ipc::Data::Config((reply_key, Some(local_proxy_summary())))
        } else {
            ipc::Data::SecurityConfigError("Proxy summary is unavailable".into())
        };
    }
    if key == SOCKS {
        if !can_proxy() {
            return ipc::Data::SecurityConfigError("Proxy setting is unavailable".into());
        }
        if let Some(value) = value {
            let Ok(expected) = serde_json::from_str::<Socks5Server>(&value) else {
                return ipc::Data::SecurityConfigError("Invalid proxy settings".into());
            };
            let expected = (!expected.proxy.is_empty()).then_some(expected);
            Config::set_socks(expected.clone());
            crate::rendezvous_mediator::RendezvousMediator::restart();
            if expected.is_some() && Config::get_socks() != expected {
                return ipc::Data::SecurityConfigError("Proxy setting was not confirmed".into());
            }
            return ipc::Data::Config((reply_key, Some("ok".into())));
        }
        let current = Config::get_socks();
        return ipc::Data::Config((reply_key, serde_json::to_string(&current).ok()));
    }
    if let Some(value) = value {
        if !allowed()
            || ui_interface::is_option_fixed(key)
            || (key != OPTION_MD_TAILNET_ENABLED && !can_direct())
            || !matches!(value.as_str(), "" | "Y" | "N")
        {
            return ipc::Data::SecurityConfigError("Network setting is unavailable".into());
        }
        Config::set_option(key.to_owned(), value.clone());
        if Config::get_option(key) != value {
            return ipc::Data::SecurityConfigError("Network setting was not confirmed".into());
        }
    }
    ipc::Data::Config((reply_key, Some(Config::get_option(key))))
}

fn current_proxy() -> Option<Option<Socks5Server>> {
    let raw = ipc::get_config(SOCKS_IPC).ok().flatten()?;
    serde_json::from_str(&raw).ok()
}

fn format_proxy(proxy: &str) -> Option<String> {
    let proxy = proxy.trim();
    let url = if proxy.contains("://") {
        Url::parse(proxy)
    } else {
        Url::parse(&format!("socks5://{proxy}"))
    }
    .ok()?;
    let host = url.host_str().filter(|host| !host.is_empty())?;
    let port = url
        .port()
        .map_or_else(String::new, |port| format!(":{port}"));
    Some(format!(
        "{} {host}{port}",
        url.scheme().to_ascii_uppercase()
    ))
}

fn local_proxy_summary() -> String {
    Config::get_socks()
        .and_then(|proxy| format_proxy(&proxy.proxy))
        .unwrap_or_default()
}

pub(crate) fn proxy_summary() -> String {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" || !can_read_proxy() {
        return String::new();
    }
    ipc::get_config(SOCKS_SUMMARY_IPC)
        .ok()
        .flatten()
        .unwrap_or_else(local_proxy_summary)
}

#[derive(Deserialize)]
struct Request {
    window: u64,
    id: String,
    #[serde(default)]
    value: Value,
}

fn proxy_for_validation(proxy: &str) -> &str {
    proxy.split("://").nth(1).unwrap_or(proxy)
}

pub(crate) fn command(input: &str) -> String {
    let Ok(Request { window, id, value }) = serde_json::from_str::<Request>(input) else {
        return "failed".into();
    };
    let _write = grant::WRITE.lock().unwrap();
    if !allowed() || !grant::authorized(window) {
        return "failed".into();
    }
    if matches!(id.as_str(), "proxyRead" | "proxySave" | "clearProxy") {
        if !can_proxy() {
            return "failed".into();
        }
        if id == "proxyRead" {
            if let Some(proxy) = current_proxy() {
                if grant::authorized(window) {
                    return serde_json::to_string(&proxy).unwrap_or_default();
                }
            }
            return "failed".into();
        }
        let proxy = if id == "clearProxy" {
            Socks5Server {
                proxy: String::new(),
                username: String::new(),
                password: String::new(),
            }
        } else {
            let Ok(proxy) = serde_json::from_value::<Socks5Server>(value) else {
                return "failed".into();
            };
            Socks5Server {
                proxy: proxy.proxy.trim().into(),
                username: proxy.username.trim().into(),
                password: proxy.password.trim().into(),
            }
        };
        if !proxy.proxy.is_empty() {
            let error = ui_interface::test_if_valid_server(
                proxy_for_validation(&proxy.proxy).to_owned(),
                false,
            );
            if !error.is_empty() {
                return json!({"error": error}).to_string();
            }
        }
        if !can_proxy() || !grant::authorized(window) {
            return "failed".into();
        }
        let Ok(encoded) = serde_json::to_string(&proxy) else {
            return "failed".into();
        };
        let written = ipc::set_config(SOCKS_IPC, encoded).is_ok();
        let Some(actual) = current_proxy() else {
            return "failed".into();
        };
        let expected = (!proxy.proxy.is_empty()).then_some(&proxy);
        let confirmed = written && (expected.is_none() || actual.as_ref() == expected);
        let _nat = CheckTestNatType::new();
        Config::set_socks(if confirmed && expected.is_none() {
            None
        } else {
            actual
        });
        return if confirmed { "ok" } else { "failed" }.into();
    }
    let key = match id.as_str() {
        "ipDirect" => OPTION_MD_IP_DIRECT,
        "directAccess" => OPTION_DIRECT_SERVER,
        "tailnetOn" => OPTION_MD_TAILNET_ENABLED,
        _ => return "failed".into(),
    };
    let Some(on) = value.as_bool() else {
        return "failed".into();
    };
    if ui_interface::is_option_fixed(key) || (key != OPTION_MD_TAILNET_ENABLED && !can_direct()) {
        return "failed".into();
    }
    let value = if on {
        "Y"
    } else if id == "directAccess" && !crate::common::is_custom_client() {
        ""
    } else {
        "N"
    };
    if ui_interface::set_native_settings_option(key, value.into()).is_ok() {
        "ok".into()
    } else {
        "failed".into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn network_form_matches_dart_with_the_shared_grant() {
        let fixtures: Vec<Value> =
            serde_json::from_str(include_str!("network_fixtures.json")).unwrap();
        for case in fixtures {
            let live = Live::deserialize(&case["live"]).unwrap();
            let groups = project(
                &live,
                case["locked"] == true,
                case["ipDirect"] == true,
                case["direct"] == true,
            );
            let rows: Vec<_> = groups
                .iter()
                .flat_map(|group| group["rows"].as_array().unwrap())
                .collect();
            let shape = json!({
                "lockedGroups": groups.iter().filter(|g| g["locked"] == true).count(),
                "fields": rows.iter().filter(|r| r["t"] == "field")
                    .map(|r| json!([r["id"], r["secure"] == true, r["placeholder"]])).collect::<Vec<_>>(),
                "toggles": rows.iter().filter(|r| r["t"] == "toggle")
                    .map(|r| json!([r["id"], r["value"]])).collect::<Vec<_>>(),
                "buttons": rows.iter().filter_map(|r| r["buttons"].as_array()).flatten()
                    .map(|b| json!([b["id"], b["enabled"]])).collect::<Vec<_>>(),
            });
            assert_eq!(shape, case["form"]);
        }
    }

    #[test]
    fn proxy_validation_keeps_the_existing_host_port_rules() {
        for (proxy, target) in [
            ("proxy.invalid:1080", "proxy.invalid:1080"),
            ("socks5://proxy.invalid:1080", "proxy.invalid:1080"),
            ("https://[2001:db8::1]:443", "[2001:db8::1]:443"),
        ] {
            assert_eq!(proxy_for_validation(proxy), target);
        }
        let proxy = Socks5Server {
            proxy: "proxy.invalid:1080".into(),
            username: String::new(),
            password: String::new(),
        };
        let saved: Socks5Server =
            serde_json::from_str(&serde_json::to_string(&proxy).unwrap()).unwrap();
        assert_eq!(proxy, saved);
    }

    #[test]
    fn proxy_summary_contains_only_the_scheme_host_and_port() {
        for (input, expected) in [
            (" proxy.invalid:1080 ", "SOCKS5 proxy.invalid:1080"),
            (
                "https://user:password@[2001:db8::1]:8443/path",
                "HTTPS [2001:db8::1]:8443",
            ),
            ("https://proxy.invalid:443", "HTTPS proxy.invalid"),
        ] {
            assert_eq!(format_proxy(input).as_deref(), Some(expected));
        }
        assert_eq!(format_proxy(""), None);
    }
}
