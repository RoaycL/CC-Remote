fn main() {
    #[cfg(windows)]
    {
        use std::io::Write;
        use winres::VersionInfo;

        println!("cargo:rerun-if-env-changed=MYDESK_SETUP_FILENAME");
        println!("cargo:rerun-if-env-changed=CC_REMOTE_VERSION");
        println!("cargo:rerun-if-changed=../../res/icon.ico");
        println!("cargo:rerun-if-changed=../../res/manifest.xml");
        println!("cargo:rerun-if-changed=Cargo.toml");
        let mut res = winres::WindowsResource::new();
        res.set_icon("../../res/icon.ico")
            .set_language(winapi::um::winnt::MAKELANGID(
                winapi::um::winnt::LANG_ENGLISH,
                winapi::um::winnt::SUBLANG_ENGLISH_US,
            ))
            .set_manifest_file("../../res/manifest.xml");
        if let Ok(filename) = std::env::var("MYDESK_SETUP_FILENAME") {
            let release = std::env::var("CC_REMOTE_VERSION").unwrap_or_default();
            let version = release.replace('+', ".");
            let parts: Result<Vec<u32>, _> = version.split('.').map(str::parse).collect();
            let fixed_version = match parts.as_deref() {
                Ok([major, minor, patch, build]) => [major, minor, patch, build]
                    .into_iter()
                    .fold(0, |value, part| (value << 16) | u64::from((*part).min(65535))),
                _ => {
                    eprintln!("Expected a release version in CC_REMOTE_VERSION");
                    std::process::exit(1);
                }
            };
            res.set("OriginalFilename", &filename)
                .set("ProductVersion", &release)
                .set("FileVersion", &version)
                .set_version_info(VersionInfo::PRODUCTVERSION, fixed_version)
                .set_version_info(VersionInfo::FILEVERSION, fixed_version);
        }
        match res.compile() {
            Err(e) => {
                write!(std::io::stderr(), "{}", e).unwrap();
                std::process::exit(1);
            }
            Ok(_) => {}
        }
    }
}
