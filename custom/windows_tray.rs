// MyDesk (UU Remote): the Windows tray's 退出 ends this run only. The service
// is stopped, never removed, and its `stop-service` option is left alone, so
// it is still an automatic service: the next boot, or opening the app again
// (start_stopped_service), brings the device back online.

use hbb_common::config::{Config, LocalConfig};
use windows_service::{
    service::{ServiceAccess, ServiceState},
    service_manager::{ServiceManager, ServiceManagerAccess},
};

/// Set (user config) once 退出 stopped the service; only then does the next
/// launch start it again. Cleared when the service is back.
const PAUSED_FOR_RUN: &str = "md-paused-for-run";

fn set_paused_for_run(paused: bool) {
    LocalConfig::set_option(
        PAUSED_FOR_RUN.to_owned(),
        if paused { "Y" } else { "" }.to_owned(),
    );
}

fn service_state() -> Option<ServiceState> {
    ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)
        .and_then(|manager| {
            manager.open_service(crate::get_app_name(), ServiceAccess::QUERY_STATUS)
        })
        .and_then(|service| service.query_status())
        .ok()
        .map(|status| status.current_state)
}

/// Batch lines that wait (up to ~30 s) until `sc query` reports [state],
/// failing the elevated script otherwise. State names are not localized.
fn wait_for(app_name: &str, state: &str) -> String {
    format!(
        "set \"MD_WAIT=0\"\r\n\
         :md_wait_{state}\r\n\
         sc query {app_name} | find \"{state}\" > nul && goto :md_done_{state}\r\n\
         set /a MD_WAIT+=1\r\n\
         if %MD_WAIT% GEQ 30 exit /b 1\r\n\
         ping -n 2 127.0.0.1 > nul\r\n\
         goto :md_wait_{state}\r\n\
         :md_done_{state}\r\n"
    )
}

/// Stops the service, waits until it has stopped (so it can finish its own
/// cleanup), then closes the other CC-Remote processes of this session (UI
/// windows, sessions, helpers), all behind one UAC prompt. False when the
/// prompt was cancelled or the service did not stop; the tray then stays.
pub fn quit_for_now() -> bool {
    if !super::is_installed_daemon() {
        return true;
    }
    let Some(session) = super::get_current_process_session_id() else {
        hbb_common::log::warn!("Tray quit: cannot identify this session");
        return false;
    };
    let app_name = crate::get_app_name();
    let cmds = format!(
        "sc stop {app_name} > nul 2>&1\r\n\
         {wait}\
         taskkill /F /IM {broker} /FI \"SESSION eq {session}\" > nul 2>&1\r\n\
         taskkill /F /IM {app_name}.exe /FI \"PID ne {pid}\" /FI \"SESSION eq {session}\" > nul 2>&1",
        wait = wait_for(&app_name, "STOPPED"),
        broker = super::WIN_TOPMOST_INJECTED_PROCESS_EXE,
        pid = super::get_current_pid(),
    );
    match super::run_cmds(cmds, false, "quit") {
        Ok(()) => {
            set_paused_for_run(true);
            true
        }
        Err(err) => {
            hbb_common::log::warn!("Tray quit did not stop the service: {err:#}");
            false
        }
    }
}

/// On a main-window launch: starts the service again when the tray's 退出
/// stopped it, and waits until it runs (so this window connects to it rather
/// than serving on its own). Only a pause the tray recorded is undone;
/// Settings' switch (`stop-service` = Y) keeps it off, and only the installed
/// app does this. A cancelled prompt keeps the mark, so the next launch asks
/// again.
pub fn start_stopped_service() {
    if LocalConfig::get_option(PAUSED_FOR_RUN) != "Y" {
        return;
    }
    if Config::get_option("stop-service") == "Y"
        || !crate::platform::is_cur_exe_the_installed()
        || !super::is_installed_daemon()
    {
        set_paused_for_run(false);
        return;
    }
    match service_state() {
        Some(ServiceState::Stopped) => {}
        // Back already (the next boot started it).
        Some(ServiceState::Running) | Some(ServiceState::StartPending) => {
            set_paused_for_run(false);
            return;
        }
        // Stopping, paused or unknown (an installer may be at work): leave it.
        _ => return,
    }
    let app_name = crate::get_app_name();
    let cmds = format!(
        "sc start {app_name} > nul 2>&1\r\n{}",
        wait_for(&app_name, "RUNNING")
    );
    match super::run_cmds(cmds, false, "start service") {
        Ok(()) => set_paused_for_run(false),
        Err(err) => hbb_common::log::warn!("Could not start the stopped service: {err:#}"),
    }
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
