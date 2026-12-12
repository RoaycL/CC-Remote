use serde::Deserialize;
use serde_json::{json, Value};

use locale::Locale;

mod account;
pub(crate) mod account_data;
pub(crate) mod account_events;
mod address_book;
mod address_book_write;
mod all_devices;
mod assist_page;
pub(crate) mod auth;
pub(crate) mod bootstrap;
pub(crate) mod device_commands;
mod device_detail;
pub(crate) mod device_http;
pub(crate) mod device_metadata;
mod devices;
mod directory;
mod favorites;
mod ffi;
pub(crate) mod general;
mod incoming;
mod locale;
mod lock_cover;
pub(crate) mod port_forward;
pub(crate) mod power_wake;
pub(crate) mod profile;
mod service_notice;
pub(crate) mod sessions;
mod top_bar;
mod ui_style;

pub(crate) mod update;
pub(crate) mod wallpaper;

pub(crate) mod keyboard;
pub(crate) mod network;
pub(crate) mod security;
pub(crate) mod settings_grant;

pub(crate) fn desktop_styles() -> String {
    use ui_style::{resolve, DESKTOP, OPTION};
    let saved = crate::get_local_option(OPTION);
    let choices: Vec<_> = DESKTOP.iter().map(|s| json!({
        "id": s.id, "action": s.action, "label": s.label, "switchLabel": s.switch_label,
    })).collect();
    json!({
        "option": OPTION, "selected": resolve(DESKTOP, &saved).map(|s| s.id),
        "choices": choices,
    }).to_string()
}

pub(crate) fn is_settings_option(key: &str) -> bool {
    security::is_server_option(key) || network::is_server_option(key)
}

pub(crate) fn change_settings_option(key: &str, value: Option<String>) -> crate::ipc::Data {
    static SERVICE_WRITE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _write = SERVICE_WRITE.lock().unwrap();
    let _restart = value.as_ref().map(|_| crate::ipc::CheckIfRestart::new());
    let _nat = value
        .as_ref()
        .map(|_| crate::common::CheckTestNatType::new());
    if network::is_server_option(key) {
        network::server_change(key, value)
    } else {
        security::server_change(key, value)
    }
}

#[derive(Debug, PartialEq, Eq)]
#[repr(i32)]
enum Status {
    Ok = 0,
    Unavailable = 1,
    Invalid = 2,
    Stale = 3,
    AlreadyStarted = 4,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Event {
    Context {
        revision: u64,
        payload: Context,
    },
    Activate {
        revision: u64,
        payload: Activation,
    },
    #[serde(rename = "devices_context")]
    DevicesContext {
        revision: u64,
        payload: devices::Context,
    },
    #[serde(rename = "devices_activate")]
    DevicesActivate {
        revision: u64,
        payload: Activation,
    },
    #[serde(rename = "all_devices_context")]
    AllDevicesContext {
        revision: u64,
        payload: all_devices::Context,
    },
    #[serde(rename = "all_devices_activate")]
    AllDevicesActivate {
        revision: u64,
        payload: all_devices::Action,
    },
    #[serde(rename = "favorites_context")]
    FavoritesContext {
        revision: u64,
        payload: favorites::Context,
    },
    #[serde(rename = "favorites_activate")]
    FavoritesActivate {
        revision: u64,
        payload: favorites::Action,
    },
    #[serde(rename = "assist_page_context")]
    AssistPageContext {
        revision: u64,
        payload: assist_page::Context,
    },
    #[serde(rename = "assist_page_activate")]
    AssistPageActivate {
        revision: u64,
        payload: assist_page::Action,
    },
    #[serde(rename = "account_context")]
    AccountContext {
        revision: u64,
        payload: account::Context,
    },
    #[serde(rename = "top_bar_context")]
    TopBarContext {
        revision: u64,
        payload: top_bar::Context,
    },
    #[serde(rename = "top_bar_activate")]
    TopBarActivate {
        revision: u64,
        payload: top_bar::Action,
    },
    #[serde(rename = "service_notice_context")]
    ServiceNoticeContext {
        revision: u64,
        payload: service_notice::Context,
    },
    #[serde(rename = "service_notice_activate")]
    ServiceNoticeActivate {
        revision: u64,
        payload: Activation,
    },
    #[serde(rename = "incoming_context")]
    IncomingContext {
        revision: u64,
        payload: incoming::Context,
    },
    #[serde(rename = "incoming_activate")]
    IncomingActivate {
        revision: u64,
        payload: incoming::Action,
    },
    #[serde(rename = "incoming_timers")]
    IncomingTimers {
        revision: u64,
        payload: incoming::Clock,
    },
    #[serde(rename = "lock_cover_context")]
    LockCoverContext {
        revision: u64,
        payload: lock_cover::Context,
    },
    #[serde(rename = "lock_cover_activate")]
    LockCoverActivate {
        revision: u64,
        payload: Activation,
    },
}

#[derive(Deserialize)]
struct Context {
    locale: Locale,
    selected: Selection,
    open: bool,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Selection {
    Assist,
    Favorites,
    Other,
}

#[derive(Deserialize)]
struct Activation {
    id: String,
}

impl Context {
    fn section(&self) -> Value {
        let tr = |source| self.locale.translate(source, &[]);
        json!({
            "id": "assist",
            "title": tr("远程协助"),
            "symbol": "person.2",
            "open": self.open,
            "items": [
                {
                    "id": "assist",
                    "kind": "tile",
                    "label": tr("开始协助"),
                    "symbol": "person.line.dotted.person.fill",
                    "fallback": "person.2.fill",
                    "selected": self.selected == Selection::Assist,
                },
                {
                    "id": "favorites",
                    "kind": "tile",
                    "label": tr("收藏设备"),
                    "symbol": "bookmark.fill",
                    "selected": self.selected == Selection::Favorites,
                },
            ],
        })
    }
}

#[derive(Default)]
struct Controller {
    active: Option<(u64, Context)>,
    devices: Option<(u64, devices::Section)>,
    all_devices: Option<(u64, all_devices::Page)>,
    favorites: Option<(u64, favorites::Page)>,
    assist_page: Option<(u64, assist_page::Actions)>,
    account_revision: Option<u64>,
    top_bar: Option<(u64, top_bar::TopBar)>,
    service_notice: Option<(u64, service_notice::Context)>,
    incoming: Option<(u64, incoming::Context)>,
    lock_cover: Option<(u64, lock_cover::Context)>,
}

impl Controller {
    fn event(&mut self, event: Event) -> Result<Value, Status> {
        match event {
            Event::Context { revision, payload } => {
                if self
                    .active
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let section = payload.section();
                self.active = Some((revision, payload));
                Ok(json!({"op": "snapshot", "revision": revision, "payload": section}))
            }
            Event::Activate { revision, payload } => {
                let (_, context) = self
                    .active
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                if !context.open || !matches!(payload.id.as_str(), "assist" | "favorites") {
                    return Err(Status::Invalid);
                }
                Ok(json!({"op": "navigate", "revision": revision, "payload": {"id": payload.id}}))
            }
            Event::DevicesContext { revision, payload } => {
                if self
                    .devices
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let (section, snapshot) = payload.project();
                let reply = json!({"op": "snapshot", "revision": revision, "payload": snapshot});
                if payload.signed_in && reply.to_string().len() > all_devices::MAX_REPLY {
                    return Err(Status::Invalid);
                }
                self.devices = Some((revision, section));
                Ok(reply)
            }
            Event::DevicesActivate { revision, payload } => {
                let (_, section) = self
                    .devices
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let op = section.action(&payload.id)?;
                Ok(json!({"op": op, "revision": revision, "payload": {"id": payload.id}}))
            }
            Event::AllDevicesContext { revision, payload } => {
                if self
                    .all_devices
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let page = payload.project()?;
                let reply =
                    json!({"op": "snapshot", "revision": revision, "payload": page.snapshot});
                if reply.to_string().len() > all_devices::MAX_REPLY {
                    return Err(Status::Invalid);
                }
                self.all_devices = Some((revision, page));
                Ok(reply)
            }
            Event::AllDevicesActivate { revision, payload } => {
                let (_, page) = self
                    .all_devices
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let reply = page.activate(&payload)?;
                Ok(json!({"op": "page_action", "revision": revision, "payload": reply}))
            }
            Event::FavoritesContext { revision, payload } => {
                if self
                    .favorites
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let page = payload.project()?;
                let reply = json!({"op": "snapshot", "revision": revision, "payload": page.0});
                if reply.to_string().len() > all_devices::MAX_REPLY {
                    return Err(Status::Invalid);
                }
                self.favorites = Some((revision, page));
                Ok(reply)
            }
            Event::FavoritesActivate { revision, payload } => {
                let (_, page) = self
                    .favorites
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                page.validate(&payload)?;
                Ok(json!({"op": "page_action", "revision": revision, "payload": payload}))
            }
            Event::AssistPageContext { revision, payload } => {
                if self
                    .assist_page
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let (actions, page) = payload.project();
                self.assist_page = Some((revision, actions));
                Ok(json!({"op": "snapshot", "revision": revision, "payload": page}))
            }
            Event::AssistPageActivate { revision, payload } => {
                let (_, actions) = self
                    .assist_page
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let reply = if actions.accepts(&payload) {
                    json!(payload)
                } else {
                    json!({"rejected": true})
                };
                Ok(json!({"op": "page_action", "revision": revision, "payload": reply}))
            }
            Event::AccountContext { revision, payload } => {
                if self
                    .account_revision
                    .is_some_and(|current| revision <= current)
                {
                    return Err(Status::Stale);
                }
                let snapshot = payload.snapshot()?;
                self.account_revision = Some(revision);
                Ok(json!({"op": "snapshot", "revision": revision, "payload": snapshot}))
            }
            Event::TopBarContext { revision, payload } => {
                if self
                    .top_bar
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let toolbar = payload.load()?;
                let reply =
                    json!({"op": "snapshot", "revision": revision, "payload": toolbar.snapshot});
                self.top_bar = Some((revision, toolbar));
                Ok(reply)
            }
            Event::TopBarActivate { revision, payload } => {
                let (_, toolbar) = self
                    .top_bar
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let action = toolbar.activate(payload);
                Ok(json!({"op": "presentation_action", "revision": revision, "payload": action}))
            }
            Event::ServiceNoticeContext { revision, payload } => {
                if self
                    .service_notice
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let snapshot = payload.snapshot();
                self.service_notice = Some((revision, payload));
                Ok(json!({"op": "snapshot", "revision": revision, "payload": snapshot}))
            }
            Event::ServiceNoticeActivate { revision, payload } => {
                let (_, notice) = self
                    .service_notice
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let action = if notice.accepts(&payload.id) {
                    json!({"id": payload.id})
                } else {
                    json!({"rejected": true})
                };
                Ok(json!({"op": "presentation_action", "revision": revision, "payload": action}))
            }
            Event::IncomingContext { revision, payload } => {
                if self
                    .incoming
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let snapshot = payload.snapshot();
                let reply = json!({"op": "snapshot", "revision": revision, "payload": snapshot});
                if reply.to_string().len() > all_devices::MAX_REPLY {
                    return Err(Status::Invalid);
                }
                self.incoming = Some((revision, payload));
                Ok(reply)
            }
            Event::IncomingActivate { revision, payload } => {
                let (_, incoming) = self
                    .incoming
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let action = if incoming.accepts(&payload) {
                    json!(payload)
                } else {
                    json!({"rejected": true})
                };
                Ok(json!({"op": "presentation_action", "revision": revision, "payload": action}))
            }
            Event::IncomingTimers { revision, payload } => {
                let (_, incoming) = self
                    .incoming
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let timers = incoming.timers(payload)?;
                Ok(json!({"op": "timers", "revision": revision, "payload": timers}))
            }
            Event::LockCoverContext { revision, payload } => {
                if self
                    .lock_cover
                    .as_ref()
                    .is_some_and(|(current, _)| revision <= *current)
                {
                    return Err(Status::Stale);
                }
                let snapshot = payload.snapshot();
                self.lock_cover = Some((revision, payload));
                Ok(json!({"op": "snapshot", "revision": revision, "payload": snapshot}))
            }
            Event::LockCoverActivate { revision, payload } => {
                let (_, lock) = self
                    .lock_cover
                    .as_ref()
                    .filter(|(current, _)| revision == *current)
                    .ok_or(Status::Stale)?;
                let action = if lock.accepts(&payload.id) {
                    json!({"id": payload.id})
                } else {
                    json!({"rejected": true})
                };
                Ok(json!({"op": "presentation_action", "revision": revision, "payload": action}))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{ffi, Controller, Status};
    use serde_json::{json, Value};
    use std::{ffi::c_void, ptr, slice};

    fn context(revision: u64, locale: &str, selected: &str, open: bool) -> Value {
        json!({"op": "context", "revision": revision, "payload": {
            "locale": locale, "selected": selected, "open": open,
        }})
    }

    #[test]
    fn account_snapshot_rejects_a_replayed_revision() {
        let mut controller = Controller::default();
        let snapshot = |revision| {
            serde_json::from_value(json!({"op": "account_context", "revision": revision,
                "payload": {"login": "Sign in", "profile": "Profile", "signOut": "Sign out"}}))
            .unwrap()
        };
        assert_eq!(controller.event(snapshot(2)).unwrap()["revision"], 2);
        assert_eq!(controller.event(snapshot(2)), Err(Status::Stale));
        assert_eq!(controller.event(snapshot(1)), Err(Status::Stale));
        assert_eq!(controller.event(snapshot(3)).unwrap()["revision"], 3);
    }

    #[test]
    fn assist_section_matches_legacy_projection() {
        let mut controller = Controller::default();
        for (i, (locale, selected, open, title, assist, favorites)) in [
            ("zhCN", "assist", true, "远程协助", "开始协助", "收藏设备"),
            (
                "zhTW",
                "favorites",
                false,
                "遠端協助",
                "開始協助",
                "收藏裝置",
            ),
            (
                "en",
                "other",
                true,
                "Remote assistance",
                "Assist",
                "Favorites",
            ),
        ]
        .into_iter()
        .enumerate()
        {
            let revision = i as u64 + 1;
            let event = serde_json::from_value(context(revision, locale, selected, open)).unwrap();
            assert_eq!(
                controller.event(event).unwrap(),
                json!({
                    "op": "snapshot", "revision": revision, "payload": {
                        "id": "assist", "title": title, "symbol": "person.2", "open": open,
                        "items": [
                            {"id": "assist", "kind": "tile", "label": assist,
                             "symbol": "person.line.dotted.person.fill", "fallback": "person.2.fill",
                             "selected": selected == "assist"},
                            {"id": "favorites", "kind": "tile", "label": favorites,
                             "symbol": "bookmark.fill", "selected": selected == "favorites"},
                        ],
                    },
                })
            );
        }
    }

    #[test]
    fn activation_requires_current_open_section_and_known_tile() {
        let mut controller = Controller::default();
        let activate = |revision, id| {
            serde_json::from_value(json!({
                "op": "activate", "revision": revision, "payload": {"id": id},
            }))
            .unwrap()
        };
        let open = serde_json::from_value(context(7, "en", "other", true)).unwrap();
        controller.event(open).unwrap();
        for id in ["assist", "favorites"] {
            assert_eq!(
                controller.event(activate(7, id)).unwrap(),
                json!({"op": "navigate", "revision": 7, "payload": {"id": id}})
            );
        }
        assert_eq!(controller.event(activate(7, "all")), Err(Status::Invalid));
        let closed = serde_json::from_value(context(8, "en", "assist", false)).unwrap();
        controller.event(closed).unwrap();
        assert_eq!(
            controller.event(activate(8, "assist")),
            Err(Status::Invalid)
        );
        assert_eq!(
            controller.event(activate(7, "favorites")),
            Err(Status::Stale)
        );
    }

    #[test]
    fn abi_start_context_stop_and_late_event() {
        #[derive(Default)]
        struct Calls {
            entries: Vec<(u64, Vec<u8>)>,
            reentry: Option<(i32, i32)>,
        }

        unsafe extern "C" fn record(handle: u64, json: *const u8, len: usize, ctx: *mut c_void) {
            let request = br#"{"op":"context","revision":8,"payload":{"locale":"en","selected":"other","open":true}}"#;
            let event = ffi::md_native_core_event(handle, request.as_ptr(), request.len());
            let stop = ffi::md_native_core_stop(handle);
            let calls = &mut *ctx.cast::<Calls>();
            calls
                .entries
                .push((handle, slice::from_raw_parts(json, len).to_vec()));
            calls.reentry = Some((event, stop));
        }

        let mut calls = Calls::default();
        let ctx = ptr::addr_of_mut!(calls).cast();
        let request = context(7, "en", "assist", true).to_string();
        assert_eq!(ffi::md_native_core_abi_version(), 1);
        unsafe {
            for option in ["", "N"] {
                let mut handle = 42;
                assert_eq!(
                    ffi::start_with_option(|| option.to_owned(), Some(record), ctx, &mut handle),
                    1
                );
                assert_eq!(handle, 0);
            }
            let mut handle = 42;
            assert_eq!(
                ffi::md_native_core_start(Some(record), ctx, ptr::null_mut()),
                2
            );
            assert_eq!(ffi::md_native_core_start(None, ctx, &mut handle), 2);
            assert_eq!(handle, 0);
            #[cfg(panic = "unwind")]
            {
                handle = 42;
                assert_eq!(
                    ffi::start_with_option(
                        || panic!("option read failed"),
                        Some(record),
                        ctx,
                        &mut handle
                    ),
                    1
                );
                assert_eq!(handle, 0);
            }
            assert_eq!(
                ffi::start_with_option(|| "Y".to_owned(), Some(record), ctx, &mut handle),
                0
            );
            assert_ne!(handle, 0);
            assert_eq!(ffi::md_native_core_event(handle, ptr::null(), 1), 2);
            assert_eq!(ffi::md_native_core_event(handle, [0xff].as_ptr(), 1), 2);
            assert!(calls.entries.is_empty());
            assert_eq!(
                ffi::md_native_core_event(handle, request.as_ptr(), request.len()),
                0
            );
            assert_eq!(calls.entries.len(), 1);
            assert_eq!(calls.entries[0].0, handle);
            assert_eq!(calls.reentry, Some((1, 1)));
            let reply: Value = serde_json::from_slice(&calls.entries[0].1).unwrap();
            assert_eq!(reply["op"], "snapshot");
            assert_eq!(reply["revision"], 7);
            let mut devices = json!({"op": "devices_context", "revision": 1, "payload": {
                "locale": "en", "open": true, "selfId": "self", "selected": "all",
                "favorites": [], "recent": [],
                "account": [{"id": "peer", "alias": "x".repeat(17 * 1024),
                             "hostname": "", "platform": "Linux", "online": true, "badge": 0}],
            }});
            let large_request = devices.to_string();
            assert_eq!(
                ffi::md_native_core_event(handle, large_request.as_ptr(), large_request.len()),
                2
            );
            devices["payload"]["signedIn"] = json!(true);
            let large_request = devices.to_string();
            assert_eq!(
                ffi::md_native_core_event(handle, large_request.as_ptr(), large_request.len()),
                0
            );
            assert_eq!(calls.entries.len(), 2);
            let reply: Value = serde_json::from_slice(&calls.entries[1].1).unwrap();
            assert_eq!(reply["payload"]["items"][0]["id"], "device:peer");
            assert_eq!(ffi::md_native_core_stop(handle), 0);
            assert_eq!(
                ffi::md_native_core_event(handle, request.as_ptr(), request.len()),
                3
            );
            assert_eq!(calls.entries.len(), 2);
        }
    }
}
