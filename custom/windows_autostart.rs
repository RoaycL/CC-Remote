// UU Remote's Windows start-up, unpacked from its 4.50 installer (NSIS):
// - GameViewerService is installed with the dependencies RpcSs/Tcpip/NDIS/AFD
//   and failure actions (SimpleSC SetServiceFailure), so Windows restarts it
//   when it crashes.
// - The program starts at logon from HKLM\...\CurrentVersion\Run
//   (`GameViewer.exe --auto-run`), not from a Startup-folder shortcut.
// Here the service applies both to itself each time it starts, so installs
// from the setup EXE, the MSI and silent updates all end up the same.

use hbb_common::{log, ResultType};
use std::{os::windows::process::CommandExt, time::Duration};
use windows_service::{
    service::{
        ServiceAccess, ServiceAction, ServiceActionType, ServiceDependency,
        ServiceFailureActions, ServiceFailureResetPeriod,
    },
    service_manager::{ServiceManager, ServiceManagerAccess},
};
use winreg::{enums::*, RegKey};

const DEPENDENCIES: [&str; 4] = ["RpcSs", "Tcpip", "NDIS", "AFD"];
pub(crate) const RUN_KEY: &str = r"SOFTWARE\Microsoft\Windows\CurrentVersion\Run";
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Called by the service as it starts (LocalSystem).
pub(crate) fn on_service_start() {
    std::thread::spawn(|| {
        let name = crate::get_app_name();
        if let Err(err) = configure_service(&name) {
            log::warn!("Could not set service recovery: {err:#}");
        }
        if let Err(err) = migrate_tray_autostart(&name) {
            log::warn!("Could not move tray autostart to the Run key: {err:#}");
        }
    });
}

fn configure_service(name: &str) -> ResultType<()> {
    let manager = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)?;
    let service = manager.open_service(
        name,
        ServiceAccess::QUERY_CONFIG | ServiceAccess::CHANGE_CONFIG,
    )?;
    let restart = |secs| ServiceAction {
        action_type: ServiceActionType::Restart,
        delay: Duration::from_secs(secs),
    };
    service.update_failure_actions(ServiceFailureActions {
        reset_period: ServiceFailureResetPeriod::After(Duration::from_secs(24 * 60 * 60)),
        reboot_msg: None,
        command: None,
        actions: Some(vec![restart(5), restart(5), restart(30)]),
    })?;

    let current = service.query_config()?.dependencies;
    let has_all = DEPENDENCIES.iter().all(|wanted| {
        current.iter().any(|dep| {
            matches!(dep, ServiceDependency::Service(s)
                if s.to_string_lossy().eq_ignore_ascii_case(wanted))
        })
    });
    if !has_all {
        // ChangeServiceConfig with only the dependencies changed; takes effect
        // the next time the service starts.
        let status = std::process::Command::new("sc.exe")
            .arg("config")
            .arg(name)
            .arg("depend=")
            .arg(DEPENDENCIES.join("/"))
            .creation_flags(CREATE_NO_WINDOW)
            .status()?;
        if !status.success() {
            hbb_common::bail!("sc config depend= exited with {status}");
        }
        log::info!("Service dependencies set to {}", DEPENDENCIES.join("/"));
    }
    Ok(())
}

fn startup_shortcut(name: &str) -> Option<std::path::PathBuf> {
    let data = std::env::var_os("PROGRAMDATA")?;
    Some(
        std::path::Path::new(&data)
            .join(r"Microsoft\Windows\Start Menu\Programs\Startup")
            .join(format!("{name} Tray.lnk")),
    )
}

/// Installs from before the Run key used a Startup-folder shortcut. Replace
/// it (only where it exists, so an install without tray autostart stays so).
fn migrate_tray_autostart(name: &str) -> ResultType<()> {
    let Some(shortcut) = startup_shortcut(name) else {
        return Ok(());
    };
    let exe = std::env::current_exe()?;
    let value = format!("\"{}\" --tray --auto-run", exe.display());
    if !shortcut.exists() {
        // A Run value written before `--auto-run` (b111 test builds).
        let run = RegKey::predef(HKEY_LOCAL_MACHINE).open_subkey_with_flags(RUN_KEY, KEY_ALL_ACCESS);
        if let Ok(run) = run {
            if run.get_value::<String, _>(name).is_ok_and(|old| old == format!("\"{}\" --tray", exe.display())) {
                run.set_value(name, &value)?;
            }
        }
        return Ok(());
    }
    let (run, _) = RegKey::predef(HKEY_LOCAL_MACHINE).create_subkey(RUN_KEY)?;
    run.set_value(name, &value)?;
    std::fs::remove_file(&shortcut)?;
    log::info!("Tray autostart moved to HKLM Run: {value}");
    Ok(())
}
