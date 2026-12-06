// MyDesk (UU Remote): the Windows tray's 退出 ends this run only. The service
// is stopped, never removed, and its `stop-service` option is left alone, so
// it is still an automatic service: the next boot, or opening the app again
// (start_stopped_service), brings the device back online.

/// Stops the service and every other CC-Remote process (UI windows, sessions,
/// helpers) behind one UAC prompt. False when the prompt was cancelled or the
/// commands failed; the tray then stays.
pub fn quit_for_now() -> bool {
    let app_name = crate::get_app_name();
    let cmds = format!(
        "sc stop {app_name}\r\n\
         taskkill /F /IM {broker}\r\n\
         taskkill /F /IM {app_name}.exe /FI \"PID ne {pid}\"",
        broker = super::WIN_TOPMOST_INJECTED_PROCESS_EXE,
        pid = super::get_current_pid(),
    );
    match super::run_cmds(cmds, false, "quit") {
        Ok(()) => true,
        Err(err) => {
            hbb_common::log::warn!("Tray quit did not stop the service: {err:#}");
            false
        }
    }
}

/// On a main-window launch: starts the service again when the tray's 退出
/// stopped it. Settings' switch (`stop-service` = Y) keeps it off, and only
/// the installed app does this.
pub fn start_stopped_service() {
    if hbb_common::config::Config::get_option("stop-service") == "Y"
        || !crate::platform::is_cur_exe_the_installed()
        || !super::is_installed_daemon()
        || super::is_self_service_running()
    {
        return;
    }
    std::thread::spawn(|| {
        let cmds = format!("sc start {}", crate::get_app_name());
        if let Err(err) = super::run_cmds(cmds, false, "start service") {
            hbb_common::log::warn!("Could not start the stopped service: {err:#}");
        }
    });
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
