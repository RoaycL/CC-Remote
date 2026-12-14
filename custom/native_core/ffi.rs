use super::{Controller, Event, Status};
use base::config::keys::OPTION_MD_NATIVE_CORE;
use hbb_common::{
    config::LocalConfig,
    log,
    sysinfo::{Pid, System},
};
use std::{
    ffi::c_void,
    panic::{catch_unwind, UnwindSafe},
    slice, str,
    sync::{Mutex, PoisonError},
};

const MAX_INPUT: usize = 16 * 1024;
const MAX_PAGE_INPUT: usize = 256 * 1024;
type CallbackFn = unsafe extern "C" fn(u64, *const u8, usize, *mut c_void);

#[derive(Clone, Copy)]
struct Callback {
    function: CallbackFn,
    context: *mut c_void,
}

// Rust only forwards the opaque pointer. The host keeps it alive through stop.
unsafe impl Send for Callback {}

struct Active {
    handle: u64,
    callback: Callback,
    controller: Controller,
    in_callback: bool,
}

struct Registry {
    last_handle: u64,
    active: Option<Active>,
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry {
    last_handle: 0,
    active: None,
});

fn ffi_status(call: impl FnOnce() -> Result<(), Status> + UnwindSafe) -> i32 {
    match catch_unwind(call) {
        Ok(Ok(())) => Status::Ok as i32,
        Ok(Err(status)) => status as i32,
        Err(payload) => {
            // Dropping an application-supplied panic payload may also panic.
            std::mem::forget(payload);
            Status::Unavailable as i32
        }
    }
}

struct CallbackGuard(u64);

impl Drop for CallbackGuard {
    fn drop(&mut self) {
        let mut registry = REGISTRY.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(active) = registry.active.as_mut().filter(|a| a.handle == self.0) {
            active.in_callback = false;
        }
    }
}

#[no_mangle]
pub extern "C" fn md_native_core_abi_version() -> u32 {
    1
}

#[cfg(target_os = "windows")]
#[no_mangle]
pub extern "C" fn md_native_core_option_enabled() -> i32 {
    ffi_status(|| {
        if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y" {
            Ok(())
        } else {
            Err(Status::Unavailable)
        }
    })
}

fn prepare_native_shell() -> hbb_common::ResultType<()> {
    const STARTUP: &str = "md-shell-startup";
    const SHELL: &str = "md-native-shell";
    let release = crate::updater::cc::current_version();
    let last = LocalConfig::get_option(STARTUP);
    if last == release {
        return Ok(());
    }
    // Only the first main-window launch of a build is a trial. A crash before
    // the first accepted shell update must not cause a startup loop.
    if let Some((pid, build)) = last.strip_prefix("pending:").and_then(|s| s.split_once(':'))
        .filter(|(_, build)| *build == release)
    {
        if let Ok(pid) = pid.parse::<u32>() {
            if System::new().refresh_process(Pid::from_u32(pid)) {
                return Ok(());
            }
        }
        LocalConfig::refresh_from_file(Some((SHELL, "N")))?;
        return LocalConfig::refresh_from_file(Some((STARTUP, build)));
    }
    let pending = format!("pending:{}:{release}", std::process::id());
    LocalConfig::refresh_from_file(Some((STARTUP, &pending)))?;
    if LocalConfig::get_option(SHELL) == "N" {
        LocalConfig::refresh_from_file(Some((SHELL, "Y")))?;
    }
    Ok(())
}

#[no_mangle]
pub extern "C" fn md_native_core_prepare_main() -> i32 {
    ffi_status(|| {
        if crate::common::is_cm() {
            return Err(Status::Unavailable);
        }
        if let Err(error) = prepare_native_shell() {
            log::warn!("Could not prepare native shell for this release: {error}");
        }
        if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
            return Err(Status::Unavailable);
        }
        crate::ui_interface::start_option_status_sync();
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn md_native_core_bootstrap_main(
    locale: i32,
    callback: Option<CallbackFn>,
    ctx: *mut c_void,
) -> i32 {
    use super::locale::Locale;

    ffi_status(|| {
        if crate::common::is_cm() || LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
            return Err(Status::Unavailable);
        }
        let callback = callback.ok_or(Status::Invalid)?;
        let locale = match locale {
            0 => Locale::SimplifiedChinese,
            1 => Locale::TraditionalChinese,
            2 => Locale::English,
            _ => return Err(Status::Invalid),
        };
        let report = super::bootstrap::shell(locale).to_string();
        unsafe { callback(0, report.as_ptr(), report.len(), ctx) };
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn md_native_core_bootstrap_report(
    request: *const u8,
    len: usize,
    callback: Option<CallbackFn>,
    ctx: *mut c_void,
) -> i32 {
    ffi_status(|| {
        if crate::common::is_cm() || LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
            return Err(Status::Unavailable);
        }
        let callback = callback.ok_or(Status::Invalid)?;
        if request.is_null() || len == 0 || len > MAX_PAGE_INPUT {
            return Err(Status::Invalid);
        }
        let request: super::bootstrap::Request =
            serde_json::from_slice(unsafe { slice::from_raw_parts(request, len) })
                .map_err(|_| Status::Invalid)?;
        let report = request.project()?.to_string();
        if report.len() > super::all_devices::MAX_REPLY {
            return Err(Status::Invalid);
        }
        unsafe { callback(0, report.as_ptr(), report.len(), ctx) };
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn md_native_core_start(
    callback: Option<CallbackFn>,
    ctx: *mut c_void,
    out_handle: *mut u64,
) -> i32 {
    start_with_option(
        || LocalConfig::get_option(OPTION_MD_NATIVE_CORE),
        callback,
        ctx,
        out_handle,
    )
}

pub(super) unsafe fn start_with_option(
    option: impl FnOnce() -> String + UnwindSafe,
    callback: Option<CallbackFn>,
    ctx: *mut c_void,
    out_handle: *mut u64,
) -> i32 {
    if out_handle.is_null() {
        return Status::Invalid as i32;
    }
    out_handle.write(0);
    ffi_status(|| {
        let function = callback.ok_or(Status::Invalid)?;
        if option() != "Y" {
            return Err(Status::Unavailable);
        }
        let mut registry = REGISTRY.lock().map_err(|_| Status::Unavailable)?;
        if registry.active.is_some() {
            return Err(Status::AlreadyStarted);
        }
        let handle = registry
            .last_handle
            .checked_add(1)
            .ok_or(Status::Unavailable)?;
        registry.last_handle = handle;
        registry.active = Some(Active {
            handle,
            callback: Callback {
                function,
                context: ctx,
            },
            controller: Controller::default(),
            in_callback: false,
        });
        out_handle.write(handle);
        drop(registry);
        log::info!(
            "MyDesk native core started (ABI {})",
            md_native_core_abi_version()
        );
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn md_native_core_event(handle: u64, json: *const u8, len: usize) -> i32 {
    ffi_status(|| {
        if handle == 0 || json.is_null() || len == 0 || len > MAX_PAGE_INPUT {
            return Err(Status::Invalid);
        }
        let json = str::from_utf8(slice::from_raw_parts(json, len)).map_err(|_| Status::Invalid)?;
        let event = serde_json::from_str(json).map_err(|_| Status::Invalid)?;
        if len > MAX_INPUT {
            match &event {
                Event::AllDevicesContext { .. }
                | Event::FavoritesContext { .. }
                | Event::IncomingContext { .. }
                | Event::IncomingTimers { .. } => {}
                Event::DevicesContext { payload, .. } if payload.signed_in => {}
                _ => return Err(Status::Invalid),
            }
        }
        let (callback, reply) = {
            let mut registry = REGISTRY.lock().map_err(|_| Status::Unavailable)?;
            let active = registry
                .active
                .as_mut()
                .filter(|a| a.handle == handle)
                .ok_or(Status::Stale)?;
            if active.in_callback {
                return Err(Status::Unavailable);
            }
            let reply = active.controller.event(event)?.to_string();
            active.in_callback = true;
            (active.callback, reply)
        };
        let _guard = CallbackGuard(handle);
        (callback.function)(handle, reply.as_ptr(), reply.len(), callback.context);
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn md_native_core_stop(handle: u64) -> i32 {
    ffi_status(|| {
        if handle == 0 {
            return Err(Status::Invalid);
        }
        let mut registry = REGISTRY.lock().unwrap_or_else(PoisonError::into_inner);
        let active = registry
            .active
            .as_ref()
            .filter(|a| a.handle == handle)
            .ok_or(Status::Stale)?;
        if active.in_callback {
            return Err(Status::Unavailable);
        }
        registry.active = None;
        drop(registry);
        log::info!("MyDesk native core stopped");
        Ok(())
    })
}
