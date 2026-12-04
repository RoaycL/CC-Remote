use super::screen_lock_status;
use core_foundation::{
    base::{CFType, TCFType},
    dictionary::CFDictionary,
    number::CFNumber,
    string::CFString,
};
use core_graphics::{
    event::{CGEvent, CGEventTapLocation},
    event_source::{CGEventSource, CGEventSourceStateID},
    window::{copy_window_info, kCGNullWindowID, kCGWindowListOptionOnScreenOnly},
};
use hbb_common::libc;

fn loginwindow_pid() -> Option<i32> {
    let windows = copy_window_info(kCGWindowListOptionOnScreenOnly, kCGNullWindowID)?;
    let owner = CFString::new("kCGWindowOwnerPID");
    for window in windows.iter() {
        let window = unsafe { CFDictionary::<CFString, CFType>::wrap_under_get_rule(*window as _) };
        let Some(pid) = window
            .find(&owner)
            .and_then(|value| value.downcast::<CFNumber>())
            .and_then(|number| number.to_i32())
        else {
            continue;
        };
        let mut path = [0u8; 4096];
        let size = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
        if size > 0
            && path.split(|&byte| byte == 0).next()
                == Some(b"/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow")
        {
            return Some(pid);
        }
    }
    None
}

pub(crate) fn type_lock_screen_password(password: &str) -> Option<()> {
    if screen_lock_status() != Some(true) {
        return None;
    }

    let source = CGEventSource::new(CGEventSourceStateID::Private).ok()?;
    // Shift wakes the display or password-protected screen saver without submitting anything.
    for down in [true, false] {
        CGEvent::new_keyboard_event(source.clone(), 56, down)
            .ok()?
            .post(CGEventTapLocation::HID);
    }
    std::thread::sleep(std::time::Duration::from_millis(650));

    let pid = loginwindow_pid()?;
    if screen_lock_status() != Some(true) {
        return None;
    }
    // Address loginwindow directly so a local unlock cannot redirect the password to another app.
    for character in password.chars() {
        let event = CGEvent::new_keyboard_event(source.clone(), 0, true).ok()?;
        let mut utf16 = [0; 2];
        event.set_string_from_utf16_unchecked(character.encode_utf16(&mut utf16));
        event.post_to_pid(pid);
    }
    for down in [true, false] {
        CGEvent::new_keyboard_event(source.clone(), 36, down)
            .ok()?
            .post_to_pid(pid);
    }
    Some(())
}
