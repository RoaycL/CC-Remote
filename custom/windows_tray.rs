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

/// UU Remote: start the main window hidden when the tray starts (logon), so
/// 显示主界面 later shows a device list that is already loaded. A running
/// window ignores the link.
/// Waits a moment first: opening the app also starts the tray, and its own
/// main window may not exist yet; a second, hidden main window would follow.
pub fn preload_main_window() {
    if !(super::is_cur_exe_the_installed() && super::is_self_service_running()) {
        return;
    }
    std::thread::spawn(|| {
        std::thread::sleep(Duration::from_secs(3));
        if main_window_exists() {
            return;
        }
        send_action("background");
    });
}

/// The main window of this session (flutter/windows/runner: its class and the
/// app name as title), shown or hidden.
fn main_window_exists() -> bool {
    let class = super::wide_string("CC_REMOTE_FLUTTER_RUNNER_WIN32_WINDOW");
    let title = super::wide_string(&crate::get_app_name());
    !unsafe { winapi::um::winuser::FindWindowW(class.as_ptr(), title.as_ptr()) }.is_null()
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
