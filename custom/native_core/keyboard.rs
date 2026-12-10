use crate::keyboard::{input_source, shortcuts};
use base::config::keys::{
    OPTION_KEYBOARD_MODE, OPTION_KEYBOARD_SHORTCUTS, OPTION_MD_LOCAL_SHORTCUTS,
    OPTION_MD_NATIVE_CORE,
};
use hbb_common::{
    config::{self, LocalConfig, UserDefaultConfig},
    sha2::{Digest, Sha256},
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

const LOCAL_KEYS: [&str; 2] = [OPTION_KEYBOARD_SHORTCUTS, OPTION_MD_LOCAL_SHORTCUTS];
const MODIFIERS: [&str; 4] = ["primary", "ctrl", "alt", "shift"];
const MODES: [&str; 3] = ["map", "translate", "legacy"];
const LOCAL_ACTION: &str = "md_local_only_";

#[derive(Deserialize)]
struct Catalog {
    actions: Vec<(String, String)>,
}

impl Catalog {
    fn contains(&self, id: &str) -> bool {
        self.actions.iter().any(|(action, _)| action == id)
    }

    fn defaults(&self, macos: bool) -> Vec<shortcuts::Binding> {
        shortcuts::default_bindings()
            .into_iter()
            .filter(|b| {
                self.contains(&b.action)
                    && !(macos && b.action == shortcuts::action_id::SEND_CTRL_ALT_DEL)
            })
            .collect()
    }
}

#[derive(Deserialize, Serialize)]
struct Chord {
    key: String,
    mods: Vec<String>,
}

impl Chord {
    fn parsed(value: &Value) -> Option<Self> {
        let chord = Self::deserialize(value).ok()?;
        chord
            .mods
            .iter()
            .all(|m| MODIFIERS.contains(&m.as_str()))
            .then_some(chord)
    }

    fn normalize(mut self, macos: bool) -> Option<Self> {
        let key = self.key.as_str();
        let valid_key = matches!(
            key.as_bytes(),
            [b'a'..=b'z']
                | [b'd', b'i', b'g', b'i', b't', b'0'..=b'9']
                | [b'f', b'1'..=b'9']
                | [b'f', b'1', b'0'..=b'2']
        ) || matches!(
            key,
            "delete"
                | "backspace"
                | "enter"
                | "tab"
                | "space"
                | "arrow_left"
                | "arrow_right"
                | "arrow_up"
                | "arrow_down"
                | "home"
                | "end"
                | "page_up"
                | "page_down"
                | "insert"
        );
        if !valid_key
            || self.mods.is_empty()
            || self
                .mods
                .iter()
                .any(|m| !MODIFIERS.contains(&m.as_str()) || (!macos && m == "ctrl"))
        {
            return None;
        }
        self.mods = MODIFIERS
            .iter()
            .filter(|&m| self.mods.iter().any(|v| v == m))
            .map(|m| (*m).to_owned())
            .collect();
        Some(self)
    }

    fn matches(&self, other: &Self) -> bool {
        self.key == other.key && MODIFIERS.iter().all(|&m| self.has(m) == other.has(m))
    }

    fn has(&self, modifier: &str) -> bool {
        self.mods.iter().any(|m| m == modifier)
    }

    fn keycaps(&self, macos: bool, local: bool) -> Vec<String> {
        let caps = if local {
            [
                ("ctrl", "⌃"),
                ("alt", "⌥"),
                ("shift", "⇧"),
                ("primary", "⌘"),
            ]
        } else if macos {
            [
                ("primary", "⌘"),
                ("ctrl", "⌃"),
                ("alt", "⌥"),
                ("shift", "⇧"),
            ]
        } else {
            [
                ("primary", "Ctrl"),
                ("ctrl", "Ctrl"),
                ("alt", "Alt"),
                ("shift", "Shift"),
            ]
        };
        let mut keys: Vec<String> = caps
            .into_iter()
            .filter(|(m, _)| self.has(m))
            .map(|(_, cap)| cap.to_owned())
            .collect();
        let key = match self.key.as_str() {
            "enter" if macos => "↩",
            "enter" => "Enter",
            "delete" => "Del",
            "backspace" if local => "⌫",
            "backspace" => "Backspace",
            "tab" => "Tab",
            "space" => "Space",
            "arrow_left" if macos => "←",
            "arrow_right" if macos => "→",
            "arrow_up" if macos => "↑",
            "arrow_down" if macos => "↓",
            "arrow_left" => "Left",
            "arrow_right" => "Right",
            "arrow_up" => "Up",
            "arrow_down" => "Down",
            "home" if !local => "Home",
            "end" if !local => "End",
            "page_up" if !local => "PgUp",
            "page_down" if !local => "PgDn",
            "insert" if !local => "Ins",
            key => {
                let cap = key
                    .strip_prefix("digit")
                    .map(str::to_owned)
                    .unwrap_or_else(|| key.to_uppercase());
                if local {
                    keys.push(cap);
                } else {
                    keys.extend(cap.split('+').map(str::to_owned));
                }
                return keys;
            }
        };
        keys.push(key.to_owned());
        keys
    }
}

fn binding_id(binding: &Value) -> Option<&str> {
    binding["action"].as_str()
}

fn read_bindings(config: &Map<String, Value>) -> Vec<Value> {
    config
        .get("bindings")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|binding| binding_id(binding).is_some() && Chord::parsed(binding).is_some())
        .cloned()
        .collect()
}

struct Settings {
    raw: [String; 2],
    mode: String,
    show_modes: bool,
}

impl Settings {
    fn read() -> Self {
        Self {
            raw: LocalConfig::option_values(LOCAL_KEYS),
            mode: UserDefaultConfig::load().get(OPTION_KEYBOARD_MODE),
            show_modes: !config::is_incoming_only()
                && input_source::get_supported_input_source()
                    .iter()
                    .any(|(source, _)| source != input_source::CONFIG_INPUT_SOURCE_2),
        }
    }

    fn stamp(&self) -> String {
        let mut digest = Sha256::new();
        for value in [&self.raw[0], &self.raw[1], &self.mode] {
            digest.update((value.len() as u64).to_le_bytes());
            digest.update(value);
        }
        digest.update([u8::from(self.show_modes)]);
        format!("{:x}", digest.finalize())
    }

    fn functional(&self) -> Map<String, Value> {
        serde_json::from_str(&self.raw[0]).unwrap_or_default()
    }

    fn local(&self) -> Vec<Chord> {
        serde_json::from_str::<Vec<Value>>(&self.raw[1])
            .unwrap_or_default()
            .iter()
            .filter_map(Chord::parsed)
            .collect()
    }

    fn groups(&self, catalog: &Catalog, macos: bool) -> Vec<Value> {
        let functional = self.functional();
        let enabled = functional.get("enabled") == Some(&Value::Bool(true));
        let mut toggle =
            json!({"t": "toggle", "id": "shortcuts", "title": "启用功能快捷键", "value": enabled});
        let mut functional_group = json!({
            "header": "功能快捷键",
            "footer": "按下以下快捷键时，只在本机触发对应功能，不会发送到被控端。",
        });
        if !enabled {
            toggle["desc"] = json!("开启后可在远控时用快捷键操作本机功能。");
        }
        let mut rows = vec![toggle];
        if enabled {
            let bindings = read_bindings(&functional);
            functional_group["action"] = json!({"id": "resetShortcuts", "label": "还原默认"});
            rows.extend(catalog.actions.iter().map(|(id, label)| {
                let caps = bindings
                    .iter()
                    .find(|b| binding_id(b) == Some(id))
                    .and_then(Chord::parsed)
                    .map_or_else(Vec::new, |chord| chord.keycaps(macos, false));
                json!({
                    "t": "keys", "title": label, "keys": caps, "empty": "未设置",
                    "buttons": [{"id": format!("key:{id}"), "label": "编辑", "enabled": true}],
                })
            }));
        }
        functional_group["rows"] = json!(rows);
        let mut groups = vec![functional_group];
        if macos {
            let mut rows: Vec<_> = self
                .local()
                .iter()
                .enumerate()
                .map(|(i, chord)| {
                    json!({
                        "t": "keys", "title": "控制端快捷键 {0}", "number": i + 1,
                        "keys": chord.keycaps(true, true), "empty": "未设置",
                        "buttons": [
                            {"id": format!("localKey:{i}"), "label": "编辑", "enabled": true},
                            {"id": format!("localDel:{i}"), "label": "删除", "enabled": true},
                        ],
                    })
                })
                .collect();
            if rows.is_empty() {
                rows.push(json!({
                    "t": "keys", "title": "控制端快捷键", "keys": [], "empty": "未设置",
                    "buttons": [{"id": "addLocalShortcutRow", "label": "添加", "enabled": true}],
                }));
            }
            groups.push(json!({
                "header": "仅控制端响应的快捷键",
                "footer": "远控时按下以下快捷键，仅在控制端本地响应，不会发送到被控端。",
                "action": {"id": "addLocalShortcut", "label": "添加控制端快捷键"},
                "rows": rows,
            }));
        }
        if self.show_modes {
            groups.push(json!({"header": "远控时的键盘输入", "rows": [{
                "t": "select", "id": "keyboardMode", "title": "键盘模式",
                "options": ["映射模式", "翻译模式", "传统模式"],
                "index": MODES.iter().position(|&m| m == self.mode).unwrap_or_default(),
                "desc": "映射模式按物理按键发送；翻译模式按输入的字符发送。",
            }]}));
        }
        groups
    }
}

#[derive(Deserialize)]
struct Request {
    stamp: String,
    #[serde(flatten)]
    catalog: Catalog,
    #[serde(flatten)]
    action: Action,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Action {
    Toggle {
        enabled: bool,
    },
    Mode {
        index: usize,
    },
    Reset,
    Edit {
        id: String,
        chord: Chord,
        replace: Option<String>,
    },
    EditLocal {
        index: Option<usize>,
        chord: Chord,
        replace: Option<String>,
    },
    DeleteLocal {
        index: usize,
    },
}

fn conflict<'a>(bindings: &'a [Value], except: Option<&str>, chord: &Chord) -> Option<&'a str> {
    bindings.iter().find_map(|entry| {
        let id = binding_id(entry)?;
        (Some(id) != except && chord.matches(&Chord::parsed(entry)?)).then_some(id)
    })
}

fn local_updates(
    settings: &Settings,
    catalog: &Catalog,
    action: Action,
    macos: bool,
) -> Option<Vec<(&'static str, String)>> {
    let mut config = settings.functional();
    let enabled = config.get("enabled") == Some(&Value::Bool(true));
    let mut bindings = read_bindings(&config);
    let mut local = settings.local();
    let mut updates = Vec::new();
    match action {
        Action::Toggle { enabled } => {
            config.insert("enabled".into(), json!(enabled));
            if config.contains_key("bindings") {
                config.insert("bindings".into(), json!(bindings));
            } else if enabled {
                config.insert("bindings".into(), json!(catalog.defaults(macos)));
            }
        }
        Action::Reset if enabled => {
            config.insert("bindings".into(), json!(catalog.defaults(macos)));
        }
        Action::Edit { id, chord, replace } if enabled && catalog.contains(&id) => {
            let chord = chord.normalize(macos)?;
            if conflict(&bindings, Some(&id), &chord) != replace.as_deref() {
                return None;
            }
            bindings.retain(|b| binding_id(b) != Some(&id) && binding_id(b) != replace.as_deref());
            bindings.push(json!({"action": id, "key": chord.key, "mods": chord.mods}));
            config.insert("bindings".into(), json!(bindings));
        }
        Action::EditLocal {
            index,
            chord,
            replace,
        } if macos => {
            let chord = chord.normalize(true)?;
            if index.is_some_and(|i| i >= local.len()) {
                return None;
            }
            let functional = conflict(&bindings, None, &chord);
            let other = local
                .iter()
                .enumerate()
                .position(|(i, c)| Some(i) != index && c.matches(&chord));
            let local_id = other.map(|i| format!("{LOCAL_ACTION}{i}"));
            if functional.or(local_id.as_deref()) != replace.as_deref() {
                return None;
            }
            if let Some(i) = index {
                local[i] = chord;
            } else {
                local.push(chord);
            }
            if let Some(id) = functional {
                config.insert(
                    "bindings".into(),
                    json!(bindings
                        .iter()
                        .filter(|b| binding_id(b) != Some(id))
                        .collect::<Vec<_>>()),
                );
                updates.push((OPTION_KEYBOARD_SHORTCUTS, Value::Object(config).to_string()));
            } else if let Some(i) = other {
                local.remove(i);
            }
            updates.push((OPTION_MD_LOCAL_SHORTCUTS, json!(local).to_string()));
            return Some(updates);
        }
        Action::DeleteLocal { index } if macos && index < local.len() => {
            local.remove(index);
            return Some(vec![(OPTION_MD_LOCAL_SHORTCUTS, json!(local).to_string())]);
        }
        _ => return None,
    }
    Some(vec![(
        OPTION_KEYBOARD_SHORTCUTS,
        Value::Object(config).to_string(),
    )])
}

pub(crate) fn snapshot(input: &str) -> String {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        return String::new();
    }
    let Ok(catalog) = serde_json::from_str(input) else {
        return String::new();
    };
    let settings = Settings::read();
    json!({
        "stamp": settings.stamp(),
        "groups": settings.groups(&catalog, cfg!(target_os = "macos")),
    })
    .to_string()
}

pub(crate) fn write(input: &str) -> &'static str {
    let _write = super::settings_grant::WRITE.lock().unwrap();
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" || config::is_incoming_only() {
        return "denied";
    }
    let Ok(request) = serde_json::from_str::<Request>(input) else {
        return "invalid";
    };
    let settings = Settings::read();
    if settings.stamp() != request.stamp {
        return "stale";
    }
    if let Action::Mode { index } = request.action {
        let Some(&mode) = MODES.get(index) else {
            return "invalid";
        };
        if !settings.show_modes || crate::ui_interface::is_option_fixed(OPTION_KEYBOARD_MODE) {
            return "denied";
        }
        UserDefaultConfig::load().set(OPTION_KEYBOARD_MODE.into(), mode.into());
        return if UserDefaultConfig::load().get(OPTION_KEYBOARD_MODE) == mode {
            "ok"
        } else {
            "failed"
        };
    }
    if crate::ui_interface::is_option_fixed(OPTION_KEYBOARD_SHORTCUTS) {
        return "denied";
    }
    let Some(updates) = local_updates(
        &settings,
        &request.catalog,
        request.action,
        cfg!(target_os = "macos"),
    ) else {
        return "invalid";
    };
    if updates.iter().any(|(key, _)| {
        *key == OPTION_MD_LOCAL_SHORTCUTS && crate::ui_interface::is_option_fixed(key)
    }) {
        return "denied";
    }
    match LocalConfig::update_options_if(LOCAL_KEYS, &settings.raw, &updates) {
        Ok(true) => {
            if updates
                .iter()
                .any(|(key, _)| *key == OPTION_KEYBOARD_SHORTCUTS)
            {
                shortcuts::reload_from_config();
            }
            "ok"
        }
        Ok(false) => "stale",
        Err(_) => "failed",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keyboard_groups_match_dart() {
        let fixtures: Vec<Value> =
            serde_json::from_str(include_str!("keyboard_fixtures.json")).unwrap();
        for case in fixtures {
            let catalog = Catalog::deserialize(&case).unwrap();
            let settings = Settings {
                raw: [case["config"].to_string(), case["local"].to_string()],
                mode: case["mode"].as_str().unwrap().to_owned(),
                show_modes: case["showModes"] == true,
            };
            assert_eq!(
                json!(settings.groups(&catalog, case["macos"] == true)),
                case["groups"]
            );
        }
    }

    #[test]
    fn keyboard_enabling_retains_explicitly_empty_bindings_and_pass_through() {
        let mut settings = Settings {
            raw: [
                r#"{"pass_through":true,"bindings":[]}"#.into(),
                String::new(),
            ],
            mode: "map".into(),
            show_modes: true,
        };
        let catalog = Catalog {
            actions: vec![
                ("send_ctrl_alt_del".into(), "Send Ctrl Alt Del".into()),
                ("toggle_fullscreen".into(), "Full Screen".into()),
            ],
        };
        let enable = |s: &Settings| -> Value {
            let updates =
                local_updates(s, &catalog, Action::Toggle { enabled: true }, true).unwrap();
            serde_json::from_str(&updates[0].1).unwrap()
        };
        assert_eq!(
            enable(&settings),
            json!({"enabled": true, "pass_through": true, "bindings": []})
        );
        settings.raw[0] = "{}".into();
        assert_eq!(
            enable(&settings)["bindings"],
            json!([
                {"action":"toggle_fullscreen", "mods":["primary","alt","shift"], "key":"enter"}
            ])
        );
    }

    #[test]
    fn keyboard_replacement_matches_the_recorder_and_normalizes_modifiers() {
        let settings = Settings {
            raw: [
                r#"{"enabled":true,"pass_through":true,"bindings":[{"action":"screenshot","mods":["primary","shift"],"key":"enter"}]}"#.into(),
                r#"[{"mods":["primary"],"key":"tab"}]"#.into(),
            ],
            mode: "map".into(),
            show_modes: true,
        };
        let edit = |replace: &str| {
            let request: Request = serde_json::from_value(json!({
                "actions": [["screenshot", "Screenshot"]],
                "stamp": settings.stamp(),
                "op": "editLocal",
                "index": 0,
                "replace": replace,
                "chord": {"mods": ["shift", "primary", "shift"], "key": "enter"},
            }))
            .unwrap();
            local_updates(&settings, &request.catalog, request.action, true)
        };
        assert!(edit("md_local_only_0").is_none());
        let updates = edit("screenshot").unwrap();
        let function: Value = serde_json::from_str(&updates[0].1).unwrap();
        let local: Value = serde_json::from_str(&updates[1].1).unwrap();
        assert_eq!(
            function,
            json!({"enabled": true, "pass_through": true, "bindings": []})
        );
        assert_eq!(
            local,
            json!([{"mods": ["primary", "shift"], "key": "enter"}])
        );
        let keys: Vec<(String, u32)> = serde_json::from_str(include_str!(
            "../../flutter/test/fixtures/shortcut_key_usb_hid.json"
        ))
        .unwrap();
        for (key, _) in keys {
            assert!(Chord {
                key,
                mods: vec!["primary".into()]
            }
            .normalize(false)
            .is_some());
        }
    }
}
