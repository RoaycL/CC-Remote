use super::*;
use std::os::windows::ffi::OsStrExt;

pub(crate) fn screen_lock_status() -> Option<bool> {
    let session_id = get_current_process_session_id()?;
    match (
        is_session_locked_flag(session_id),
        is_session_prelogin(session_id),
    ) {
        (Some(true), _) | (_, Some(true)) => Some(true),
        (Some(false), Some(false)) => Some(false),
        _ => None,
    }
}

struct InputDesktop {
    previous: HDESK,
    attached: HDESK,
}

impl InputDesktop {
    fn attach() -> Option<Self> {
        unsafe {
            let previous = GetThreadDesktop(winapi::um::processthreadsapi::GetCurrentThreadId());
            if previous.is_null() {
                return None;
            }
            let attached = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS);
            if attached.is_null() {
                return None;
            }
            if SetThreadDesktop(attached) == FALSE {
                CloseDesktop(attached);
                return None;
            }
            Some(Self { previous, attached })
        }
    }
}

impl Drop for InputDesktop {
    fn drop(&mut self) {
        unsafe {
            SetThreadDesktop(self.previous);
            CloseDesktop(self.attached);
        }
    }
}

fn on_winlogon_desktop() -> bool {
    unsafe {
        let desktop = GetThreadDesktop(winapi::um::processthreadsapi::GetCurrentThreadId());
        let mut name = [0u16; 32];
        let mut active: BOOL = FALSE;
        let mut needed = 0;
        GetUserObjectInformationW(
            desktop.cast(),
            UOI_NAME as _,
            name.as_mut_ptr().cast(),
            std::mem::size_of_val(&name) as u32,
            &mut needed,
        ) != FALSE
            && name
                .split(|&c| c == 0)
                .next()
                .is_some_and(|name| String::from_utf16_lossy(name).eq_ignore_ascii_case("Winlogon"))
            && GetUserObjectInformationW(
                desktop.cast(),
                UOI_IO as _,
                (&mut active as *mut BOOL).cast(),
                std::mem::size_of_val(&active) as u32,
                &mut needed,
            ) != FALSE
            && active == TRUE
    }
}

fn login_ui_in_foreground() -> bool {
    let mut pid = 0;
    let thread = unsafe { GetWindowThreadProcessId(GetForegroundWindow(), &mut pid) };
    if thread == 0 || !get_pids("LogonUI.exe").is_ok_and(|pids| pids.contains(&pid)) {
        return false;
    }
    let mut gui: GUITHREADINFO = unsafe { std::mem::zeroed() };
    gui.cbSize = std::mem::size_of_val(&gui) as u32;
    (unsafe { GetGUIThreadInfo(thread, &mut gui) }) != FALSE && !gui.hwndFocus.is_null()
}

fn key_inputs(key: WORD, scan: WORD, flags: DWORD) -> [INPUT; 2] {
    [flags, flags | KEYEVENTF_KEYUP].map(|dw_flags| {
        let mut input: INPUT = unsafe { std::mem::zeroed() };
        input.type_ = INPUT_KEYBOARD;
        unsafe {
            *input.u.ki_mut() = KEYBDINPUT {
                wVk: key,
                wScan: scan,
                dwFlags: dw_flags,
                time: 0,
                dwExtraInfo: enigo::ENIGO_INPUT_EXTRA_VALUE as _,
            };
        }
        input
    })
}

fn send_winlogon_input(inputs: &mut [INPUT]) -> bool {
    // Keep the thread attached to Winlogon and require it to own input at submission.
    on_winlogon_desktop()
        && unsafe {
            SendInput(
                inputs.len() as u32,
                inputs.as_mut_ptr(),
                std::mem::size_of::<INPUT>() as i32,
            )
        } == inputs.len() as u32
}

pub(crate) fn type_lock_screen_password(password: &str) -> Option<()> {
    if screen_lock_status() != Some(true) {
        return None;
    }
    let _desktop = InputDesktop::attach()?;
    if !on_winlogon_desktop() {
        return None;
    }

    let policy = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey(r"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System");
    let requires_sas = policy
        .and_then(|key| key.get_value::<u32, _>("DisableCAD"))
        .is_ok_and(|value| value == 0);
    if !requires_sas {
        send_winlogon_input(&mut key_inputs(VK_SPACE as _, 0, 0));
        std::thread::sleep(Duration::from_millis(350));
    }
    if (requires_sas || !login_ui_in_foreground()) && screen_lock_status() == Some(true) {
        if crate::server::input_service::send_sas().is_err() {
            return None;
        }
        std::thread::sleep(Duration::from_millis(650));
    }
    for _ in 0..6 {
        if screen_lock_status() != Some(true) || !on_winlogon_desktop() {
            return None;
        }
        if login_ui_in_foreground() {
            break;
        }
        std::thread::sleep(Duration::from_millis(150));
    }

    if is_pin(password) {
        return type_pin(password);
    }
    let mut inputs: Vec<_> = std::ffi::OsStr::new(password)
        .encode_wide()
        .flat_map(|unit| key_inputs(0, unit, KEYEVENTF_UNICODE))
        .collect();
    inputs.extend(key_inputs(VK_RETURN as _, 0, 0));
    (screen_lock_status() == Some(true)
        && login_ui_in_foreground()
        && send_winlogon_input(&mut inputs))
    .then_some(())
}

/// A Windows Hello PIN is digits only; a password almost never is.
fn is_pin(secret: &str) -> bool {
    (4..=127).contains(&secret.len()) && secret.bytes().all(|b| b.is_ascii_digit())
}

/// The Windows Hello PIN box filters Unicode packets on some builds, and it
/// signs in on its own once a numeric PIN is complete. Type real numeric
/// keypad keys (layout and NumLock independent) and only press Enter if the
/// box is still waiting, so the extra key never lands on the desktop.
fn type_pin(pin: &str) -> Option<()> {
    use winapi::um::winuser::{MapVirtualKeyW, MAPVK_VK_TO_VSC, VK_NUMPAD0};
    let mut inputs: Vec<_> = pin
        .bytes()
        .flat_map(|digit| {
            let vk = (VK_NUMPAD0 as u8 + (digit - b'0')) as WORD;
            let scan = unsafe { MapVirtualKeyW(vk as _, MAPVK_VK_TO_VSC) } as WORD;
            key_inputs(vk, scan, 0)
        })
        .collect();
    if !(screen_lock_status() == Some(true)
        && login_ui_in_foreground()
        && send_winlogon_input(&mut inputs))
    {
        return None;
    }
    std::thread::sleep(Duration::from_millis(600));
    if screen_lock_status() == Some(true) && login_ui_in_foreground() {
        send_winlogon_input(&mut key_inputs(VK_RETURN as _, 0, 0));
    }
    Some(())
}
