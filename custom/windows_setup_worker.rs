#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    std::process::exit(worker::install() as i32);
}

#[derive(Default)]
struct MsiProgress {
    total: u64,
    completed: u64,
    action_step: u64,
    executing: bool,
}

impl MsiProgress {
    fn message(&mut self, message: &str) {
        let mut fields = message.split_whitespace();
        let mut read_field = |label| {
            (fields.next()? == label)
                .then(|| fields.next()?.parse::<u32>().ok())
                .flatten()
                .map(u64::from)
        };
        let Some(kind) = read_field("1:") else {
            return;
        };
        let Some(ticks) = read_field("2:") else {
            return;
        };
        match kind {
            0 => {
                if read_field("3:").is_some() {
                    if let Some(phase) = read_field("4:") {
                        self.total = ticks;
                        self.completed = 0;
                        self.action_step = 0;
                        self.executing = phase == 1;
                    }
                }
            }
            1 => {
                self.action_step = if read_field("3:") == Some(1) {
                    ticks
                } else {
                    0
                };
            }
            2 => self.advance(ticks),
            3 => self.total += ticks,
            _ => {}
        }
    }

    fn advance(&mut self, ticks: u64) {
        self.completed = (self.completed + ticks).min(self.total);
    }

    fn percent(&self) -> u8 {
        let total = self.total.max(1);
        if self.executing {
            (20 + self.completed * 79 / total) as u8
        } else {
            (self.completed * 19 / total) as u8
        }
    }
}

#[cfg(windows)]
mod worker {
    use super::MsiProgress;
    use std::{
        ffi::{c_void, OsStr},
        fs::{File, OpenOptions},
        io::Write,
        os::windows::{ffi::OsStrExt, fs::OpenOptionsExt},
        ptr::null_mut,
    };

    const INSTALLUILEVEL_NONE: i32 = 2;
    const INSTALLMESSAGE_ACTIONSTART: u32 = 0x0800_0000;
    const INSTALLMESSAGE_ACTIONDATA: u32 = 0x0900_0000;
    const INSTALLMESSAGE_PROGRESS: u32 = 0x0a00_0000;
    const INSTALLLOGMODES: u32 = (1 << 8) | (1 << 9) | (1 << 10);
    const MSIOPENPACKAGEFLAGS_IGNOREMACHINESTATE: u32 = 1;
    const INSTALLSTATE_DEFAULT: i32 = 5;
    const SECURITY_IDENTIFICATION: u32 = 0x0001_0000;
    const ERROR_INVALID_PARAMETER: u32 = 87;
    const ERROR_INSTALL_FAILURE: u32 = 1603;
    const ERROR_INSTALL_PACKAGE_OPEN_FAILED: u32 = 1619;

    type UiHandler = Option<unsafe extern "system" fn(*mut c_void, u32, *const u16) -> i32>;

    #[link(name = "msi")]
    extern "system" {
        fn MsiSetInternalUI(level: i32, window: *mut *mut c_void) -> i32;
        fn MsiSetExternalUIW(handler: UiHandler, filter: u32, context: *mut c_void) -> UiHandler;
        fn MsiInstallProductW(package: *const u16, command: *const u16) -> u32;
        fn MsiOpenPackageExW(path: *const u16, options: u32, product: *mut u32) -> u32;
        fn MsiGetPropertyW(product: u32, name: *const u16, value: *mut u16, size: *mut u32) -> u32;
        fn MsiQueryProductStateW(code: *const u16) -> i32;
        fn MsiCloseHandle(product: u32) -> u32;
    }

    struct Ui {
        progress: MsiProgress,
        sent: u8,
        pipe: Option<File>,
    }

    unsafe extern "system" fn on_message(context: *mut c_void, kind: u32, text: *const u16) -> i32 {
        let ui = &mut *context.cast::<Ui>();
        match kind & 0xff00_0000 {
            INSTALLMESSAGE_PROGRESS if !text.is_null() => {
                let mut len = 0;
                while *text.add(len) != 0 {
                    len += 1;
                }
                let text = String::from_utf16_lossy(std::slice::from_raw_parts(text, len));
                ui.progress.message(&text);
            }
            INSTALLMESSAGE_ACTIONSTART => ui.progress.action_step = 0,
            INSTALLMESSAGE_ACTIONDATA => ui.progress.advance(ui.progress.action_step),
            _ => return 0,
        }
        let percent = ui.progress.percent();
        if percent > ui.sent {
            ui.sent = percent;
            if let Some(pipe) = &mut ui.pipe {
                if pipe.write_all(&[percent]).is_err() {
                    // The setup window can close while MSI is still committing.
                    ui.pipe = None;
                }
            }
        }
        1 // IDOK
    }

    fn wide(value: impl AsRef<OsStr>) -> Vec<u16> {
        value.as_ref().encode_wide().chain([0]).collect()
    }

    fn is_repair(package: &[u16]) -> Result<bool, u32> {
        let mut product = 0;
        let code = unsafe {
            MsiOpenPackageExW(
                package.as_ptr(),
                MSIOPENPACKAGEFLAGS_IGNOREMACHINESTATE,
                &mut product,
            )
        };
        if code != 0 {
            return Err(code);
        }

        let mut product_code = [0; 39];
        let mut size = product_code.len() as u32;
        let code = unsafe {
            let code = MsiGetPropertyW(
                product,
                wide("ProductCode").as_ptr(),
                product_code.as_mut_ptr(),
                &mut size,
            );
            MsiCloseHandle(product);
            code
        };
        if code != 0 {
            return Err(code);
        }
        Ok(unsafe { MsiQueryProductStateW(product_code.as_ptr()) } == INSTALLSTATE_DEFAULT)
    }

    pub(super) fn install() -> u32 {
        let args: Vec<_> = std::env::args().skip(1).collect();
        let [pipe, path, desktop, menu] = args.as_slice() else {
            return ERROR_INVALID_PARAMETER;
        };
        let Some(id) = pipe.strip_prefix(r"\\.\pipe\CC-Remote-Setup-") else {
            return ERROR_INVALID_PARAMETER;
        };
        if id.len() != 36
            || !id.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-')
            || path.contains(['"', '\0'])
            || !matches!(desktop.as_str(), "0" | "1")
            || !matches!(menu.as_str(), "0" | "1")
        {
            return ERROR_INVALID_PARAMETER;
        }
        let Ok(exe) = std::env::current_exe() else {
            return ERROR_INSTALL_PACKAGE_OPEN_FAILED;
        };
        let package = wide(exe.with_file_name("cc-remote.msi"));
        let Ok(pipe) = OpenOptions::new()
            .write(true)
            .security_qos_flags(SECURITY_IDENTIFICATION)
            .open(pipe)
        else {
            return ERROR_INSTALL_FAILURE;
        };

        let previous_ui = unsafe { MsiSetInternalUI(INSTALLUILEVEL_NONE, null_mut()) };
        let mut ui = Ui {
            progress: MsiProgress::default(),
            sent: 0,
            pipe: Some(pipe),
        };
        let result = match is_repair(&package) {
            Ok(repair) => {
                let options = if repair {
                    // Maintenance repairs the existing location and installed components.
                    "REINSTALL=ALL REINSTALLMODE=vomus".to_owned()
                } else {
                    format!(
                        r#"MDSETUPINSTALLFOLDER="{path}" CREATEDESKTOPSHORTCUTS={desktop} CREATESTARTMENUSHORTCUTS={menu}"#
                    )
                };
                let options = wide(format!("{options} LAUNCH_TRAY_APP=N REBOOT=ReallySuppress"));
                unsafe {
                    let previous = MsiSetExternalUIW(
                        Some(on_message),
                        INSTALLLOGMODES,
                        (&mut ui as *mut Ui).cast(),
                    );
                    let result = MsiInstallProductW(package.as_ptr(), options.as_ptr());
                    MsiSetExternalUIW(previous, 0, null_mut());
                    result
                }
            }
            Err(code) => code,
        };
        unsafe { MsiSetInternalUI(previous_ui, null_mut()) };
        result
    }
}

#[cfg(test)]
mod tests {
    use super::MsiProgress;

    #[test]
    fn progress_counts_msi_ticks_and_action_data() {
        let mut progress = MsiProgress::default();
        progress.message("1: 0 2: 100 3: 0 4: 0");
        progress.message("1: 2 2: 50");
        assert_eq!(progress.percent(), 9);

        progress.message("1: 0 2: 200 3: 1 4: 1");
        progress.message("1: 1 2: 20 3: 1");
        progress.advance(progress.action_step);
        progress.message("1: 2 2: 80");
        assert_eq!(progress.percent(), 59);

        progress.message("1: 3 2: 200");
        progress.message("1: 2 2: 100");
        progress.message("1: 2 2: invalid");
        assert_eq!(progress.percent(), 59);
        progress.message("1: 2 2: 900");
        assert_eq!(progress.percent(), 99);
    }
}
