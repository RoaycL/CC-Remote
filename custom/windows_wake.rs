use super::{blocking, host, next_backoff, time, tokio, Duration, Instant};
use crate::ipc::{self, Data};
use std::{
    io,
    mem::{size_of, zeroed},
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle, RawHandle},
    },
    ptr::{null, null_mut},
};
use winapi::{
    shared::{minwindef::FALSE, ntdef::HANDLE, winerror::ERROR_NO_TOKEN},
    um::{
        jobapi2::{AssignProcessToJobObject, CreateJobObjectW, SetInformationJobObject},
        processthreadsapi::{
            CreateProcessAsUserW, ResumeThread, TerminateProcess, PROCESS_INFORMATION, STARTUPINFOW,
        },
        synchapi::WaitForSingleObject,
        userenv::{CreateEnvironmentBlock, DestroyEnvironmentBlock},
        winbase::{
            CREATE_NO_WINDOW, CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, WAIT_FAILED,
            WAIT_OBJECT_0,
        },
        winnt::{
            JobObjectExtendedLimitInformation, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        },
        wtsapi32::WTSQueryUserToken,
    },
};

pub(super) const ARG: &str = "--mydesk-wake-agent";

async fn read_host_config() -> hbb_common::ResultType<Option<(String, String, String)>> {
    use base::config::keys::{OPTION_API_SERVER, OPTION_CUSTOM_RENDEZVOUS_SERVER};
    let mut connection = ipc::connect(1_000, "").await?;
    connection.send(&Data::Options(None)).await?;
    let Some(Data::Options(Some(mut options))) = connection.next_timeout(1_000).await? else {
        return Ok(None);
    };
    connection.send(&Data::Config(("id".into(), None))).await?;
    let Some(Data::Config((name, Some(id)))) = connection.next_timeout(1_000).await? else {
        return Ok(None);
    };
    Ok((name == "id").then(|| {
        (
            options.remove(OPTION_API_SERVER).unwrap_or_default(),
            options
                .remove(OPTION_CUSTOM_RENDEZVOUS_SERVER)
                .unwrap_or_default(),
            id,
        )
    }))
}

pub(super) async fn host_config() -> Option<(String, String, String)> {
    match time::timeout(Duration::from_secs(2), read_host_config()).await {
        Ok(Ok(Some(config))) => Some(config),
        _ => {
            hbb_common::throttled_log!(
                Duration::from_secs(60),
                debug,
                "MyDesk wake host configuration is temporarily unavailable"
            );
            None
        }
    }
}

pub(super) fn foreground_allowed() -> bool {
    use windows_service::{
        service::{ServiceAccess, ServiceState},
        service_manager::{ServiceManager, ServiceManagerAccess},
        Error,
    };
    let result = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)
        .and_then(|manager| {
            manager.open_service(crate::get_app_name(), ServiceAccess::QUERY_STATUS)
        })
        .and_then(|service| service.query_status());
    match result {
        Ok(status) => status.current_state == ServiceState::Stopped,
        Err(Error::Winapi(error)) => {
            error.raw_os_error()
                == Some(winapi::shared::winerror::ERROR_SERVICE_DOES_NOT_EXIST as i32)
        }
        Err(_) => false,
    }
}

pub(super) async fn supervise() {
    const CHECK_INTERVAL: Duration = Duration::from_secs(5);
    const STABLE_RUN: Duration = Duration::from_secs(30);
    const MAX_FAILURES: u8 = 5;
    let Some(session) = crate::platform::get_current_process_session_id() else {
        return;
    };
    let mut worker: Option<((OwnedHandle, OwnedHandle), Instant)> = None;
    let mut failures = 0;
    let mut backoff = CHECK_INTERVAL;
    let mut launch_at = Instant::now();
    while matches!(
        blocking(crate::platform::is_self_service_running).await,
        Ok(true)
    ) {
        let mut failed = false;
        if let Some(((_, process), started)) = &worker {
            let status = unsafe { WaitForSingleObject(process.as_raw_handle().cast(), 0) };
            if status == WAIT_FAILED {
                hbb_common::throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "Could not check the MyDesk wake process: {}",
                    io::Error::last_os_error()
                );
            }
            if status == WAIT_OBJECT_0 || status == WAIT_FAILED {
                failed = true;
                worker = None;
            } else if started.elapsed() >= STABLE_RUN {
                failures = 0;
                backoff = CHECK_INTERVAL;
            }
        }
        if !failed && worker.is_none() && Instant::now() >= launch_at {
            match blocking(move || launch(session)).await {
                Ok(Ok(child)) => worker = Some((child, Instant::now())),
                Ok(Err(error)) if error.raw_os_error() == Some(ERROR_NO_TOKEN as i32) => {
                    // There is no interactive user yet.
                    launch_at = Instant::now() + Duration::from_secs(30);
                }
                Ok(Err(error)) => {
                    hbb_common::throttled_log!(
                        Duration::from_secs(60),
                        warn,
                        "Could not launch the MyDesk wake worker: {error}"
                    );
                    failed = true;
                }
                Err(_) => return,
            }
        }
        if failed {
            failures += 1;
            if failures >= MAX_FAILURES {
                hbb_common::log::warn!(
                    "MyDesk wake worker stopped after repeated startup failures"
                );
                return;
            }
            launch_at = Instant::now() + backoff;
            backoff = next_backoff(backoff);
        }
        time::sleep(CHECK_INTERVAL).await;
    }
}

fn launch(session: u32) -> io::Result<(OwnedHandle, OwnedHandle)> {
    let exe = std::env::current_exe()?;
    let mut command: Vec<u16> = std::ffi::OsStr::new("\"")
        .encode_wide()
        .chain(exe.as_os_str().encode_wide())
        .chain(format!("\" {ARG}").encode_utf16())
        .chain(Some(0))
        .collect();
    let exe: Vec<u16> = exe.as_os_str().encode_wide().chain(Some(0)).collect();

    // The server runs as SYSTEM even in the interactive session. Start with the
    // session's primary user token and environment, and tie the child to this host.
    unsafe {
        let mut token: HANDLE = null_mut();
        if WTSQueryUserToken(session, &mut token) == FALSE {
            return Err(io::Error::last_os_error());
        }
        let _token = OwnedHandle::from_raw_handle(token.cast());

        let job = CreateJobObjectW(null_mut(), null());
        if job.is_null() {
            return Err(io::Error::last_os_error());
        }
        let job_handle = OwnedHandle::from_raw_handle(job.cast());
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            (&mut limits as *mut JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        ) == FALSE
        {
            return Err(io::Error::last_os_error());
        }

        let mut environment = null_mut();
        if CreateEnvironmentBlock(&mut environment, token, FALSE) == FALSE {
            return Err(io::Error::last_os_error());
        }
        let mut startup: STARTUPINFOW = zeroed();
        startup.cb = size_of::<STARTUPINFOW>() as u32;
        let mut child: PROCESS_INFORMATION = zeroed();
        let created = CreateProcessAsUserW(
            token,
            exe.as_ptr(),
            command.as_mut_ptr(),
            null_mut(),
            null_mut(),
            FALSE,
            CREATE_NO_WINDOW | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT,
            environment.cast(),
            null(),
            &mut startup,
            &mut child,
        );
        let error = (created == FALSE).then(io::Error::last_os_error);
        if DestroyEnvironmentBlock(environment) == FALSE {
            hbb_common::log::warn!("Could not free the MyDesk wake user environment");
        }
        if let Some(error) = error {
            return Err(error);
        }
        let process = OwnedHandle::from_raw_handle(child.hProcess as RawHandle);
        let _thread = OwnedHandle::from_raw_handle(child.hThread as RawHandle);
        if AssignProcessToJobObject(job, child.hProcess) == FALSE
            || ResumeThread(child.hThread) == u32::MAX
        {
            let error = io::Error::last_os_error();
            if TerminateProcess(child.hProcess, 1) == FALSE {
                hbb_common::log::warn!("Could not stop the MyDesk wake child after launch failed");
            }
            return Err(error);
        }
        Ok((job_handle, process))
    }
}

// This entry point is in the standalone user process, outside the server runtime.
#[tokio::main(flavor = "current_thread")]
pub(super) async fn run() {
    if !crate::platform::is_root() {
        #[cfg(feature = "flutter")]
        tokio::spawn(super::update_background::run());
        #[cfg(feature = "flutter")]
        tokio::spawn(super::remote_sessions::run());
        #[cfg(feature = "flutter")]
        super::relay_sync::start();
        #[cfg(feature = "flutter")]
        tokio::spawn(super::wallpaper_upload::run());
        // Installed hosts run --server as SYSTEM, which skips the power agent;
        // this per-user worker is where it has to live (mydesk-power.lock
        // keeps a portable --server from running a second one).
        #[cfg(feature = "flutter")]
        tokio::spawn(super::power::run());
        host().await;
    }
}
