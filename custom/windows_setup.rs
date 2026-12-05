#[derive(Clone, Copy)]
struct Progress {
    state: &'static str,
    percent: u8,
    code: Option<u32>,
}

impl Progress {
    const IDLE: Self = Self::new("idle", 0);

    const fn new(state: &'static str, percent: u8) -> Self {
        Self {
            state,
            percent,
            code: None,
        }
    }

    fn finished(code: u32, percent: u8) -> Self {
        match code {
            0 | 1641 | 3010 => Self::new("done", 100),
            1223 | 1602 => Self::new("cancelled", percent),
            _ => Self {
                state: "failed",
                percent,
                code: Some(code),
            },
        }
    }

    fn json(self) -> String {
        let error = if let Some(code) = self.code {
            let message = match code {
                5 | 740 => "Elevation required",
                1603 => "Installation failed",
                1618 => "Another installation is running",
                1619 | 1620 => "Cannot open MSI package",
                1638 => "Another version is installed",
                _ => "Installer failed",
            };
            format!("{code} {message}")
        } else {
            String::new()
        };
        serde_json::json!({"state": self.state, "percent": self.percent, "error": error})
            .to_string()
    }
}

#[cfg(windows)]
pub(crate) use self::win::{info, launch, progress, start};

#[cfg(windows)]
mod win {
    use super::Progress;
    use crate::{platform::windows as platform, updater::cc};
    use hbb_common::{config, log};
    use std::{
        ffi::OsString,
        io,
        mem::size_of,
        os::windows::{
            ffi::OsStringExt,
            io::{AsRawHandle, FromRawHandle, OwnedHandle},
        },
        path::{Component, Path, PathBuf, Prefix},
        process::Command,
        sync::Mutex,
        thread,
    };
    use windows::{
        core::{HSTRING, PCWSTR},
        Win32::{
            Foundation::{
                ERROR_BROKEN_PIPE, ERROR_NO_DATA, ERROR_PIPE_CONNECTED, HANDLE, WAIT_OBJECT_0,
                WAIT_TIMEOUT, WIN32_ERROR,
            },
            Storage::FileSystem::{ReadFile, FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_ACCESS_INBOUND},
            System::{
                Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED},
                Pipes::{
                    ConnectNamedPipe, CreateNamedPipeW, GetNamedPipeClientProcessId, PIPE_NOWAIT,
                    PIPE_REJECT_REMOTE_CLIENTS,
                },
                SystemInformation::GetWindowsDirectoryW,
                Threading::{GetExitCodeProcess, GetProcessId, WaitForSingleObject},
            },
            UI::{
                Shell::{
                    ShellExecuteExW, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC,
                    SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW,
                },
                WindowsAndMessaging::SW_HIDE,
            },
        },
    };

    const MSI: &str = "cc-remote.msi";
    const WORKER: &str = "cc-remote-msi-worker.exe";
    static PROGRESS: Mutex<Progress> = Mutex::new(Progress::IDLE);

    fn installed() -> hbb_common::ResultType<(String, String)> {
        let key = platform::get_valid_subkey();
        let installer = platform::get_windows_installer_state(&key)?;
        let Some(code) = platform::get_msi_product_code(&key, installer)? else {
            return Ok((String::new(), String::new()));
        };
        let entry = platform::get_msi_uninstall_subkey(&code)?;
        let version = platform::get_reg_string_of(&entry, "DisplayVersion")?.unwrap_or_default();
        let path = platform::get_reg_string_of(&key, "InstallLocation")?
            .filter(|path| !path.is_empty())
            .unwrap_or(platform::get_reg_string_of(&entry, "InstallLocation")?.unwrap_or_default());
        let version = match version.rsplit_once('.') {
            Some((base, build)) if base.matches('.').count() == 2 => format!("{base}+{build}"),
            _ => version,
        };
        Ok((version, path.trim_end_matches('\\').to_owned()))
    }

    fn payload_dir() -> io::Result<PathBuf> {
        let mut exe = std::env::current_exe()?;
        exe.pop();
        Ok(exe)
    }

    pub(crate) fn info() -> String {
        let (version, path) = installed().unwrap_or_else(|err| {
            log::warn!("Could not read installed MSI info: {err}");
            (String::new(), String::new())
        });
        serde_json::json!({
            "version": cc::current_version(),
            "defaultPath": platform::get_default_install_path(),
            "installedVersion": version,
            "installedPath": path,
            "msiFound": payload_dir().is_ok_and(|dir| dir.join(MSI).is_file()),
        })
        .to_string()
    }

    pub(crate) fn start(path: String, desktop_shortcut: bool, start_menu: bool) -> String {
        if config::is_disable_installation() {
            return "installation_disabled".into();
        }
        // The installer property and the worker command line both use quoted strings.
        let target = Path::new(&path);
        if !target.has_root()
            || !matches!(target.components().next(), Some(Component::Prefix(prefix)) if matches!(prefix.kind(), Prefix::Disk(_)))
            || path.get(2..).is_some_and(|rest| {
                rest.chars()
                    .any(|c| c.is_control() || "\"<>|?*:".contains(c))
            })
        {
            return "invalid_path".into();
        }
        let path = path.replace('/', "\\");
        let path = path.trim_end_matches('\\');
        if path.len() <= 2 {
            return "invalid_path".into();
        }
        let Ok(dir) = payload_dir() else {
            return "payload_unavailable".into();
        };
        if !dir.join(MSI).is_file() {
            return "msi_missing".into();
        }
        if !dir.join(WORKER).is_file() {
            return "worker_missing".into();
        }

        let mut current = PROGRESS.lock().unwrap();
        if matches!(current.state, "elevating" | "running") {
            return "install_in_progress".into();
        }
        *current = Progress::new("elevating", 0);
        let parameters = format!(
            r#""{path}" {} {}"#,
            u8::from(desktop_shortcut),
            u8::from(start_menu)
        );
        if let Err(err) = thread::Builder::new()
            .name("msi-setup".into())
            .spawn(move || {
                let code = install(&dir, &parameters).unwrap_or_else(|err| {
                    if err.raw_os_error() != Some(1223) {
                        log::warn!("MSI setup worker failed: {err}");
                    }
                    err.raw_os_error().unwrap_or(1603) as u32
                });
                let mut current = PROGRESS.lock().unwrap();
                *current = Progress::finished(code, current.percent);
            })
        {
            log::error!("Could not start MSI setup thread: {err}");
            *current = Progress::finished(1603, 0);
            return "worker_start_failed".into();
        }
        String::new()
    }

    pub(crate) fn progress() -> String {
        PROGRESS.lock().unwrap().json()
    }

    fn install(dir: &Path, parameters: &str) -> io::Result<u32> {
        let pipe_name = format!(r"\\.\pipe\CC-Remote-Setup-{}", uuid::Uuid::new_v4());
        let pipe = unsafe {
            CreateNamedPipeW(
                &HSTRING::from(&pipe_name),
                PIPE_ACCESS_INBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE,
                PIPE_NOWAIT | PIPE_REJECT_REMOTE_CLIENTS,
                1,
                0,
                4096,
                0,
                None,
            )
        };
        if pipe.is_invalid() {
            return Err(io::Error::last_os_error());
        }
        let _pipe = unsafe { OwnedHandle::from_raw_handle(pipe.0) };
        let parameters = format!(r#""{pipe_name}" {parameters}"#);
        let child = elevate(dir, &parameters)?;
        let process = HANDLE(child.as_raw_handle());
        *PROGRESS.lock().unwrap() = Progress::new("running", 0);

        let worker_pid = unsafe { GetProcessId(process) };
        let mut read_progress = worker_pid != 0;
        loop {
            if read_progress
                && unsafe { ConnectNamedPipe(pipe, None) }
                    .is_err_and(|err| err.code() == ERROR_PIPE_CONNECTED.to_hresult())
            {
                let mut client_pid = 0;
                if unsafe { GetNamedPipeClientProcessId(pipe, &mut client_pid) }.is_ok()
                    && client_pid == worker_pid
                {
                    // The worker sends at most 99 bytes over the life of the pipe.
                    let mut bytes = [0; 99];
                    let mut read = 0;
                    match unsafe { ReadFile(pipe, Some(&mut bytes), Some(&mut read), None) } {
                        Ok(()) if read > 0 => {
                            PROGRESS.lock().unwrap().percent = bytes[read as usize - 1].min(99);
                        }
                        // With PIPE_NOWAIT, ERROR_NO_DATA just means there is nothing to read yet.
                        Err(err) if err.code() != ERROR_NO_DATA.to_hresult() => {
                            if err.code() != ERROR_BROKEN_PIPE.to_hresult() {
                                log::warn!("Could not read MSI progress: {err}");
                            }
                            read_progress = false;
                        }
                        _ => {}
                    }
                }
            }
            match unsafe { WaitForSingleObject(process, 50) } {
                WAIT_TIMEOUT => continue,
                WAIT_OBJECT_0 => {
                    let mut code = 0;
                    unsafe { GetExitCodeProcess(process, &mut code) }.map_err(io::Error::from)?;
                    return Ok(code);
                }
                _ => return Err(io::Error::last_os_error()),
            }
        }
    }

    fn elevate(dir: &Path, parameters: &str) -> io::Result<OwnedHandle> {
        let exe = HSTRING::from(dir.join(WORKER).as_path());
        let directory = HSTRING::from(dir);
        let parameters = HSTRING::from(parameters);
        let mut data = SHELLEXECUTEINFOW {
            cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
            lpVerb: windows::core::w!("runas"),
            lpFile: PCWSTR(exe.as_ptr()),
            lpParameters: PCWSTR(parameters.as_ptr()),
            lpDirectory: PCWSTR(directory.as_ptr()),
            nShow: SW_HIDE.0,
            ..Default::default()
        };
        unsafe {
            CoInitializeEx(None, COINIT_APARTMENTTHREADED)
                .ok()
                .map_err(io::Error::from)?;
            let result =
                ShellExecuteExW(&mut data).map_err(|err| match WIN32_ERROR::from_error(&err) {
                    Some(code) => io::Error::from_raw_os_error(code.0 as i32),
                    None => io::Error::other(err),
                });
            CoUninitialize();
            result?;
            if data.hProcess.is_invalid() {
                return Err(io::Error::other(
                    "MSI worker process handle was not returned",
                ));
            }
            Ok(OwnedHandle::from_raw_handle(data.hProcess.0))
        }
    }

    pub(crate) fn launch() -> bool {
        if PROGRESS.lock().unwrap().state != "done" {
            return false;
        }
        let (_, path) = match installed() {
            Ok(info) => info,
            Err(err) => {
                log::warn!("Could not locate installed CC Remote: {err}");
                return false;
            }
        };
        if path.is_empty() {
            return false;
        }
        let exe = Path::new(&path).join(format!("{}.exe", crate::get_app_name()));
        if !exe.is_file() {
            return false;
        }
        let mut command = if platform::is_elevated(None).unwrap_or(true) {
            let mut buffer = [0; 260];
            let length = unsafe { GetWindowsDirectoryW(Some(&mut buffer)) } as usize;
            if length == 0 || length >= buffer.len() {
                return false;
            }
            let windows = PathBuf::from(OsString::from_wide(&buffer[..length]));
            let mut command = Command::new(windows.join(platform::EXPLORER_EXE));
            command.arg(&exe);
            command
        } else {
            Command::new(exe)
        };
        match command
            .current_dir(path)
            .env_remove(crate::common::PORTABLE_APPNAME_RUNTIME_ENV_KEY)
            .spawn()
        {
            Ok(_) => true,
            Err(err) => {
                log::warn!("Could not launch installed CC Remote: {err}");
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Progress;
    use serde_json::{json, Value};

    #[test]
    fn progress_json_reports_msi_outcomes() {
        for (progress, expected) in [
            (
                Progress::IDLE,
                json!({"state":"idle","percent":0,"error":""}),
            ),
            (
                Progress::finished(3010, 72),
                json!({"state":"done","percent":100,"error":""}),
            ),
            (
                Progress::finished(1223, 0),
                json!({"state":"cancelled","percent":0,"error":""}),
            ),
            (
                Progress::finished(1602, 19),
                json!({"state":"cancelled","percent":19,"error":""}),
            ),
            (
                Progress::finished(1618, 41),
                json!({"state":"failed","percent":41,"error":"1618 Another installation is running"}),
            ),
        ] {
            assert_eq!(
                serde_json::from_str::<Value>(&progress.json()).unwrap(),
                expected
            );
        }
    }
}
