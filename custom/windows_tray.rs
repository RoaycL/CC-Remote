use crate::ipc::{self, Data};
use hbb_common::{bail, log, tokio, ResultType};
use std::time::Duration;

#[tokio::main(flavor = "current_thread")]
async fn set_host_paused(paused: bool) -> ResultType<()> {
    const CONNECT_TIMEOUT_MS: u64 = 1_000;
    const REPLY_TIMEOUT_MS: u64 = 6_000;
    let mut service = ipc::connect_service(CONNECT_TIMEOUT_MS).await?;
    service.send(&Data::MyDeskHostPause(paused)).await?;
    if !matches!(
        service.next_timeout(REPLY_TIMEOUT_MS).await?,
        Some(Data::MyDeskHostPauseReply(true))
    ) {
        bail!("The CC-Remote service did not acknowledge the hosting change");
    }
    Ok(())
}

pub fn quit_for_now() -> bool {
    if super::is_self_service_running() {
        if let Err(err) = set_host_paused(true) {
            log::warn!("Could not pause hosting on tray quit: {err:#}");
            return false;
        }
    }
    close_session_apps();
    true
}

pub fn resume_hosting() {
    if super::is_cur_exe_the_installed() && super::is_self_service_running() {
        if let Err(err) = set_host_paused(false) {
            log::warn!("Could not resume hosting on launch: {err:#}");
        }
    }
}

/// The tray is a separate process. Close only the same user's application
/// processes from the installed executable in this session.
fn close_session_apps() {
    let Some(session) = super::get_current_process_session_id() else {
        log::warn!("Tray quit: cannot identify this session");
        return;
    };
    let pid = super::get_current_pid();
    let system = super::System::new_all();
    let Some(tray) = system.process((pid as usize).into()) else {
        return;
    };
    let Some(user) = tray.user_id() else {
        return;
    };
    let exe = tray.exe();
    if exe.as_os_str().is_empty() {
        return;
    }
    for process in system.processes().values() {
        if process.pid().as_u32() != pid
            && process.exe() == exe
            && process.user_id() == Some(user)
            && super::get_session_id_of_process(process.pid().as_u32()) == Some(session)
            && !process.kill()
        {
            log::warn!("Could not close CC-Remote process {}", process.pid());
        }
    }
}

/// Use the existing worker shutdown path, then wait for its handle to be
/// signaled before allowing the tray to disappear.
pub(super) async fn stop_host(process: super::HANDLE) -> bool {
    use super::{GetExitCodeProcess, STILL_ACTIVE, TRUE};
    let stopped = || {
        let mut code = 0;
        unsafe { GetExitCodeProcess(process, &mut code) == TRUE && code != STILL_ACTIVE }
    };
    if process.is_null() || stopped() {
        return true;
    }
    let send = async {
        ipc::connect(1000, "")
            .await?
            .send(&Data::MyDeskHostQuit)
            .await
    };
    if let Err(err) = send.await {
        log::warn!("Could not request Windows worker shutdown: {err:#}");
        return stopped();
    }
    let wait = || async {
        while !stopped() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    };
    if tokio::time::timeout(Duration::from_millis(1200), wait())
        .await
        .is_ok()
    {
        return true;
    }
    // A mixed-version worker may still understand only the old close command.
    if let Err(err) = super::send_close_async("").await {
        log::warn!("Could not request legacy Windows worker shutdown: {err:#}");
        return stopped();
    }
    tokio::time::timeout(Duration::from_secs(2), wait())
        .await
        .is_ok()
}

/// UU Remote runs its tray inside the main program (GameViewer.exe), which
/// starts hidden at logon (`--auto-run`). Here too: the main window process
/// hosts the tray icon, and `--tray` (Run key, installer, updates) only makes
/// sure a main window is running.
pub fn host_tray_in_main() {
    if !hosts_tray() || !claim_tray() {
        return;
    }
    std::thread::spawn(crate::tray::start_tray);
}

/// One tray icon per session: whichever process (main window, or a `--tray`
/// process that started while the service was not running yet) hosts it holds
/// this session-local mutex for its lifetime; the other leaves the tray alone.
fn claim_tray() -> bool {
    use winapi::{
        shared::winerror::ERROR_ALREADY_EXISTS,
        um::{errhandlingapi::GetLastError, handleapi::CloseHandle, synchapi::CreateMutexW},
    };
    let name = super::wide_string(&format!("Local\\{}-tray", crate::get_app_name()));
    unsafe {
        let handle = CreateMutexW(std::ptr::null_mut(), 0, name.as_ptr());
        if handle.is_null() {
            // Cannot tell; keep the tray rather than lose it.
            return true;
        }
        if GetLastError() == ERROR_ALREADY_EXISTS {
            CloseHandle(handle);
            return false;
        }
        // Held (leaked) until this process exits.
        true
    }
}

/// The app's own launch spawns no `--tray` process: its window hosts the tray.
pub const MAIN_HOSTS_TRAY: bool = true;

fn hosts_tray() -> bool {
    super::is_cur_exe_the_installed() && super::is_self_service_running()
}

/// The logon start (HKLM Run: `--tray --auto-run`, like UU's `--auto-run`)
/// with 开机自动启动 off. As in UU Remote, nothing opens and this session
/// cannot be controlled until someone opens the app (resume_hosting); the
/// pause is the tray 退出's, so it also ends at the next restart.
pub fn auto_run_disabled(args: &[String]) -> bool {
    if !args.iter().any(|arg| arg == "--auto-run")
        || hbb_common::config::LocalConfig::get_option("mydesk-auto-launch") != "N"
    {
        return false;
    }
    if super::is_cur_exe_the_installed() && super::is_self_service_running() {
        if let Err(err) = set_host_paused(true) {
            log::warn!("Could not pause hosting at logon: {err:#}");
        }
    }
    true
}

/// For a `--tray` start: true when this process has nothing more to do (a
/// hidden main window was started to host the tray, or a tray already runs).
/// A main window that is still starting gets a moment to appear; one that
/// runs without a tray (the service was started later) leaves the tray to
/// this process.
pub fn delegate_tray_to_main() -> bool {
    if hosts_tray() {
        for _ in 0..20 {
            if main_window_exists() {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        if !main_window_exists() {
            send_action("background");
            return true;
        }
    }
    // This process would host the tray itself: not when one already runs.
    !claim_tray()
}

/// The main window of this session (flutter/windows/runner: its class and the
/// app name as title), shown or hidden.
fn main_window() -> winapi::shared::windef::HWND {
    let class = super::wide_string("CC_REMOTE_FLUTTER_RUNNER_WIN32_WINDOW");
    let title = super::wide_string(&crate::get_app_name());
    unsafe { winapi::um::winuser::FindWindowW(class.as_ptr(), title.as_ptr()) }
}

fn main_window_exists() -> bool {
    !main_window().is_null()
}

/// 显示主界面 from the tray in the main process: show the resident window as
/// it was (maximized stays maximized). False when there is none.
pub fn show_main_window() -> bool {
    use winapi::um::winuser::{IsIconic, SetForegroundWindow, ShowWindow, SW_RESTORE, SW_SHOW};
    let hwnd = main_window();
    if hwnd.is_null() {
        return false;
    }
    unsafe {
        ShowWindow(hwnd, if IsIconic(hwnd) != 0 { SW_RESTORE } else { SW_SHOW });
        SetForegroundWindow(hwnd);
    }
    true
}

/// Asks this session's main window to run a tray action
/// (`<scheme>md-tray/<action>`, flutter/lib/mydesk/tray_link.dart). The
/// runner forwards it to a running window, or starts one that handles it.
pub fn send_action(action: &str) {
    let url = format!("{}md-tray/{action}", crate::get_uri_prefix());
    if let Err(err) = crate::run_me(vec![url]) {
        hbb_common::log::warn!("Tray action {action} failed: {err}");
    }
}

#[cfg(feature = "flutter")]
pub(crate) mod winui_menu {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/windows_tray_menu.rs"
    ));
}
