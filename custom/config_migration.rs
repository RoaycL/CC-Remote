use std::{
    fs,
    io::{self, ErrorKind},
    path::{Path, PathBuf},
};

const MARKER: &str = ".migrated-from-mydesk";
const CONFIG_SUFFIXES: &[&str] = &[
    "2.toml",
    "_local.toml",
    "_default.toml",
    "_lan_peers.toml",
    "_status.toml",
    "_ab",
    "_group",
];
const PROFILE_ENTRIES: &[&str] = &[
    "peers",
    "data",
    "mydesk-lan-keys",
    "mydesk-wake-host.lock",
    "mydesk-wake-poll.lock",
    "mydesk-wake-status.json",
];

fn metadata(path: &Path) -> io::Result<Option<fs::Metadata>> {
    match fs::symlink_metadata(path) {
        Ok(value) => Ok(Some(value)),
        Err(err) if err.kind() == ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err),
    }
}

fn is_link(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
    }
    #[cfg(not(windows))]
    metadata.file_type().is_symlink()
}

fn private_dir() -> fs::DirBuilder {
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        let mut builder = fs::DirBuilder::new();
        builder.mode(0o700);
        builder
    }
    #[cfg(not(unix))]
    fs::DirBuilder::new()
}

#[cfg(windows)]
fn wide_path(path: &Path) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    path.as_os_str().encode_wide().chain(Some(0)).collect()
}

#[cfg(windows)]
fn copy_access_permissions(source: &Path, target: &Path) -> io::Result<()> {
    use windows::{
        core::PCWSTR,
        Win32::Security::{
            GetFileSecurityW, GetSecurityDescriptorControl, SetFileSecurityW,
            DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR,
            SE_DACL_PROTECTED,
        },
    };
    let source = wide_path(source);
    let target = wide_path(target);
    let source = PCWSTR(source.as_ptr());
    let target = PCWSTR(target.as_ptr());
    let mut len = 0;
    unsafe {
        let _ = GetFileSecurityW(source, DACL_SECURITY_INFORMATION.0, None, 0, &mut len);
        if len == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut buffer = vec![0usize; (len as usize).div_ceil(std::mem::size_of::<usize>())];
        let descriptor = PSECURITY_DESCRIPTOR(buffer.as_mut_ptr().cast());
        if !GetFileSecurityW(
            source,
            DACL_SECURITY_INFORMATION.0,
            Some(descriptor),
            len,
            &mut len,
        )
        .as_bool()
        {
            return Err(io::Error::last_os_error());
        }
        let mut control = 0;
        let mut revision = 0;
        GetSecurityDescriptorControl(descriptor, &mut control, &mut revision)
            .map_err(|err| io::Error::new(ErrorKind::Other, err))?;
        let mut info = DACL_SECURITY_INFORMATION;
        if control & SE_DACL_PROTECTED.0 != 0 {
            info |= PROTECTED_DACL_SECURITY_INFORMATION;
        }
        if !SetFileSecurityW(target, info, descriptor).as_bool() {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

fn publish_file(file: &Path, target: &Path) -> io::Result<()> {
    #[cfg(not(windows))]
    let result = fs::hard_link(file, target).and_then(|()| fs::remove_file(file));
    #[cfg(windows)]
    let result = {
        use windows::{
            core::PCWSTR,
            Win32::Storage::FileSystem::{MoveFileExW, MOVE_FILE_FLAGS},
        };
        let file = wide_path(file);
        let target = wide_path(target);
        unsafe {
            MoveFileExW(
                PCWSTR(file.as_ptr()),
                PCWSTR(target.as_ptr()),
                MOVE_FILE_FLAGS(0),
            )
        }
        .map_err(|err| io::Error::from_raw_os_error(err.code().0 & 0xffff))
    };
    // Both operations publish a complete file without overwriting a concurrent copy.
    match result {
        Err(err) if err.kind() == ErrorKind::AlreadyExists => {
            #[cfg(windows)]
            {
                let mut permissions = fs::metadata(file)?.permissions();
                if permissions.readonly() {
                    permissions.set_readonly(false);
                    fs::set_permissions(file, permissions)?;
                }
            }
            fs::remove_file(file)
        }
        result => result,
    }
}

struct StagingDir(PathBuf);

impl StagingDir {
    fn new(parent: &Path) -> io::Result<Self> {
        for attempt in 0..100 {
            let path = parent.join(format!(".migration-{}-{attempt}", std::process::id()));
            match private_dir().create(&path) {
                Ok(()) => return Ok(Self(path)),
                Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
                Err(err) => return Err(err),
            }
        }
        Err(io::Error::new(
            ErrorKind::AlreadyExists,
            "migration staging directory",
        ))
    }
}

impl Drop for StagingDir {
    fn drop(&mut self) {
        if let Err(err) = fs::remove_dir_all(&self.0) {
            eprintln!("Could not remove the configuration migration staging directory: {err}");
        }
    }
}

fn ensure_dir(path: &Path) -> io::Result<bool> {
    match private_dir().create(path) {
        Ok(()) => Ok(true),
        Err(err) if err.kind() == ErrorKind::AlreadyExists => {
            if metadata(path)?.is_some_and(|value| value.is_dir() && !is_link(&value)) {
                Ok(false)
            } else {
                Err(err)
            }
        }
        Err(err) => Err(err),
    }
}

fn copy_entry(source: &Path, target: &Path, staged: &Path) -> io::Result<()> {
    let Some(info) = metadata(source)? else {
        return Ok(());
    };
    if is_link(&info) {
        return Ok(());
    }
    if info.is_dir() {
        let created = ensure_dir(target)?;
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            let name = entry.file_name();
            copy_entry(&entry.path(), &target.join(name), staged)?;
        }
        if created {
            fs::set_permissions(target, info.permissions())?;
            #[cfg(windows)]
            copy_access_permissions(source, target)?;
        }
    } else if info.is_file() && metadata(target)?.is_none() {
        copy_file(source, staged, target)?;
    }
    Ok(())
}

fn copy_file(source: &Path, staged: &Path, target: &Path) -> io::Result<()> {
    stage_file(source, staged)?;
    publish_file(staged, target)
}

fn stage_file(source: &Path, staged: &Path) -> io::Result<()> {
    fs::copy(source, staged)?;
    #[cfg(windows)]
    copy_access_permissions(source, staged)?;
    Ok(())
}

pub(crate) fn migrate(old: &Path, new: &Path, old_name: &str, new_name: &str) -> io::Result<()> {
    let new_primary = new.join(format!("{new_name}.toml"));
    if metadata(&new_primary)?.is_some() {
        return Ok(());
    }
    let old_primary = old.join(format!("{old_name}.toml"));
    let Some(info) = metadata(&old_primary)? else {
        return Ok(());
    };
    if !info.is_file() || is_link(&info) {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            "legacy identity is not a regular file",
        ));
    }

    if let Some(parent) = new.parent() {
        private_dir().recursive(true).create(parent)?;
    }
    ensure_dir(new)?;
    let staging = StagingDir::new(new)?;
    let staged_file = staging.0.join("file");
    for suffix in CONFIG_SUFFIXES {
        copy_entry(
            &old.join(format!("{old_name}{suffix}")),
            &new.join(format!("{new_name}{suffix}")),
            &staged_file,
        )?;
    }
    for entry in PROFILE_ENTRIES {
        copy_entry(&old.join(entry), &new.join(entry), &staged_file)?;
    }

    // Publish the identity last, so an interrupted migration can resume without touching it.
    stage_file(&old_primary, &staged_file)?;
    let marker = staging.0.join(MARKER);
    fs::write(&marker, [])?;
    publish_file(&marker, &new.join(MARKER))?;
    publish_file(&staged_file, &new_primary)
}

#[cfg(test)]
mod tests {
    use super::*;

    const OLD: &str = "MyDesk";
    const NEW: &str = "CC-Remote";

    #[test]
    fn copies_the_profile_and_keeps_the_legacy_files() -> io::Result<()> {
        let temp = StagingDir::new(&std::env::temp_dir())?;
        let old = temp.0.join("old");
        let new = temp.0.join("new");
        fs::create_dir(&old)?;
        let suffixes = [
            ".toml",
            "2.toml",
            "_local.toml",
            "_default.toml",
            "_lan_peers.toml",
            "_status.toml",
            "_ab",
            "_group",
        ];
        for suffix in suffixes {
            fs::write(old.join(format!("{OLD}{suffix}")), suffix)?;
        }
        let entries = [
            "peers/device.toml",
            "data/nested/file",
            "mydesk-lan-keys/key",
            "mydesk-wake-status.json",
            "mydesk-wake-host.lock",
            "mydesk-wake-poll.lock",
        ];
        for entry in entries {
            let path = old.join(entry);
            fs::create_dir_all(path.parent().unwrap())?;
            fs::write(path, entry)?;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(old.join("MyDesk.toml"), fs::Permissions::from_mode(0o600))?;
            fs::set_permissions(old.join("peers"), fs::Permissions::from_mode(0o750))?;
        }

        migrate(&old, &new, OLD, NEW)?;

        for suffix in suffixes {
            assert_eq!(
                fs::read_to_string(new.join(format!("{NEW}{suffix}")))?,
                suffix
            );
            assert_eq!(
                fs::read_to_string(old.join(format!("{OLD}{suffix}")))?,
                suffix
            );
        }
        for entry in entries {
            assert_eq!(fs::read_to_string(new.join(entry))?, entry);
            assert_eq!(fs::read_to_string(old.join(entry))?, entry);
        }
        assert!(new.join(MARKER).is_file());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(new.join("CC-Remote.toml"))?
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );
            assert_eq!(
                fs::metadata(new.join("peers"))?.permissions().mode() & 0o777,
                0o750
            );
        }
        Ok(())
    }

    #[test]
    fn preserves_existing_data_and_requires_a_legacy_identity() -> io::Result<()> {
        let temp = StagingDir::new(&std::env::temp_dir())?;
        let old = temp.0.join("old");
        let new = temp.0.join("new");
        fs::create_dir(&old)?;
        fs::write(old.join("MyDesk_local.toml"), "legacy options")?;
        migrate(&old, &new, OLD, NEW)?;
        assert!(!new.exists());

        fs::write(old.join("MyDesk.toml"), "legacy identity")?;
        fs::create_dir(&new)?;
        fs::write(new.join("CC-Remote_local.toml"), "existing options")?;
        migrate(&old, &new, OLD, NEW)?;
        assert_eq!(
            fs::read_to_string(new.join("CC-Remote.toml"))?,
            "legacy identity"
        );
        assert_eq!(
            fs::read_to_string(new.join("CC-Remote_local.toml"))?,
            "existing options"
        );

        fs::write(new.join("CC-Remote.toml"), "new identity")?;
        fs::write(old.join("MyDesk2.toml"), "late legacy settings")?;
        migrate(&old, &new, OLD, NEW)?;
        assert_eq!(
            fs::read_to_string(new.join("CC-Remote.toml"))?,
            "new identity"
        );
        assert!(!new.join("CC-Remote2.toml").exists());
        Ok(())
    }
}
