use super::{Controller, Status};
use base::config::keys::OPTION_MD_NATIVE_CORE;
use hbb_common::config::LocalConfig;
use std::{
    ffi::c_void,
    slice, str,
    sync::{Condvar, Mutex},
};

const MAX_INPUT: usize = 16 * 1024;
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
    in_flight: usize,
    stopping: bool,
}

struct Registry {
    last_handle: u64,
    active: Option<Active>,
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry {
    last_handle: 0,
    active: None,
});
static CALLBACKS_DRAINED: Condvar = Condvar::new();

#[no_mangle]
pub extern "C" fn md_native_core_abi_version() -> u32 {
    1
}

#[no_mangle]
pub unsafe extern "C" fn md_native_core_start(
    callback: Option<CallbackFn>,
    ctx: *mut c_void,
    out_handle: *mut u64,
) -> i32 {
    start_with_option(
        &LocalConfig::get_option(OPTION_MD_NATIVE_CORE),
        callback,
        ctx,
        out_handle,
    )
}

pub(super) unsafe fn start_with_option(
    option: &str,
    callback: Option<CallbackFn>,
    ctx: *mut c_void,
    out_handle: *mut u64,
) -> i32 {
    if out_handle.is_null() {
        return Status::Invalid as i32;
    }
    out_handle.write(0);
    let Some(function) = callback else {
        return Status::Invalid as i32;
    };
    if option != "Y" {
        return Status::Unavailable as i32;
    }
    let mut registry = REGISTRY.lock().unwrap();
    if registry.active.is_some() {
        return Status::AlreadyStarted as i32;
    }
    let Some(handle) = registry.last_handle.checked_add(1) else {
        return Status::Unavailable as i32;
    };
    registry.last_handle = handle;
    registry.active = Some(Active {
        handle,
        callback: Callback {
            function,
            context: ctx,
        },
        controller: Controller::default(),
        in_flight: 0,
        stopping: false,
    });
    out_handle.write(handle);
    Status::Ok as i32
}

#[no_mangle]
pub unsafe extern "C" fn md_native_core_event(handle: u64, json: *const u8, len: usize) -> i32 {
    if handle == 0 || json.is_null() || len == 0 || len > MAX_INPUT {
        return Status::Invalid as i32;
    }
    let Ok(json) = str::from_utf8(slice::from_raw_parts(json, len)) else {
        return Status::Invalid as i32;
    };
    let Ok(event) = serde_json::from_str(json) else {
        return Status::Invalid as i32;
    };
    let (callback, reply) = {
        let mut registry = REGISTRY.lock().unwrap();
        let Some(active) = registry
            .active
            .as_mut()
            .filter(|a| a.handle == handle && !a.stopping)
        else {
            return Status::Stale as i32;
        };
        let reply = match active.controller.event(event) {
            Ok(reply) => reply,
            Err(status) => return status as i32,
        };
        active.in_flight += 1;
        (active.callback, reply)
    };

    let reply = reply.to_string();
    (callback.function)(handle, reply.as_ptr(), reply.len(), callback.context);

    // Stop keeps this handle registered until its last callback returns.
    let mut registry = REGISTRY.lock().unwrap();
    if let Some(active) = registry.active.as_mut() {
        active.in_flight -= 1;
        if active.stopping && active.in_flight == 0 {
            CALLBACKS_DRAINED.notify_all();
        }
    }
    Status::Ok as i32
}

#[no_mangle]
pub extern "C" fn md_native_core_stop(handle: u64) -> i32 {
    if handle == 0 {
        return Status::Invalid as i32;
    }
    let mut registry = REGISTRY.lock().unwrap();
    let Some(active) = registry.active.as_mut().filter(|a| a.handle == handle) else {
        return Status::Stale as i32;
    };
    active.stopping = true;
    let mut registry = CALLBACKS_DRAINED
        .wait_while(registry, |registry| {
            registry
                .active
                .as_ref()
                .is_some_and(|a| a.handle == handle && a.in_flight > 0)
        })
        .unwrap();
    if registry.active.as_ref().is_some_and(|a| a.handle == handle) {
        registry.active = None;
        Status::Ok as i32
    } else {
        Status::Stale as i32
    }
}
