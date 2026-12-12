// The selected image may be replaced in place, or the OS may select a
// completely different file. Re-arm both watches after each change.
use hbb_common::tokio::sync::watch;
use std::{path::Path, sync::OnceLock, time::Duration};

pub fn subscribe() -> watch::Receiver<()> {
    static EVENTS: OnceLock<watch::Sender<()>> = OnceLock::new();
    EVENTS
        .get_or_init(|| {
            let (tx, _) = watch::channel(());
            #[cfg(any(target_os = "macos", target_os = "windows"))]
            {
                let sender = tx.clone();
                let _ = std::thread::Builder::new()
                    .name("wallpaper-watch".into())
                    .spawn(move || {
                        loop {
                            let before = super::source_stamp();
                            match wait(before.as_ref().map(|s| s.0.as_path())) {
                                Some(true) => {
                                    // Image and preference writes often arrive together.
                                    std::thread::sleep(Duration::from_millis(650));
                                    // Ignore unrelated writes in the same directory.
                                    if super::source_stamp() == before {
                                        continue;
                                    }
                                    sender.send_replace(());
                                    let _ = crate::flutter::push_global_event(
                                        crate::flutter::APP_TYPE_MAIN,
                                        r#"{"name":"md-wallpaper-changed"}"#.into(),
                                    );
                                }
                                Some(false) => {}
                                None => std::thread::sleep(Duration::from_secs(60)),
                            }
                        }
                    });
            }
            tx
        })
        .subscribe()
}

#[cfg(target_os = "macos")]
fn wait(image: Option<&Path>) -> Option<bool> {
    use hbb_common::libc;
    use std::os::unix::{
        fs::OpenOptionsExt,
        io::{AsRawFd, FromRawFd},
    };
    let fd = unsafe { libc::kqueue() };
    if fd < 0 {
        return None;
    }
    let queue = unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) };
    let store = std::path::PathBuf::from(std::env::var_os("HOME")?)
        .join("Library/Application Support/com.apple.wallpaper/Store");
    let index = store.join("Index.plist");
    let mut files = Vec::new();
    for path in [Some(store.as_path()), Some(index.as_path()), image]
        .into_iter()
        .flatten()
    {
        let Ok(file) = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_EVTONLY)
            .open(path)
        else {
            continue;
        };
        let change = libc::kevent {
            ident: file.as_raw_fd() as _,
            filter: libc::EVFILT_VNODE,
            flags: libc::EV_ADD | libc::EV_ONESHOT,
            fflags: libc::NOTE_WRITE | libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_ATTRIB,
            data: 0,
            udata: std::ptr::null_mut(),
        };
        if unsafe {
            libc::kevent(
                queue.as_raw_fd(),
                &change,
                1,
                std::ptr::null_mut(),
                0,
                std::ptr::null(),
            )
        } == 0
        {
            files.push(file);
        }
    }
    if files.is_empty() {
        return None;
    }
    let mut event = std::mem::MaybeUninit::uninit();
    let timeout = libc::timespec {
        tv_sec: 60,
        tv_nsec: 0,
    };
    let result = unsafe {
        libc::kevent(
            queue.as_raw_fd(),
            std::ptr::null(),
            0,
            event.as_mut_ptr(),
            1,
            &timeout,
        )
    };
    (result >= 0).then_some(result > 0)
}

#[cfg(target_os = "windows")]
fn wait(image: Option<&Path>) -> Option<bool> {
    use windows::{
        core::HSTRING,
        Win32::{
            Foundation::{CloseHandle, WAIT_FAILED, WAIT_TIMEOUT},
            Storage::FileSystem::{
                FindCloseChangeNotification, FindFirstChangeNotificationW,
                FILE_NOTIFY_CHANGE_FILE_NAME, FILE_NOTIFY_CHANGE_LAST_WRITE,
            },
            System::{
                Registry::*,
                Threading::{CreateEventW, WaitForMultipleObjects},
            },
        },
    };
    let themes = std::env::var_os("APPDATA")
        .map(|p| std::path::PathBuf::from(p).join(r"Microsoft\Windows\Themes"));
    let mut dirs = Vec::new();
    unsafe {
        let mut key = HKEY::default();
        let event = CreateEventW(None, false, false, None).ok();
        let mut handles = Vec::new();
        if let Some(ev) = event {
            if RegOpenKeyExW(
                HKEY_CURRENT_USER,
                windows::core::w!("Control Panel\\Desktop"),
                None,
                KEY_NOTIFY,
                &mut key,
            )
            .is_ok()
                && RegNotifyChangeKeyValue(key, false, REG_NOTIFY_CHANGE_LAST_SET, Some(ev), true)
                    .is_ok()
            {
                handles.push(ev);
            }
        }
        for path in [themes.as_deref(), image.and_then(Path::parent)]
            .into_iter()
            .flatten()
        {
            if !path.is_absolute() || path.to_string_lossy().starts_with(r"\\") {
                continue;
            }
            if let Ok(handle) = FindFirstChangeNotificationW(
                &HSTRING::from(path.as_os_str()),
                false,
                FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE,
            ) {
                dirs.push(handle);
                handles.push(handle);
            }
        }
        let result = if handles.is_empty() {
            WAIT_FAILED
        } else {
            WaitForMultipleObjects(&handles, false, 60_000)
        };
        if !key.is_invalid() {
            let _ = RegCloseKey(key);
        }
        if let Some(ev) = event {
            let _ = CloseHandle(ev);
        }
        for dir in dirs {
            let _ = FindCloseChangeNotification(dir);
        }
        (result != WAIT_FAILED).then_some(result != WAIT_TIMEOUT)
    }
}
