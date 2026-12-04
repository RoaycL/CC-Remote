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
const PROFILE_ENTRIES: &[&str] = &["peers", "data", "mydesk-lan-keys"];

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

#[cfg(windows)]
fn preserve_access_permissions(source: &Path, target: &Path, warn: &mut impl FnMut(String)) {
    if let Err(err) = copy_access_permissions(source, target) {
        warn(format!(
            "Could not copy access permissions from {} to {}: {err}",
            source.display(),
            target.display()
        ));
    }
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

fn copy_optional_entry(
    source: &Path,
    target: &Path,
    staging: &Path,
    warn: &mut impl FnMut(String),
) {
    if let Err(err) = copy_entry(source, target, staging, warn) {
        warn(format!("Could not migrate {}: {err}", source.display()));
    }
}

fn copy_entry(
    source: &Path,
    target: &Path,
    staging: &Path,
    warn: &mut impl FnMut(String),
) -> io::Result<()> {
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
            copy_optional_entry(&entry.path(), &target.join(name), staging, warn);
        }
        if created {
            fs::set_permissions(target, info.permissions())?;
            #[cfg(windows)]
            preserve_access_permissions(source, target, warn);
        }
    } else if info.is_file() && metadata(target)?.is_none() {
        let staging = StagingDir::new(staging)?;
        let staged = staging.0.join("file");
        stage_file(source, &staged, warn)?;
        publish_file(&staged, target)?;
    }
    Ok(())
}

fn stage_file(source: &Path, staged: &Path, _warn: &mut impl FnMut(String)) -> io::Result<()> {
    fs::copy(source, staged)?;
    #[cfg(windows)]
    preserve_access_permissions(source, staged, _warn);
    Ok(())
}

pub(crate) fn migrate(
    old: &Path,
    new: &Path,
    old_name: &str,
    new_name: &str,
    mut warn: impl FnMut(String),
) -> io::Result<()> {
    let new_primary = new.join(format!("{new_name}.toml"));
    let new_identity = metadata(&new_primary);
    if matches!(&new_identity, Ok(Some(_))) {
        return Ok(());
    }
    let old_primary = old.join(format!("{old_name}.toml"));
    let Some(info) = metadata(&old_primary)? else {
        return Ok(());
    };
    new_identity?;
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
    for suffix in CONFIG_SUFFIXES {
        copy_optional_entry(
            &old.join(format!("{old_name}{suffix}")),
            &new.join(format!("{new_name}{suffix}")),
            &staging.0,
            &mut warn,
        );
    }
    for entry in PROFILE_ENTRIES {
        copy_optional_entry(&old.join(entry), &new.join(entry), &staging.0, &mut warn);
    }

    let staged_identity = staging.0.join("identity");
    stage_file(&old_primary, &staged_identity, &mut warn)?;
    let marker = staging.0.join(MARKER);
    if let Err(err) = fs::write(&marker, []).and_then(|()| publish_file(&marker, &new.join(MARKER)))
    {
        warn(format!(
            "Could not publish the configuration migration marker: {err}"
        ));
    }
    // Publish the identity last, so an interrupted migration can resume without touching it.
    publish_file(&staged_identity, &new_primary)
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
        ];
        let runtime_entries = [
            "mydesk-wake-host.lock",
            "mydesk-wake-poll.lock",
            "mydesk-wake-status.json",
        ];
        for entry in entries {
            let path = old.join(entry);
            fs::create_dir_all(path.parent().unwrap())?;
            fs::write(path, entry)?;
        }
        for entry in runtime_entries {
            fs::write(old.join(entry), entry)?;
        }
        #[cfg(windows)]
        let wake_locks = {
            use std::os::windows::fs::OpenOptionsExt;
            runtime_entries[..2]
                .iter()
                .map(|name| {
                    fs::OpenOptions::new()
                        .read(true)
                        .share_mode(0)
                        .open(old.join(name))
                })
                .collect::<io::Result<Vec<_>>>()?
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(old.join("MyDesk.toml"), fs::Permissions::from_mode(0o600))?;
            fs::set_permissions(old.join("peers"), fs::Permissions::from_mode(0o750))?;
        }

        migrate(&old, &new, OLD, NEW, drop)?;

        #[cfg(windows)]
        drop(wake_locks);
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
        for entry in runtime_entries {
            assert!(!new.join(entry).exists());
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
        migrate(&old, &new, OLD, NEW, drop)?;
        assert!(!new.exists());

        fs::create_dir(old.join("MyDesk.toml"))?;
        let err = migrate(&old, &new, OLD, NEW, drop).unwrap_err();
        assert_eq!(err.kind(), ErrorKind::InvalidData);
        assert!(!new.exists());
        fs::remove_dir(old.join("MyDesk.toml"))?;

        fs::write(old.join("MyDesk.toml"), "legacy identity")?;
        fs::create_dir(&new)?;
        fs::write(new.join("CC-Remote_local.toml"), "existing options")?;
        migrate(&old, &new, OLD, NEW, drop)?;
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
        migrate(&old, &new, OLD, NEW, drop)?;
        assert_eq!(
            fs::read_to_string(new.join("CC-Remote.toml"))?,
            "new identity"
        );
        assert!(!new.join("CC-Remote2.toml").exists());
        Ok(())
    }

    #[test]
    fn migrates_identity_and_other_data_when_an_optional_copy_fails() -> io::Result<()> {
        let temp = StagingDir::new(&std::env::temp_dir())?;
        let old = temp.0.join("old");
        let new = temp.0.join("new");
        fs::create_dir_all(old.join("peers"))?;
        fs::create_dir_all(old.join("data"))?;
        fs::create_dir(&new)?;
        fs::write(old.join("MyDesk.toml"), "legacy identity")?;
        fs::write(old.join("peers/device.toml"), "legacy peer")?;
        fs::write(old.join("data/file"), "legacy data")?;
        fs::write(new.join("peers"), "existing file")?;
        let mut warnings = Vec::new();

        migrate(&old, &new, OLD, NEW, |warning| warnings.push(warning))?;

        assert_eq!(
            fs::read_to_string(new.join("CC-Remote.toml"))?,
            "legacy identity"
        );
        assert_eq!(fs::read_to_string(new.join("peers"))?, "existing file");
        assert_eq!(fs::read_to_string(new.join("data/file"))?, "legacy data");
        assert!(warnings.iter().any(|warning| warning.contains("peers")));
        Ok(())
    }

    #[cfg(windows)]
    #[test]
    fn publishes_staged_data_after_an_access_permissions_error() -> io::Result<()> {
        let temp = StagingDir::new(&std::env::temp_dir())?;
        let staged = temp.0.join("staged");
        let target = temp.0.join("CC-Remote.toml");
        fs::write(&staged, "legacy identity")?;
        let mut warnings = Vec::new();

        preserve_access_permissions(&temp.0.join("missing"), &staged, &mut |w| warnings.push(w));
        publish_file(&staged, &target)?;

        assert_eq!(fs::read_to_string(target)?, "legacy identity");
        assert!(warnings
            .iter()
            .any(|warning| warning.contains("access permissions")));
        Ok(())
    }
}
