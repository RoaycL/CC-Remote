use super::{release_tag, version};
use hbb_common::{bail, ResultType};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) enum Request {
    Probe,
    Install { version: String, confirmed: bool },
}

#[cfg(windows)]
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) enum Reply {
    Available,
    Rejected,
    Busy,
    ActiveSessions,
    Started,
}

pub(crate) fn validate_request(requested: &str, current: &str) -> ResultType<()> {
    if requested.len() > 38 {
        bail!("Invalid Windows update version");
    }
    release_tag(requested)?;
    if version(requested)? <= version(current)? {
        bail!("The requested Windows update is not newer");
    }
    Ok(())
}

#[derive(Debug)]
pub(crate) struct MsiIdentity {
    pub(crate) name: String,
    upgrade_code: Uuid,
    pub(crate) product_code: Uuid,
    version: (u16, u16, u16, u64),
}

impl MsiIdentity {
    pub(crate) fn parse(
        name: String,
        upgrade_code: &str,
        product_code: &str,
        product_version: &str,
    ) -> ResultType<Self> {
        if name.is_empty() || product_version.contains('+') {
            bail!("Invalid MSI product properties");
        }
        let release_version = match product_version
            .rsplit_once('.')
            .filter(|(base, _)| base.bytes().filter(|&byte| byte == b'.').count() == 2)
        {
            Some((base, build)) => format!("{base}+{build}"),
            None => product_version.to_owned(),
        };
        let version = version(&release_version)?;
        if version.0 > 255 || version.1 > 255 || version.3 > i32::MAX as u64 {
            bail!("MSI product version is out of range");
        }
        Ok(Self {
            name,
            upgrade_code: upgrade_code.parse()?,
            product_code: product_code.parse()?,
            version,
        })
    }

    pub(crate) fn verify_upgrade(&self, installed: &Self, release: &str) -> ResultType<()> {
        if self.name != installed.name
            || self.upgrade_code != installed.upgrade_code
            || self.product_code == installed.product_code
            || self.version <= installed.version
            || self.version != version(release)?
        {
            bail!("MSI identity or version does not match the requested upgrade");
        }
        Ok(())
    }
}

pub(crate) fn safe_quoted_path(path: &str) -> ResultType<&str> {
    if path.is_empty() || path.contains(['\0', '"', '\r', '\n']) {
        bail!("Invalid path for Windows update process");
    }
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_a_newer_release_request_without_paths_or_commands() {
        assert!(matches!(
            serde_json::from_str::<Request>(r#"{"Install":{"version":"1.5.3+12","confirmed":false}}"#),
            Ok(Request::Install { version, confirmed: false }) if validate_request(&version, "1.5.3+2").is_ok()
        ));
        for field in [r#""path":"C:\\update.msi""#, r#""command":"msiexec.exe""#] {
            let request =
                format!(r#"{{"Install":{{"version":"1.5.3+12","confirmed":false,{field}}}}}"#);
            assert!(serde_json::from_str::<Request>(&request).is_err());
        }
        for invalid in ["1.5.3+2", "1.5.2+99", "1.5.3+01", "1.5.4", "../1.5.3+12"] {
            assert!(validate_request(invalid, "1.5.3+2").is_err());
        }
    }

    #[test]
    fn compares_the_full_msi_version_and_product_identity() {
        let family = "{D1111111-2222-3333-4444-555555555555}";
        let old_code = "{A1111111-2222-3333-4444-555555555555}";
        let new_code = "{B1111111-2222-3333-4444-555555555555}";
        let installed =
            MsiIdentity::parse("CC-Remote".into(), family, old_code, "1.5.3.9").unwrap();
        for (name, family, code, version, expected) in [
            ("CC-Remote", family, new_code, "1.5.3.12", true),
            ("CC-Remote", family, new_code, "1.5.3.9", false),
            ("CC-Remote", family, new_code, "1.5.3.8", false),
            ("CC-Remote", family, new_code, "1.5.3", false),
            ("CC-Remote", family, new_code, "1.5.3.13", false),
            ("CC-Remote", old_code, new_code, "1.5.3.12", false),
            ("CC-Remote", family, old_code, "1.5.3.12", false),
            ("Other", family, new_code, "1.5.3.12", false),
        ] {
            let msi = MsiIdentity::parse(name.into(), family, code, version).unwrap();
            assert_eq!(msi.verify_upgrade(&installed, "1.5.3+12").is_ok(), expected);
        }
    }

    #[test]
    fn permits_custom_install_path_characters_without_command_line_delimiters() {
        assert!(safe_quoted_path(r"D:\Apps O'Neil & 中文\CC-Remote.exe").is_ok());
        for path in ["", "C:\\a\" /i b", "x\0y", "x\r\ny"] {
            assert!(safe_quoted_path(path).is_err());
        }
    }
}
