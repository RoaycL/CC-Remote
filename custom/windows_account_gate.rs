pub(crate) fn account_token_for_server_session() -> Option<String> {
    use std::{
        fs,
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
        path::PathBuf,
    };
    use windows::Win32::{
        Foundation::HANDLE,
        Security::{ImpersonateLoggedOnUser, RevertToSelf},
        System::Com::CoTaskMemFree,
        UI::Shell::{FOLDERID_RoamingAppData, SHGetKnownFolderPath, KF_FLAG_DEFAULT},
    };

    struct Impersonation;
    impl Drop for Impersonation {
        fn drop(&mut self) {
            if unsafe { RevertToSelf() }.is_err() {
                log::error!("Account gate could not end Windows user impersonation");
                std::process::abort();
            }
        }
    }

    let session = get_current_process_session_id()?;
    let mut user = std::ptr::null_mut();
    if unsafe { winapi::um::wtsapi32::WTSQueryUserToken(session, &mut user) } == FALSE {
        return None;
    }
    let user = unsafe { OwnedHandle::from_raw_handle(user.cast()) };
    let handle = HANDLE(user.as_raw_handle().cast());

    // The interactive user controls this path, so open it with that user's rights.
    unsafe { ImpersonateLoggedOnUser(handle) }.ok()?;
    let _impersonation = Impersonation;
    let roaming =
        unsafe { SHGetKnownFolderPath(&FOLDERID_RoamingAppData, KF_FLAG_DEFAULT, Some(handle)) }
            .ok()?;
    let path = unsafe { roaming.to_string() };
    unsafe { CoTaskMemFree(Some(roaming.0.cast())) };
    let file = {
        let app = hbb_common::config::APP_NAME.read().unwrap();
        PathBuf::from(path.ok()?)
            .join(app.as_str())
            .join("config")
            .join(format!("{app}_local.toml"))
    };
    let config: hbb_common::toml::Value = fs::read_to_string(file).ok()?.parse().ok()?;
    Some(
        config
            .get("options")?
            .get("access_token")?
            .as_str()?
            .to_owned(),
    )
}
