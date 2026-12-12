use hbb_common::{config::LocalConfig, log, tokio};
use std::{
    ffi::CString,
    sync::{
        atomic::{AtomicU32, Ordering},
        mpsc::Sender,
    },
    time::Duration,
};
use tray_icon::{
    menu::{ContextMenu, Menu, MenuEvent, MenuItem, PredefinedMenuItem},
    TrayIcon,
};
use winapi::{
    shared::windef::HWND,
    um::{
        libloaderapi::{FreeLibrary, GetModuleHandleExW, GetProcAddress},
        winuser::SetForegroundWindow,
    },
};

use super::{ipc, Data};

const NO_SELECTION: u32 = u32::MAX;
static SELECTION: AtomicU32 = AtomicU32::new(NO_SELECTION);

extern "C" fn selected(command: u32) {
    SELECTION.store(command, Ordering::Release);
}

#[derive(Clone, Copy)]
enum Language {
    Simplified,
    Traditional,
    English,
}

impl Language {
    fn current() -> Self {
        let setting = LocalConfig::get_option("lang");
        let locale = if setting.is_empty() || setting == "default" {
            sys_locale::get_locale().unwrap_or_default()
        } else {
            setting
        }
        .to_ascii_lowercase();
        if !locale.starts_with("zh") {
            Self::English
        } else if ["tw", "hk", "mo", "hant"]
            .iter()
            .any(|tag| locale.contains(tag))
        {
            Self::Traditional
        } else {
            Self::Simplified
        }
    }

    fn text<T>(self, cn: T, tw: T, en: T) -> T {
        match self {
            Self::Simplified => cn,
            Self::Traditional => tw,
            Self::English => en,
        }
    }
}

pub(crate) struct TrayMenu {
    fallback: Menu,
    open: MenuItem,
    lock: MenuItem,
    update: MenuItem,
    quit: Option<MenuItem>,
    status: MenuItem,
    detail: MenuItem,
    language: Language,
    count: Option<usize>,
}

impl TrayMenu {
    pub(crate) fn new(
        fallback: &Menu,
        open: &MenuItem,
        lock: &MenuItem,
        update: &MenuItem,
        quit: Option<&MenuItem>,
    ) -> Self {
        let language = Language::current();
        let app = crate::get_app_name();
        let display = if app == "CC-Remote" {
            language.text("CC远程", "CC遠端", &app)
        } else {
            &app
        };
        open.set_text(format!(
            "{} {display}",
            language.text("打开", "開啟", "Open")
        ));
        update.set_text(format!("{}…", update.text()));
        if let Some(item) = quit {
            item.set_text(format!(
                "{} {display}",
                language.text("退出", "結束", "Quit")
            ));
        }
        let status = MenuItem::new("", false, None);
        let detail = MenuItem::new("", false, None);
        if let Err(err) =
            fallback.prepend_items(&[&status, &detail, &PredefinedMenuItem::separator()])
        {
            log::warn!("Could not add tray status rows: {err}");
        }
        Self {
            fallback: fallback.clone(),
            open: open.clone(),
            lock: lock.clone(),
            update: update.clone(),
            quit: quit.cloned(),
            status,
            detail,
            language,
            count: None,
        }
    }

    pub(crate) fn set_count(&mut self, count: Option<usize>) {
        self.count = count;
    }

    fn status(&self) -> (bool, &str, String) {
        let language = self.language;
        let running = self.count.is_some() || super::super::is_self_service_running();
        let title = if running {
            language.text("服务运行中", "服務執行中", "Service is running")
        } else {
            language.text("服务未运行", "服務未執行", "Service is not running")
        };
        let detail = match self.count {
            Some(0) => language
                .text(
                    "暂无远程连接",
                    "目前沒有遠端連線",
                    "No active remote connections",
                )
                .to_owned(),
            Some(count) => match language {
                Language::Simplified => format!("本机被控中 · {count} 个远程连接"),
                Language::Traditional => format!("本機受控中 · {count} 個遠端連線"),
                Language::English if count == 1 => "Being controlled · 1 connection".into(),
                Language::English => format!("Being controlled · {count} connections"),
            },
            None => language
                .text(
                    "连接状态不可用",
                    "連線狀態無法取得",
                    "Connection status unavailable",
                )
                .to_owned(),
        };
        (running, title, detail)
    }

    pub(crate) fn tooltip(&self) -> String {
        let (_, title, detail) = self.status();
        format!("{} · {title}\n{detail}", crate::get_app_name())
    }

    pub(crate) fn show(&self, tray: &TrayIcon, x: i32, y: i32) {
        let (running, title, detail) = self.status();
        let state = serde_json::json!({
            "running": running,
            "title": title,
            "detail": detail,
            "open": self.open.text(),
            "lock": self.lock.text(),
            "update": self.update.text(),
            "quit": self.quit.as_ref().map(MenuItem::text),
        });
        let hwnd = tray.window_handle();
        unsafe { SetForegroundWindow(hwnd as HWND) };
        if !show_winui(x, y, &state.to_string()) {
            self.show_fallback(tray);
        }
    }

    fn show_fallback(&self, tray: &TrayIcon) {
        let (_, title, detail) = self.status();
        self.status.set_text(title);
        self.detail.set_text(detail);
        let hwnd = tray.window_handle();
        unsafe {
            SetForegroundWindow(hwnd as HWND);
            self.fallback
                .show_context_menu_for_hwnd(hwnd as isize, None);
        }
    }

    pub(crate) fn take_action(&self, tray: Option<&TrayIcon>) -> Option<MenuEvent> {
        let item = match SELECTION.swap(NO_SELECTION, Ordering::AcqRel) {
            0 => {
                self.show_fallback(tray?);
                return None;
            }
            1 => &self.open,
            2 => &self.lock,
            3 => &self.update,
            4 => self.quit.as_ref()?,
            _ => return None,
        };
        Some(MenuEvent {
            id: item.id().clone(),
        })
    }
}

fn show_winui(x: i32, y: i32, state: &str) -> bool {
    type Show = unsafe extern "C" fn(i32, i32, *const std::ffi::c_char, extern "C" fn(u32)) -> i32;
    let Ok(state) = CString::new(state) else {
        return false;
    };
    let mut module = std::ptr::null_mut();
    let name = super::super::wide_string("md_winui.dll");
    unsafe {
        if GetModuleHandleExW(0, name.as_ptr(), &mut module) == 0 {
            return false;
        }
        let symbol = GetProcAddress(module, b"md_winui_show_tray_menu\0".as_ptr().cast());
        let shown = if symbol.is_null() {
            false
        } else {
            let show: Show = std::mem::transmute(symbol);
            show(x, y, state.as_ptr(), selected) != 0
        };
        FreeLibrary(module);
        shown
    }
}

pub(crate) async fn watch_authorized_sessions(sender: Sender<Option<usize>>) {
    let mut connection = None;
    let mut previous = None;
    loop {
        if connection.is_none() {
            match ipc::connect(1_000, "").await {
                Ok(stream) => connection = Some(stream),
                Err(err) => log::trace!("Tray could not reach the incoming-session worker: {err}"),
            }
        }
        let count = if let Some(stream) = connection.as_mut() {
            match stream.send(&Data::MyDeskIncomingRequest(None)).await {
                Ok(()) => match stream.next_timeout(1_000).await {
                    Ok(Some(Data::MyDeskIncomingSessions(snapshot))) => {
                        Some(snapshot.sessions.len())
                    }
                    Ok(_) => None,
                    Err(err) => {
                        log::trace!("Tray did not get an incoming-session snapshot: {err}");
                        None
                    }
                },
                Err(err) => {
                    log::trace!("Tray could not request the incoming-session snapshot: {err}");
                    None
                }
            }
        } else {
            None
        };
        if count.is_none() {
            connection = None;
        }
        if previous != count {
            if sender.send(count).is_err() {
                return;
            }
            previous = count;
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}
