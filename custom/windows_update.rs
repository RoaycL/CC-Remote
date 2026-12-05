use super::{
    super::installer_shell::get_system_executable, path_for_cmd_environment,
    verified_msi_install_commands, InstallCommands, ProtectedInstallFile,
};
use hbb_common::{anyhow::anyhow, bail, ResultType};
use std::{
    io::{BufRead, BufReader},
    os::windows::process::CommandExt,
    path::Path,
    process::{Command, Stdio},
};
use winapi::um::winbase::CREATE_NO_WINDOW;

const POWERSHELL: &str = r"WindowsPowerShell\v1.0\powershell.exe";

const WATCH_INSTALL: &str = r#"
$ErrorActionPreference = 'Stop'
$old = Get-Process -Id ([int]$env:CC_UPDATE_PID)
$null = $old.Handle
$security = [System.Security.AccessControl.EventWaitHandleSecurity]::new()
$sid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-11')
$rights = [System.Security.AccessControl.EventWaitHandleRights]'Modify, Synchronize'
$security.AddAccessRule([System.Security.AccessControl.EventWaitHandleAccessRule]::new($sid, $rights, 'Allow'))
$events = @{}
foreach ($suffix in @('check', 'allow', 'deny', 'done-ok', 'done-fail')) {
    $created = $false
    $events[$suffix] = [System.Threading.EventWaitHandle]::new(
        $false, 'ManualReset', "$env:CC_UPDATE_EVENT-$suffix", [ref]$created, $security)
    if (!$created) { exit 1 }
}
[Console]::WriteLine('ready')
$finished = [System.Threading.WaitHandle[]]@($events['done-ok'], $events['done-fail'])
$index = [System.Threading.WaitHandle]::WaitAny(
    [System.Threading.WaitHandle[]](@($events.check) + $finished), 1200000)
if ($index -eq 0) {
    try {
        $check = Start-Process -FilePath $env:CC_UPDATE_EXE -ArgumentList '--cc-update-idle' -PassThru
        $null = $check.Handle
        $idle = $check.WaitForExit(10000) -and $check.ExitCode -eq 0
    } catch {
        $idle = $false
    }
    if ($idle) { [void]$events.allow.Set() } else { [void]$events.deny.Set() }
    $index = [System.Threading.WaitHandle]::WaitAny($finished, 1200000)
} else {
    $index -= 1
}
if ($index -notin 0, 1) { exit 1 }
if (!$old.WaitForExit(15000)) { exit 1 }
if ($index -eq 0) {
    Remove-Item -LiteralPath $env:CC_UPDATE_FILE -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $env:CC_UPDATE_DIRECTORY -ErrorAction SilentlyContinue
}
Start-Process -FilePath $env:CC_UPDATE_EXE
exit $index
"#;

pub(in crate::platform::windows) fn encoded(script: &str) -> String {
    use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};
    let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    STANDARD.encode(bytes)
}

pub(in crate::platform::windows) fn install(
    msi: &str,
    digest: &str,
    confirmed: bool,
) -> ResultType<()> {
    let power_shell = get_system_executable(POWERSHELL)?;
    let exe = std::env::current_exe()?;
    let msi = Path::new(msi);
    let cache_dir = msi
        .parent()
        .ok_or_else(|| anyhow!("Missing update directory"))?;
    let keep_service = super::super::is_installed_daemon();
    let event = format!(r"Local\MyDesk-Update-{}", uuid::Uuid::new_v4());
    let protected = ProtectedInstallFile::copy_verified(msi, digest)?;
    let script = verified_msi_install_commands(
        protected.path(),
        true,
        if keep_service {
            " CC_KEEP_SERVICE=1"
        } else {
            ""
        },
    )?;

    let shell = path_for_cmd_environment(&power_shell)?;
    let powershell = |script: &str| {
        format!(
            "\"{shell}\" -NoLogo -NoProfile -NonInteractive -EncodedCommand {}",
            encoded(script)
        )
    };
    let open = |suffix| {
        format!(
        "[System.Threading.EventWaitHandle]::OpenExisting('{event}-{suffix}', 'Modify, Synchronize')"
    )
    };
    let preflight = if confirmed {
        String::new()
    } else {
        let check = powershell(&format!(
            "$ErrorActionPreference='Stop'; $check={}; $allow={}; $deny={}; \
             [void]$check.Set(); if ([System.Threading.WaitHandle]::WaitAny(\
             [System.Threading.WaitHandle[]]@($allow,$deny),15000) -ne 0) {{exit 1}}",
            open("check"),
            open("allow"),
            open("deny")
        ));
        format!("{check} || exit /b 1\r\n")
    };
    // The verified installer script exits with msiexec's result. Run it in a
    // subroutine so the original user's watcher is notified after MSI returns.
    let done = |suffix| {
        powershell(&format!(
            "$ErrorActionPreference='Stop'; [void]({}).Set()",
            open(suffix)
        ))
    };
    let service_check = if keep_service {
        let service = crate::get_app_name().replace('\'', "''");
        let exe = exe
            .to_str()
            .ok_or_else(|| anyhow!("Invalid installed app path"))?;
        let binary = format!(r#""{}" --service"#, exe.replace('\'', "''"));
        let check = powershell(&format!(
            r#"
$ErrorActionPreference = 'Stop'
$name = '{service}'
if (!(Test-Path -LiteralPath '{exe}' -PathType Leaf)) {{ exit 1 }}
for ($attempt = 0; $attempt -lt 30; $attempt++) {{
    $svc = $null
    try {{
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (!$svc) {{
            $svc = New-Service -Name $name -BinaryPathName '{binary}' -DisplayName "$name Service" -StartupType Automatic
        }}
        if ($svc.Status -eq 'Stopped') {{ Start-Service -InputObject $svc }}
        if ($svc.Status -eq 'Running') {{ exit 0 }}
    }} catch {{
        $failure = $_
    }} finally {{
        if ($svc) {{ $svc.Dispose() }}
    }}
    Start-Sleep -Seconds 1
}}
if ($failure) {{ [Console]::Error.WriteLine($failure.ToString()) }}
exit 1
"#,
            exe = exe.replace('\'', "''"),
        ));
        format!("{check} || set \"CC_MSI_RESULT=1\"\r\n")
    } else {
        String::new()
    };
    let done_ok = done("done-ok");
    let done_fail = done("done-fail");
    let script = format!(
        "{preflight}call :cc_install\r\nset \"CC_MSI_RESULT=%ERRORLEVEL%\"\r\n\
         {service_check}if not \"%CC_MSI_RESULT%\"==\"0\" goto :cc_failed\r\n\
         {done_ok} || exit /b 1\r\nexit /b 0\r\n:cc_failed\r\n\
         {done_fail}\r\nexit /b %CC_MSI_RESULT%\r\n:cc_install\r\n{script}"
    );

    let mut watcher = Command::new(power_shell)
        .args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-EncodedCommand",
        ])
        .arg(encoded(WATCH_INSTALL))
        .env("CC_UPDATE_EVENT", event)
        .env("CC_UPDATE_EXE", exe)
        .env("CC_UPDATE_PID", std::process::id().to_string())
        .env("CC_UPDATE_FILE", msi)
        .env("CC_UPDATE_DIRECTORY", cache_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()?;
    let stdout = watcher
        .stdout
        .take()
        .ok_or_else(|| anyhow!("Missing restart helper output"))?;
    let mut ready = String::new();
    BufReader::new(stdout).read_line(&mut ready)?;
    if ready.trim() != "ready" {
        bail!("Unable to start the restart helper");
    }

    let result = super::run_cmds(
        InstallCommands {
            script,
            files: vec![protected],
        },
        false,
        "update-msi",
    );
    if result.is_err() {
        // If UAC was cancelled or preflight failed, the GUI is still alive.
        // Keep the verified download so it can be retried.
        if let Err(err) = watcher.kill() {
            hbb_common::log::debug!("Update restart helper already exited: {err}");
        }
    }
    result?;
    super::super::quit_gui();
    Ok(())
}
