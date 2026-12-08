// Hardware details shown in 设备信息 on every device of the account
// (显卡 / 网卡 / 主板 / 型号). Collected once per process; the Dart side
// publishes them to /api/mydesk/device-info.
use std::sync::OnceLock;

static SPECS: OnceLock<String> = OnceLock::new();

pub fn json() -> String {
    SPECS.get_or_init(collect).clone()
}

fn collect() -> String {
    let mut out = serde_json::Map::new();
    let mut put = |key: &str, value: Option<String>| {
        if let Some(value) = value.map(|v| v.trim().to_owned()).filter(|v| !v.is_empty()) {
            out.insert(key.to_owned(), value.chars().take(256).collect::<String>().into());
        }
    };
    put("gpu", gpu());
    put("nic", nic());
    put("board", board());
    put("model", model());
    serde_json::Value::Object(out).to_string()
}

fn nic() -> Option<String> {
    let mac = hbb_common::mac_address::get_mac_address().ok()??;
    Some(mac.to_string().to_uppercase())
}

fn join_unique(items: impl IntoIterator<Item = String>) -> Option<String> {
    let mut seen: Vec<String> = Vec::new();
    for item in items {
        let item = item.trim().to_owned();
        if !item.is_empty() && !seen.contains(&item) {
            seen.push(item);
        }
    }
    (!seen.is_empty()).then(|| seen.join(" | "))
}

#[cfg(windows)]
fn gpu() -> Option<String> {
    use winapi::um::wingdi::{DISPLAY_DEVICEW, DISPLAY_DEVICE_MIRRORING_DRIVER};
    use winapi::um::winuser::EnumDisplayDevicesW;
    let mut names = Vec::new();
    for index in 0..32 {
        let mut device: DISPLAY_DEVICEW = unsafe { std::mem::zeroed() };
        device.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as u32;
        if unsafe { EnumDisplayDevicesW(std::ptr::null(), index, &mut device, 0) } == 0 {
            break;
        }
        if device.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER != 0 {
            continue;
        }
        let name = &device.DeviceString;
        let len = name.iter().position(|&c| c == 0).unwrap_or(name.len());
        names.push(String::from_utf16_lossy(&name[..len]));
    }
    join_unique(names)
}

#[cfg(windows)]
fn bios_value(name: &str) -> Option<String> {
    use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};
    let value: String = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey(r"HARDWARE\DESCRIPTION\System\BIOS")
        .ok()?
        .get_value(name)
        .ok()?;
    let value = value.trim().to_owned();
    let placeholder = value.is_empty()
        || value.eq_ignore_ascii_case("To be filled by O.E.M.")
        || value.eq_ignore_ascii_case("Default string")
        || value.eq_ignore_ascii_case("System Product Name");
    (!placeholder).then_some(value)
}

#[cfg(windows)]
fn board() -> Option<String> {
    join_words(bios_value("BaseBoardManufacturer"), bios_value("BaseBoardProduct"))
}

#[cfg(windows)]
fn model() -> Option<String> {
    join_words(bios_value("SystemManufacturer"), bios_value("SystemProductName"))
}

#[cfg(not(target_os = "macos"))]
fn join_words(first: Option<String>, second: Option<String>) -> Option<String> {
    match (first, second) {
        (Some(a), Some(b)) if b.starts_with(&a) => Some(b),
        (Some(a), Some(b)) => Some(format!("{a} {b}")),
        (a, b) => a.or(b),
    }
}

#[cfg(target_os = "macos")]
fn command(program: &str, args: &[&str]) -> Option<String> {
    let output = std::process::Command::new(program).args(args).output().ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

#[cfg(target_os = "macos")]
fn gpu() -> Option<String> {
    let raw = command("/usr/sbin/system_profiler", &["SPDisplaysDataType", "-json"])?;
    let value: serde_json::Value = serde_json::from_str(&raw).ok()?;
    let items = value.get("SPDisplaysDataType")?.as_array()?;
    join_unique(items.iter().filter_map(|item| {
        item.get("sppci_model")
            .or_else(|| item.get("_name"))
            .and_then(|v| v.as_str())
            .map(str::to_owned)
    }))
}

#[cfg(target_os = "macos")]
fn board() -> Option<String> {
    None
}

#[cfg(target_os = "macos")]
fn model() -> Option<String> {
    command("/usr/sbin/sysctl", &["-n", "hw.model"])
}

#[cfg(target_os = "linux")]
fn dmi(name: &str) -> Option<String> {
    let value = std::fs::read_to_string(format!("/sys/class/dmi/id/{name}")).ok()?;
    let value = value.trim().to_owned();
    (!value.is_empty() && !value.eq_ignore_ascii_case("To be filled by O.E.M.")).then_some(value)
}

#[cfg(target_os = "linux")]
fn gpu() -> Option<String> {
    None
}

#[cfg(target_os = "linux")]
fn board() -> Option<String> {
    join_words(dmi("board_vendor"), dmi("board_name"))
}

#[cfg(target_os = "linux")]
fn model() -> Option<String> {
    join_words(dmi("sys_vendor"), dmi("product_name"))
}
