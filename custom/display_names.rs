//! Monitor model names for the display tabs (UU: 「显示屏 1 (VX2757-2K-PRO)」).
//!
//! `friendly_name` maps the capturer's display name (`\\.\DISPLAY1` on
//! Windows, the CGDirectDisplayID on macOS) to the monitor's model name, or
//! "" when it is unknown; the controller then falls back to the resolution.
//! Lookups are cached per name; a miss re-queries, so a newly plugged monitor
//! is picked up on the next display sync.

use std::collections::HashMap;
use std::sync::Mutex;

lazy_static::lazy_static! {
    static ref CACHE: Mutex<HashMap<String, String>> = Default::default();
}

pub fn friendly_name(display_name: &str) -> String {
    if let Some(name) = CACHE.lock().unwrap().get(display_name) {
        return name.clone();
    }
    let mut names = query();
    // Remember misses too (virtual displays have no model), so the display
    // sync does not re-query the OS every time.
    let name = names.entry(display_name.to_owned()).or_default().clone();
    *CACHE.lock().unwrap() = names;
    name
}

#[cfg(windows)]
fn query() -> HashMap<String, String> {
    use std::{mem, ptr};
    use winapi::{
        shared::ntdef::LONG,
        um::wingdi::{
            DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME,
            DISPLAYCONFIG_DEVICE_INFO_HEADER, DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_PATH_INFO,
            DISPLAYCONFIG_SOURCE_DEVICE_NAME, DISPLAYCONFIG_TARGET_DEVICE_NAME,
            DISPLAYCONFIG_TOPOLOGY_ID,
        },
    };

    const QDC_ONLY_ACTIVE_PATHS: u32 = 2;

    #[link(name = "user32")]
    extern "system" {
        fn GetDisplayConfigBufferSizes(flags: u32, paths: *mut u32, modes: *mut u32) -> LONG;
        fn QueryDisplayConfig(
            flags: u32,
            n_paths: *mut u32,
            paths: *mut DISPLAYCONFIG_PATH_INFO,
            n_modes: *mut u32,
            modes: *mut DISPLAYCONFIG_MODE_INFO,
            topology: *mut DISPLAYCONFIG_TOPOLOGY_ID,
        ) -> LONG;
        fn DisplayConfigGetDeviceInfo(packet: *mut DISPLAYCONFIG_DEVICE_INFO_HEADER) -> LONG;
    }

    fn wide(s: &[u16]) -> String {
        let end = s.iter().position(|&c| c == 0).unwrap_or(s.len());
        String::from_utf16_lossy(&s[..end]).trim().to_owned()
    }

    let mut out = HashMap::new();
    unsafe {
        let (mut n_paths, mut n_modes) = (0u32, 0u32);
        if GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut n_paths, &mut n_modes) != 0 {
            return out;
        }
        let mut paths: Vec<DISPLAYCONFIG_PATH_INFO> = vec![mem::zeroed(); n_paths as usize];
        let mut modes: Vec<DISPLAYCONFIG_MODE_INFO> = vec![mem::zeroed(); n_modes as usize];
        if QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &mut n_paths,
            paths.as_mut_ptr(),
            &mut n_modes,
            modes.as_mut_ptr(),
            ptr::null_mut(),
        ) != 0
        {
            return out;
        }
        for path in &paths[..n_paths as usize] {
            let mut source: DISPLAYCONFIG_SOURCE_DEVICE_NAME = mem::zeroed();
            source.header._type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            source.header.size = mem::size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as _;
            source.header.adapterId = path.sourceInfo.adapterId;
            source.header.id = path.sourceInfo.id;
            if DisplayConfigGetDeviceInfo(&mut source.header) != 0 {
                continue;
            }
            let mut target: DISPLAYCONFIG_TARGET_DEVICE_NAME = mem::zeroed();
            target.header._type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
            target.header.size = mem::size_of::<DISPLAYCONFIG_TARGET_DEVICE_NAME>() as _;
            target.header.adapterId = path.targetInfo.adapterId;
            target.header.id = path.targetInfo.id;
            if DisplayConfigGetDeviceInfo(&mut target.header) != 0 {
                continue;
            }
            let gdi = wide(&source.viewGdiDeviceName);
            let model = wide(&target.monitorFriendlyDeviceName);
            // Mirrored outputs share a source: keep the first model found.
            if !gdi.is_empty() && !model.is_empty() {
                out.entry(gdi).or_insert(model);
            }
        }
    }
    out
}

#[cfg(target_os = "macos")]
fn query() -> HashMap<String, String> {
    use cocoa::base::{id, nil};
    use cocoa::foundation::NSString;
    use objc::{class, msg_send, sel, sel_impl};

    unsafe fn string(s: id) -> String {
        if s == nil {
            return String::new();
        }
        let p = NSString::UTF8String(s);
        if p.is_null() {
            return String::new();
        }
        std::ffi::CStr::from_ptr(p).to_string_lossy().trim().to_owned()
    }

    let mut out = HashMap::new();
    unsafe {
        let pool: id = msg_send![class!(NSAutoreleasePool), new];
        let screens: id = msg_send![class!(NSScreen), screens];
        let count: usize = if screens == nil { 0 } else { msg_send![screens, count] };
        let key = NSString::alloc(nil).init_str("NSScreenNumber");
        for i in 0..count {
            let screen: id = msg_send![screens, objectAtIndex: i];
            let responds: bool = msg_send![screen, respondsToSelector: sel!(localizedName)];
            if !responds {
                continue;
            }
            let info: id = msg_send![screen, deviceDescription];
            let number: id = if info == nil { nil } else { msg_send![info, objectForKey: key] };
            if number == nil {
                continue;
            }
            let display_id: u32 = msg_send![number, unsignedIntValue];
            let name: id = msg_send![screen, localizedName];
            let model = string(name);
            if !model.is_empty() {
                out.insert(display_id.to_string(), model);
            }
        }
        let _: () = msg_send![key, release];
        let _: () = msg_send![pool, drain];
    }
    out
}

#[cfg(not(any(windows, target_os = "macos")))]
fn query() -> HashMap<String, String> {
    HashMap::new()
}

/// Adds `friendly_name` to the controller's displays JSON (built upstream as
/// a list of integer maps), matching entries by index.
#[cfg(feature = "flutter")]
pub fn with_names(msg: &str, displays: &[base::message_proto::DisplayInfo]) -> String {
    let Ok(serde_json::Value::Array(mut list)) = serde_json::from_str::<serde_json::Value>(msg)
    else {
        return msg.to_owned();
    };
    for (entry, display) in list.iter_mut().zip(displays) {
        if let (Some(map), false) = (entry.as_object_mut(), display.md_friendly_name.is_empty()) {
            map.insert("friendly_name".into(), display.md_friendly_name.clone().into());
        }
    }
    serde_json::to_string(&list).unwrap_or_else(|_| msg.to_owned())
}
