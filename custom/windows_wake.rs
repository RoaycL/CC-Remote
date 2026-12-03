use super::{host, time, tokio, Duration};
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
    shared::{minwindef::FALSE, ntdef::HANDLE},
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

pub(super) async fn supervise() {
    let Some(session) = crate::platform::get_current_process_session_id() else {
        return;
    };
    let mut worker: Option<(OwnedHandle, OwnedHandle)> = None;
    while crate::platform::is_self_service_running() {
        if let Some((_, process)) = &worker {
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
                worker = None;
            }
        }
        if worker.is_none() {
            match launch(session) {
                Ok(child) => worker = Some(child),
                Err(error) => hbb_common::throttled_log!(
                    Duration::from_secs(60),
                    debug,
                    "MyDesk wake user session unavailable: {error}"
                ),
            }
        }
        time::sleep(Duration::from_secs(5)).await;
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
    if !crate::platform::is_root() && crate::platform::is_self_service_running() {
        host().await;
    }
}
