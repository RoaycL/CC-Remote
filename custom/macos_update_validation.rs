use hbb_common::{anyhow::ensure, libc, ResultType};
use std::{
    ffi::{CStr, CString, OsStr},
    fs::{DirBuilder, File, OpenOptions},
    io::{self, Read},
    os::unix::{
        ffi::OsStrExt,
        fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        io::{AsRawFd, FromRawFd, IntoRawFd},
    },
    path::{Component, Path, PathBuf},
};

type Version = (u16, u16, u16, u64);
const MAX_BYTES: u64 = 2 * 1024 * 1024 * 1024;
const MAX_ENTRIES: usize = 50_000;

pub(super) fn staged_path(path: &str, app: &str) -> ResultType<PathBuf> {
    // /tmp is the system-provided alias for /private/tmp. Open the latter by FD.
    let relative = path
        .strip_prefix("/private/tmp/")
        .or_else(|| path.strip_prefix("/tmp/"))
        .unwrap_or_default();
    let (directory, bundle) = relative.split_once('/').unwrap_or_default();
    ensure!(
        !matches!(directory, "" | "." | "..")
            && bundle == format!("{app}.app")
            && path.len() < libc::PATH_MAX as usize,
        "Expected an app in a private staging directory under /private/tmp"
    );
    Ok(Path::new("/private/tmp").join(directory).join(bundle))
}

pub(super) fn bundle_version(short: &str, build: &str) -> ResultType<Version> {
    crate::updater::cc::version(&format!("{short}+{build}"))
}

pub(super) fn require_newer(installed: Version, candidate: Version) -> ResultType<()> {
    ensure!(
        candidate > installed,
        "Update bundle version must be strictly newer"
    );
    Ok(())
}

pub(super) fn signing_team(display: &str) -> ResultType<Option<&str>> {
    let mut teams = display
        .lines()
        .filter_map(|line| line.strip_prefix("TeamIdentifier="));
    let team = teams.next().unwrap_or_default();
    ensure!(
        teams.next().is_none() && !display.lines().any(|line| line == "Signature=adhoc"),
        "Automatic installation requires a certificate-backed signature"
    );
    // The installed custom signing certificate may have no Apple Team ID.
    // The installer still pins the exact leaf and verifies its designated requirement.
    if team == "not set" && display.lines().any(|line| {
        line.strip_prefix("Authority=").is_some_and(|authority| !authority.trim().is_empty())
    }) {
        return Ok(None);
    }
    ensure!(
        team.len() == 10 && team.bytes().all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit()),
        "Invalid signing Team ID"
    );
    Ok(Some(team))
}

pub(super) fn designated_requirement(display: &str) -> ResultType<&str> {
    let mut requirements = display
        .lines()
        .filter_map(|line| line.strip_prefix("designated => "));
    let requirement = requirements.next().unwrap_or_default().trim();
    ensure!(
        !requirement.is_empty() && requirements.next().is_none(),
        "Missing or ambiguous designated signing requirement"
    );
    Ok(requirement)
}

fn open_at(parent: &File, name: &CStr, flags: i32) -> io::Result<File> {
    let fd = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK | flags,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { File::from_raw_fd(fd) })
}

struct Directory(*mut libc::DIR);

impl Directory {
    fn entries(file: &File) -> io::Result<Self> {
        let fd = file.try_clone()?.into_raw_fd();
        let directory = unsafe { libc::fdopendir(fd) };
        if directory.is_null() {
            let error = io::Error::last_os_error();
            drop(unsafe { File::from_raw_fd(fd) });
            return Err(error);
        }
        Ok(Self(directory))
    }

    fn next(&mut self) -> io::Result<Option<&CStr>> {
        // readdir returns NULL both at EOF and on error.
        unsafe {
            *libc::__error() = 0;
            let entry = libc::readdir(self.0);
            if entry.is_null() {
                return match *libc::__error() {
                    0 => Ok(None),
                    errno => Err(io::Error::from_raw_os_error(errno)),
                };
            }
            Ok(Some(CStr::from_ptr((*entry).d_name.as_ptr())))
        }
    }
}

impl Drop for Directory {
    fn drop(&mut self) {
        unsafe { libc::closedir(self.0) };
    }
}

struct CopyBudget {
    bytes: u64,
    entries: usize,
}

fn read_framework_link(parent: &File, name: &CStr) -> ResultType<PathBuf> {
    let mut target = [0; libc::PATH_MAX as usize];
    let len = unsafe {
        libc::readlinkat(
            parent.as_raw_fd(),
            name.as_ptr(),
            target.as_mut_ptr().cast(),
            target.len(),
        )
    };
    if len < 0 {
        return Err(io::Error::last_os_error().into());
    }
    let len = len as usize;
    ensure!(
        len != 0 && len < target.len(),
        "Invalid framework link length"
    );
    let path = Path::new(OsStr::from_bytes(&target[..len]));
    ensure!(
        path.components()
            .all(|part| matches!(part, Component::Normal(_))),
        "Framework link must have a relative target within its directory"
    );
    Ok(path.to_owned())
}

fn copy_dir(
    source: &File,
    target: &Path,
    uid: u32,
    depth: usize,
    in_framework: bool,
    budget: &mut CopyBudget,
) -> ResultType<()> {
    ensure!(depth <= 32, "Update bundle is nested too deeply");
    DirBuilder::new().mode(0o755).create(target)?;
    std::fs::set_permissions(target, std::fs::Permissions::from_mode(0o755))?;
    let mut dir = Directory::entries(source)?;
    while let Some(name) = dir.next()? {
        if matches!(name.to_bytes(), b"." | b"..") {
            continue;
        }
        ensure!(budget.entries > 0, "Update bundle has too many files");
        budget.entries -= 1;
        let dest = target.join(OsStr::from_bytes(name.to_bytes()));
        let mut stat = std::mem::MaybeUninit::<libc::stat>::uninit();
        if unsafe {
            libc::fstatat(
                source.as_raw_fd(),
                name.as_ptr(),
                stat.as_mut_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            )
        } != 0
        {
            return Err(io::Error::last_os_error().into());
        }
        let stat = unsafe { stat.assume_init() };
        match stat.st_mode & libc::S_IFMT {
            libc::S_IFLNK if in_framework => {
                std::os::unix::fs::symlink(read_framework_link(source, name)?, dest)?;
            }
            libc::S_IFDIR => {
                let child = open_at(source, name, libc::O_DIRECTORY)?;
                ensure!(
                    child.metadata()?.uid() == uid,
                    "Update directory owner changed"
                );
                let framework = in_framework || dest.extension() == Some(OsStr::new("framework"));
                copy_dir(&child, &dest, uid, depth + 1, framework, budget)?;
            }
            libc::S_IFREG => {
                let child = open_at(source, name, 0)?;
                let metadata = child.metadata()?;
                ensure!(
                    metadata.is_file() && metadata.uid() == uid && metadata.nlink() == 1,
                    "Expected a regular, single-link file owned by the console user"
                );
                ensure!(
                    metadata.len() <= budget.bytes,
                    "Update bundle exceeds the size limit"
                );
                let mut new_file = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(dest)?;
                let bytes = io::copy(&mut child.take(metadata.len() + 1), &mut new_file)?;
                ensure!(
                    bytes == metadata.len(),
                    "Update file changed size during copy"
                );
                let mode = if metadata.mode() & 0o111 != 0 {
                    0o755
                } else {
                    0o644
                };
                new_file.set_permissions(std::fs::Permissions::from_mode(mode))?;
                budget.bytes -= bytes;
            }
            _ => hbb_common::bail!("Unsupported entry in update bundle"),
        }
    }
    Ok(())
}

pub(super) fn copy_bundle(source: &Path, target: &Path, uid: u32) -> ResultType<()> {
    let path = source
        .parent()
        .and_then(Path::file_name)
        .ok_or_else(|| hbb_common::anyhow::anyhow!("Missing source directory"))?;
    let tmp = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open("/private/tmp")?;
    let parent = open_at(&tmp, &CString::new(path.as_bytes())?, libc::O_DIRECTORY)?;
    let metadata = parent.metadata()?;
    ensure!(
        metadata.uid() == uid && metadata.mode() & 0o777 == 0o700,
        "Expected a 0700 staging directory owned by the console user"
    );
    let bundle = source
        .file_name()
        .ok_or_else(|| hbb_common::anyhow::anyhow!("Missing bundle name"))?;
    let directory = open_at(
        &parent,
        &CString::new(bundle.as_bytes())?,
        libc::O_DIRECTORY,
    )?;
    ensure!(
        directory.metadata()?.uid() == uid,
        "Update bundle must belong to the console user"
    );
    copy_dir(
        &directory,
        target,
        uid,
        0,
        false,
        &mut CopyBudget {
            bytes: MAX_BYTES,
            entries: MAX_ENTRIES,
        },
    )?;
    super::super::validate_update_tree(target, None)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn copies_plain_bundle_and_never_follows_source_links() -> ResultType<()> {
        let directory = super::super::Stage::new(Path::new("/private/tmp"))?;
        let source = directory.0.join("CC-Remote.app");
        let target = directory.0.join("copy.app");
        fs::create_dir(&source)?;
        fs::write(source.join("file"), b"bundle")?;
        fs::write(source.join("service"), b"executable")?;
        fs::set_permissions(source.join("service"), fs::Permissions::from_mode(0o700))?;
        let path = staged_path(source.to_str().unwrap(), "CC-Remote")?;
        let uid = fs::metadata(&source)?.uid();
        copy_bundle(&path, &target, uid)?;
        assert_eq!(fs::read(target.join("file"))?, b"bundle");
        assert_eq!(fs::metadata(target.join("service"))?.mode() & 0o777, 0o755);
        fs::remove_dir_all(&target)?;
        fs::rename(&source, directory.0.join("original.app"))?;
        std::os::unix::fs::symlink(directory.0.join("original.app"), &source)?;
        assert!(copy_bundle(&path, &target, uid).is_err());
        assert!(staged_path("/tmp/../CC-Remote.app", "CC-Remote").is_err());
        assert!(staged_path("/tmp/stage/Another.app", "CC-Remote").is_err());
        let source = directory.0.join("original.app");
        std::os::unix::fs::symlink("/etc/passwd", source.join("outside"))?;
        assert!(copy_bundle(&source, &target, uid).is_err());
        Ok(())
    }

    #[test]
    fn compares_signed_bundle_build_numbers_numerically() -> ResultType<()> {
        let old = bundle_version("1.5.3", "71")?;
        assert!(require_newer(old, bundle_version("1.5.3", "72")?).is_ok());
        assert!(require_newer(old, bundle_version("1.5.4", "1")?).is_ok());
        assert!(require_newer(old, old).is_err());
        assert!(require_newer(old, bundle_version("1.5.3", "9")?).is_err());
        assert!(bundle_version("1.5.3+72", "71").is_err());
        Ok(())
    }

    #[test]
    fn reads_only_the_designated_requirement_and_rejects_an_ad_hoc_signer() -> ResultType<()> {
        let output = "Executable=/tmp/Test.app/Contents/MacOS/Test\ndesignated => identifier \"test\" and anchor apple generic\nhost => anchor apple\n";
        assert_eq!(
            designated_requirement(output)?,
            "identifier \"test\" and anchor apple generic"
        );
        assert!(designated_requirement("host => anchor apple").is_err());
        assert!(designated_requirement("designated => one\ndesignated => two").is_err());
        assert_eq!(signing_team("TeamIdentifier=AB01234567\n")?, Some("AB01234567"));
        assert_eq!(signing_team("Authority=CC-Test\nTeamIdentifier=not set\n")?, None);
        assert!(signing_team("Signature=adhoc\nTeamIdentifier=not set\n").is_err());
        assert!(signing_team("TeamIdentifier=not set\n").is_err());
        Ok(())
    }
}
