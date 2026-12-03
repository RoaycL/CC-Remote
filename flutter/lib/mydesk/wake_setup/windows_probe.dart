import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'command_runner.dart';
import 'wake_check.dart';
import '../i18n/i18n.dart';

const Duration windowsProbeTimeout = Duration(seconds: 15);
const Duration windowsFixTimeout = Duration(seconds: 120);

List<String> get windowsManualSteps => <String>[
      tr('进入主板 BIOS/UEFI，开启 Wake-on-LAN（或「PCIe 设备唤醒 / Resume by PCI-E Device」）。'),
      tr('在 BIOS/UEFI 电源设置中关闭 ErP / EuP Ready 深度节能（否则关机后网卡可能彻底断电）。'),
      tr('请使用网线连接路由器或交换机（绝大多数主板不支持关机状态下的 Wi-Fi 唤醒）。'),
      tr('确保同一局域网内有一台保持开机的唤醒代理设备用于转发魔术包。'),
    ];

// Single-line, double-quote-free PowerShell script to avoid Windows argv quoting
// issues. Runs powercfg before switching Console.OutputEncoding to UTF-8 so
// localized OEM output from powercfg decodes cleanly before JSON serialization.
const String windowsProbeScript =
    r"$ErrorActionPreference = 'SilentlyContinue'; "
    r"$armedRaw = & powercfg /devicequery wake_armed 2>$null; "
    r"$armedOk = ($LASTEXITCODE -eq 0); "
    r"$armed = @($armedRaw | ForEach-Object { [string]$_ } | Where-Object { $_.Trim().Length -gt 0 }); "
    r"$progRaw = & powercfg /devicequery wake_programmable 2>$null; "
    r"$progOk = ($LASTEXITCODE -eq 0); "
    r"$prog = @($progRaw | ForEach-Object { [string]$_ } | Where-Object { $_.Trim().Length -gt 0 }); "
    r"$adapters = @(Get-NetAdapter -Physical | ForEach-Object { "
    r"[PSCustomObject]@{ "
    r"Name = [string]$_.Name; "
    r"InterfaceDescription = [string]$_.InterfaceDescription; "
    r"Status = [string]$_.Status; "
    r"PhysicalMediaType = [string]$_.PhysicalMediaType; "
    r"Virtual = [bool]$_.Virtual; "
    r"HardwareInterface = [bool]$_.HardwareInterface; "
    r"MacAddress = [string]$_.MacAddress; "
    r"LinkSpeed = [string]$_.LinkSpeed } }); "
    r"$pm = @(Get-NetAdapterPowerManagement | ForEach-Object { "
    r"[PSCustomObject]@{ "
    r"Name = [string]$_.Name; "
    r"InterfaceDescription = [string]$_.InterfaceDescription; "
    r"WakeOnMagicPacket = [string]$_.WakeOnMagicPacket; "
    r"AllowComputerToTurnOffDevice = [string]$_.AllowComputerToTurnOffDevice; "
    r"DeviceSleepOnDisconnect = [string]$_.DeviceSleepOnDisconnect } }); "
    r"$reg = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -ErrorAction SilentlyContinue; "
    r"$hiberboot = if ($null -ne $reg -and $null -ne $reg.HiberbootEnabled) { [int]$reg.HiberbootEnabled } else { $null }; "
    r"[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; "
    r"[PSCustomObject]@{ "
    r"Adapters = $adapters; "
    r"PowerManagement = $pm; "
    r"WakeArmed = $armed; "
    r"WakeArmedOk = $armedOk; "
    r"WakeProgrammable = $prog; "
    r"WakeProgrammableOk = $progOk; "
    r"HiberbootEnabled = $hiberboot "
    r"} | ConvertTo-Json -Depth 4 -Compress";

// Static elevated script encoded with UTF-16LE Base64 for -EncodedCommand.
// Only touches physical 802.3 wired adapters and HiberbootEnabled; never touches
// Wi-Fi-only settings and never reboots.
const String windowsFixInnerScript = r'''
$failed = $false
$wired = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object {
  (-not $_.Virtual) -and $_.HardwareInterface -and ($_.PhysicalMediaType -match '\b802\.3\b')
})
$upWired = @($wired | Where-Object { $_.Status -eq 'Up' })
$targets = if ($upWired.Count -gt 0) { $upWired } else { $wired }
$armedRaw = & powercfg /devicequery wake_armed 2>$null
$armed = @($armedRaw | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_.Length -gt 0 })
$progRaw = & powercfg /devicequery wake_programmable 2>$null
$progOk = ($LASTEXITCODE -eq 0)
$prog = @($progRaw | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_.Length -gt 0 })
foreach ($nic in $targets) {
  $enabledTurnOff = $false
  $pm = Get-NetAdapterPowerManagement -Name $nic.Name -ErrorAction SilentlyContinue
  if ($null -ne $pm) {
    if ([string]$pm.AllowComputerToTurnOffDevice -eq 'Disabled') {
      try {
        $pm.AllowComputerToTurnOffDevice = 'Enabled'
        $pm | Set-NetAdapterPowerManagement -ErrorAction Stop
        $enabledTurnOff = $true
      } catch {
        $failed = $true
      }
    }
    if ([string]$pm.WakeOnMagicPacket -eq 'Disabled') {
      try {
        Set-NetAdapterPowerManagement -Name $nic.Name -WakeOnMagicPacket Enabled -ErrorAction Stop
      } catch {
        $failed = $true
      }
    }
  }
  $desc = ([string]$nic.InterfaceDescription).Trim()
  $descLower = $desc.ToLowerInvariant()
  if ($desc.Length -gt 0 -and -not ($armed -contains $descLower)) {
    if ((-not $progOk) -or ($prog -contains $descLower) -or $enabledTurnOff) {
      & powercfg /deviceenablewake $desc 2>$null
      if ($LASTEXITCODE -ne 0) {
        $failed = $true
      }
    }
  }
}
$regPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
try {
  $cur = Get-ItemProperty -Path $regPath -Name 'HiberbootEnabled' -ErrorAction SilentlyContinue
  if ($null -ne $cur -and $null -ne $cur.HiberbootEnabled -and [int]$cur.HiberbootEnabled -ne 0) {
    Set-ItemProperty -Path $regPath -Name 'HiberbootEnabled' -Value 0 -Type DWord -ErrorAction Stop
  }
} catch {
  $failed = $true
}
if ($failed) { exit 1 } else { exit 0 }
''';

String encodePowerShellUtf16LeBase64(String script) {
  final units = script.codeUnits;
  final bytes = Uint8List(units.length * 2);
  for (var i = 0; i < units.length; i++) {
    final unit = units[i];
    bytes[i * 2] = unit & 0xFF;
    bytes[i * 2 + 1] = (unit >> 8) & 0xFF;
  }
  return base64Encode(bytes);
}

List<String> buildWindowsProbeArgs() => <String>[
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      windowsProbeScript,
    ];

List<String> buildWindowsFixArgs() {
  final encoded = encodePowerShellUtf16LeBase64(windowsFixInnerScript);
  final command =
      "\$p = Start-Process -FilePath 'powershell.exe' -ArgumentList "
      "@('-NoProfile','-NonInteractive','-WindowStyle','Hidden','-EncodedCommand','$encoded') "
      '-Verb RunAs -Wait -PassThru; exit \$p.ExitCode';
  return <String>[
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    command,
  ];
}

final RegExp _wired8023Pattern = RegExp(r'\b802\.3\b', caseSensitive: false);

@immutable
class MdWindowsAdapter {
  const MdWindowsAdapter({
    required this.name,
    required this.interfaceDescription,
    required this.status,
    required this.physicalMediaType,
    this.virtual = false,
    this.hardwareInterface = true,
    this.macAddress = '',
    this.linkSpeed = '',
  });

  final String name;
  final String interfaceDescription;
  final String status;
  final String physicalMediaType;
  final bool virtual;
  final bool hardwareInterface;
  final String macAddress;
  final String linkSpeed;

  bool get isUp => status.trim().toLowerCase() == 'up';

  bool get isPhysicalWired =>
      !virtual &&
      hardwareInterface &&
      _wired8023Pattern.hasMatch(physicalMediaType);

  String get displayLabel {
    final trimmedName = name.trim();
    final trimmedDesc = interfaceDescription.trim();
    if (trimmedName.isNotEmpty && trimmedDesc.isNotEmpty) {
      return '$trimmedName（$trimmedDesc）';
    }
    return trimmedName.isNotEmpty ? trimmedName : trimmedDesc;
  }
}

@immutable
class MdWindowsPowerManagement {
  const MdWindowsPowerManagement({
    required this.name,
    required this.interfaceDescription,
    required this.wakeOnMagicPacket,
    this.allowComputerToTurnOffDevice = '',
    this.deviceSleepOnDisconnect = '',
  });

  final String name;
  final String interfaceDescription;
  final String wakeOnMagicPacket;
  final String allowComputerToTurnOffDevice;
  final String deviceSleepOnDisconnect;

  String get normalizedWakeOnMagicPacket =>
      wakeOnMagicPacket.trim().toLowerCase();

  String get normalizedAllowTurnOff =>
      allowComputerToTurnOffDevice.trim().toLowerCase();
}

@immutable
class MdWindowsProbeData {
  const MdWindowsProbeData({
    required this.adapters,
    required this.powerManagement,
    required this.wakeArmed,
    required this.wakeArmedOk,
    required this.wakeProgrammable,
    required this.wakeProgrammableOk,
    required this.hiberbootEnabled,
  });

  final List<MdWindowsAdapter> adapters;
  final List<MdWindowsPowerManagement> powerManagement;
  final List<String> wakeArmed;
  final bool wakeArmedOk;
  final List<String> wakeProgrammable;
  final bool wakeProgrammableOk;
  final int? hiberbootEnabled;
}

final Set<String> _powerCfgEmptySentinels = <String>{'none', '无'};

List<String> parsePowerCfgDeviceList(String rawText) {
  final devices = <String>[];
  for (final rawLine in const LineSplitter().convert(rawText)) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (_powerCfgEmptySentinels.contains(line.toLowerCase())) continue;
    devices.add(line);
  }
  return devices;
}

List<Map<String, dynamic>> _coerceMapList(Object? value) {
  if (value is List) {
    return value
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();
  }
  if (value is Map) {
    return <Map<String, dynamic>>[Map<String, dynamic>.from(value)];
  }
  return const <Map<String, dynamic>>[];
}

List<String> _coerceDeviceStringList(Object? value) {
  final result = <String>[];
  if (value is List) {
    for (final item in value) {
      if (item == null) continue;
      final line = item.toString().trim();
      if (line.isEmpty ||
          _powerCfgEmptySentinels.contains(line.toLowerCase())) {
        continue;
      }
      result.add(line);
    }
  } else if (value is String) {
    result.addAll(parsePowerCfgDeviceList(value));
  }
  return result;
}

bool _coerceBool(Object? value, {required bool fallback}) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final lower = value.trim().toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0') return false;
  }
  return fallback;
}

int? _coerceInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

String _coerceString(Object? value) => value == null ? '' : value.toString();

MdWindowsProbeData? parseWindowsProbeJson(String rawJson) {
  var cleaned = rawJson.trim();
  if (cleaned.startsWith('\uFEFF')) {
    cleaned = cleaned.substring(1).trim();
  }
  if (cleaned.isEmpty) return null;

  Object? decoded;
  try {
    decoded = jsonDecode(cleaned);
  } on FormatException {
    // PowerShell may occasionally emit non-JSON diagnostic lines before JSON.
    final start = cleaned.indexOf('{');
    final end = cleaned.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    try {
      decoded = jsonDecode(cleaned.substring(start, end + 1));
    } on FormatException {
      return null;
    }
  }

  if (decoded is! Map) return null;
  final map = Map<String, dynamic>.from(decoded);

  final adapters = _coerceMapList(map['Adapters'])
      .map(
        (m) => MdWindowsAdapter(
          name: _coerceString(m['Name']),
          interfaceDescription: _coerceString(m['InterfaceDescription']),
          status: _coerceString(m['Status']),
          physicalMediaType: _coerceString(m['PhysicalMediaType']),
          virtual: _coerceBool(m['Virtual'], fallback: false),
          hardwareInterface:
              _coerceBool(m['HardwareInterface'], fallback: true),
          macAddress: _coerceString(m['MacAddress']),
          linkSpeed: _coerceString(m['LinkSpeed']),
        ),
      )
      .toList();

  final pm = _coerceMapList(map['PowerManagement'])
      .map(
        (m) => MdWindowsPowerManagement(
          name: _coerceString(m['Name']),
          interfaceDescription: _coerceString(m['InterfaceDescription']),
          wakeOnMagicPacket: _coerceString(m['WakeOnMagicPacket']),
          allowComputerToTurnOffDevice:
              _coerceString(m['AllowComputerToTurnOffDevice']),
          deviceSleepOnDisconnect: _coerceString(m['DeviceSleepOnDisconnect']),
        ),
      )
      .toList();

  return MdWindowsProbeData(
    adapters: adapters,
    powerManagement: pm,
    wakeArmed: _coerceDeviceStringList(map['WakeArmed']),
    wakeArmedOk:
        _coerceBool(map['WakeArmedOk'], fallback: map.containsKey('WakeArmed')),
    wakeProgrammable: _coerceDeviceStringList(map['WakeProgrammable']),
    wakeProgrammableOk: _coerceBool(
      map['WakeProgrammableOk'],
      fallback: map.containsKey('WakeProgrammable'),
    ),
    hiberbootEnabled: _coerceInt(map['HiberbootEnabled']),
  );
}

MdWindowsPowerManagement? _findPowerManagement(
  MdWindowsAdapter adapter,
  List<MdWindowsPowerManagement> list,
) {
  final targetName = adapter.name.trim().toLowerCase();
  final targetDesc = adapter.interfaceDescription.trim().toLowerCase();
  for (final item in list) {
    if (targetName.isNotEmpty && item.name.trim().toLowerCase() == targetName) {
      return item;
    }
  }
  for (final item in list) {
    if (targetDesc.isNotEmpty &&
        item.interfaceDescription.trim().toLowerCase() == targetDesc) {
      return item;
    }
  }
  return null;
}

List<MdWakeCheck> evaluateWindowsChecks(
  MdWindowsProbeData? data, {
  String? errorDetail,
}) {
  if (data == null) {
    final reason = errorDetail == null || errorDetail.isEmpty
        ? tr('无法通过 PowerShell 获取系统网络与电源状态。')
        : tr('无法获取系统状态：{0}', [errorDetail]);
    return <MdWakeCheck>[
      MdWakeCheck(
        id: MdWakeCheckId.wiredAdapter,
        status: MdCheckStatus.unknown,
        title: tr('有线网卡已连接'),
        detail: reason,
      ),
      MdWakeCheck(
        id: MdWakeCheckId.nicMagicPacket,
        status: MdCheckStatus.unknown,
        title: tr('网卡魔术包唤醒'),
        detail: reason,
      ),
      MdWakeCheck(
        id: MdWakeCheckId.nicAllowWake,
        status: MdCheckStatus.unknown,
        title: tr('允许网卡唤醒计算机'),
        detail: reason,
      ),
      MdWakeCheck(
        id: MdWakeCheckId.fastStartupOff,
        status: MdCheckStatus.unknown,
        title: tr('已关闭 Windows 快速启动'),
        detail: reason,
      ),
    ];
  }

  final physicalWired = data.adapters.where((a) => a.isPhysicalWired).toList();
  final upWired = physicalWired.where((a) => a.isUp).toList();
  final targetAdapters = upWired.isNotEmpty ? upWired : physicalWired;

  final MdWakeCheck wiredCheck;
  if (upWired.isNotEmpty) {
    final labels = upWired.map((a) => a.displayLabel).join(tr('、'));
    wiredCheck = MdWakeCheck(
      id: MdWakeCheckId.wiredAdapter,
      status: MdCheckStatus.ok,
      title: tr('有线网卡已连接'),
      detail: tr('检测到已连接的物理有线网卡：{0}。', [labels]),
    );
  } else if (physicalWired.isNotEmpty) {
    final labels = physicalWired.map((a) => a.displayLabel).join(tr('、'));
    wiredCheck = MdWakeCheck(
      id: MdWakeCheckId.wiredAdapter,
      status: MdCheckStatus.problem,
      title: tr('有线网卡已连接'),
      detail: tr('检测到物理有线网卡（{0}），但当前未连接网线（状态非 Up）。', [labels]),
    );
  } else {
    wiredCheck = MdWakeCheck(
      id: MdWakeCheckId.wiredAdapter,
      status: MdCheckStatus.problem,
      title: tr('有线网卡已连接'),
      detail: tr('未检测到物理有线网卡（802.3），关机状态下的局域网唤醒通常需要网线连接。'),
    );
  }

  final MdWakeCheck magicPacketCheck =
      _evaluateWindowsMagicPacket(targetAdapters, data.powerManagement);
  final MdWakeCheck allowWakeCheck = _evaluateWindowsAllowWake(
    targetAdapters,
    data.powerManagement,
    data.wakeArmed,
    data.wakeArmedOk,
    data.wakeProgrammable,
    data.wakeProgrammableOk,
  );
  final MdWakeCheck fastStartupCheck =
      _evaluateWindowsFastStartup(data.hiberbootEnabled);

  return <MdWakeCheck>[
    wiredCheck,
    magicPacketCheck,
    allowWakeCheck,
    fastStartupCheck,
  ];
}

MdWakeCheck _evaluateWindowsMagicPacket(
  List<MdWindowsAdapter> targetAdapters,
  List<MdWindowsPowerManagement> powerManagement,
) {
  if (targetAdapters.isEmpty) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.notApplicable,
      title: tr('网卡魔术包唤醒'),
      detail: tr('未检测到物理有线网卡，不适用此项检测（不会修改 Wi-Fi 设置）。'),
    );
  }

  final disabledNames = <String>[];
  final unsupportedNames = <String>[];
  final unknownNames = <String>[];

  for (final adapter in targetAdapters) {
    final pm = _findPowerManagement(adapter, powerManagement);
    if (pm == null || pm.normalizedWakeOnMagicPacket.isEmpty) {
      unknownNames.add(adapter.displayLabel);
      continue;
    }
    switch (pm.normalizedWakeOnMagicPacket) {
      case 'enabled':
        break;
      case 'disabled':
        disabledNames.add(adapter.displayLabel);
      case 'unsupported':
      case 'notsupported':
        unsupportedNames.add(adapter.displayLabel);
      default:
        unknownNames.add(adapter.displayLabel);
    }
  }

  if (disabledNames.isNotEmpty) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.problem,
      title: tr('网卡魔术包唤醒'),
      detail: tr('有线网卡未开启魔术包唤醒（WakeOnMagicPacket = Disabled）：{0}。',
          [disabledNames.join(tr('、'))]),
      fixable: true,
    );
  }
  if (unsupportedNames.isNotEmpty) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.problem,
      title: tr('网卡魔术包唤醒'),
      detail: tr('网卡驱动或硬件报告不支持魔术包唤醒（Unsupported）：{0}。',
          [unsupportedNames.join(tr('、'))]),
    );
  }
  if (unknownNames.isNotEmpty) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.unknown,
      title: tr('网卡魔术包唤醒'),
      detail: tr('无法读取有线网卡电源管理属性：{0}。', [unknownNames.join(tr('、'))]),
    );
  }
  return MdWakeCheck(
    id: MdWakeCheckId.nicMagicPacket,
    status: MdCheckStatus.ok,
    title: tr('网卡魔术包唤醒'),
    detail: tr('有线网卡已开启魔术包唤醒（WakeOnMagicPacket = Enabled）：{0}。',
        [targetAdapters.map((a) => a.displayLabel).join(tr('、'))]),
  );
}

MdWakeCheck _evaluateWindowsAllowWake(
  List<MdWindowsAdapter> targetAdapters,
  List<MdWindowsPowerManagement> powerManagement,
  List<String> wakeArmed,
  bool wakeArmedOk,
  List<String> wakeProgrammable,
  bool wakeProgrammableOk,
) {
  if (targetAdapters.isEmpty) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicAllowWake,
      status: MdCheckStatus.notApplicable,
      title: tr('允许网卡唤醒计算机'),
      detail: tr('未检测到物理有线网卡，不适用此项检测。'),
    );
  }
  if (!wakeArmedOk) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicAllowWake,
      status: MdCheckStatus.unknown,
      title: tr('允许网卡唤醒计算机'),
      detail: tr('无法通过 powercfg /devicequery wake_armed 查询设备唤醒授权状态。'),
    );
  }

  final armedSet = wakeArmed.map((e) => e.trim().toLowerCase()).toSet();
  final programmableSet =
      wakeProgrammable.map((e) => e.trim().toLowerCase()).toSet();

  final fixableNotArmed = <String>[];
  final unfixableNotArmed = <String>[];
  var turnOffDisabledHint = false;

  for (final adapter in targetAdapters) {
    final descKey = adapter.interfaceDescription.trim().toLowerCase();
    if (descKey.isEmpty) {
      unfixableNotArmed.add(adapter.displayLabel);
      continue;
    }
    if (armedSet.contains(descKey)) {
      continue;
    }
    final pm = _findPowerManagement(adapter, powerManagement);
    final turnOffDisabled = pm?.normalizedAllowTurnOff == 'disabled';
    if (turnOffDisabled) {
      turnOffDisabledHint = true;
    }
    final isProgrammable =
        !wakeProgrammableOk || programmableSet.contains(descKey);
    if (isProgrammable || turnOffDisabled) {
      fixableNotArmed.add(adapter.displayLabel);
    } else {
      unfixableNotArmed.add(adapter.displayLabel);
    }
  }

  if (fixableNotArmed.isNotEmpty) {
    final extra = turnOffDisabledHint
        ? tr('（检测到「允许计算机关闭此设备以节约电源」已关闭，一键修复将同时恢复以启用唤醒授权）')
        : '';
    return MdWakeCheck(
      id: MdWakeCheckId.nicAllowWake,
      status: MdCheckStatus.problem,
      title: tr('允许网卡唤醒计算机'),
      detail: tr('有线网卡尚未授权唤醒计算机（未出现在 powercfg wake_armed 中）：{0}{1}。',
          [fixableNotArmed.join(tr('、')), extra]),
      fixable: true,
    );
  }
  if (unfixableNotArmed.isNotEmpty) {
    return MdWakeCheck(
      id: MdWakeCheckId.nicAllowWake,
      status: MdCheckStatus.problem,
      title: tr('允许网卡唤醒计算机'),
      detail: tr(
          '有线网卡未出现在系统可唤醒设备列表（wake_programmable）中：{0}，请检查网卡驱动或 BIOS 唤醒设置。',
          [unfixableNotArmed.join(tr('、'))]),
    );
  }
  return MdWakeCheck(
    id: MdWakeCheckId.nicAllowWake,
    status: MdCheckStatus.ok,
    title: tr('允许网卡唤醒计算机'),
    detail: tr('有线网卡已处于系统唤醒就绪状态（powercfg wake_armed）：{0}。',
        [targetAdapters.map((a) => a.displayLabel).join(tr('、'))]),
  );
}

MdWakeCheck _evaluateWindowsFastStartup(int? hiberbootEnabled) {
  if (hiberbootEnabled == null) {
    return MdWakeCheck(
      id: MdWakeCheckId.fastStartupOff,
      status: MdCheckStatus.unknown,
      title: tr('已关闭 Windows 快速启动'),
      detail: tr('未读取到注册表项 HiberbootEnabled（可能已关闭休眠或无权限读取）。'),
    );
  }
  if (hiberbootEnabled == 0) {
    return MdWakeCheck(
      id: MdWakeCheckId.fastStartupOff,
      status: MdCheckStatus.ok,
      title: tr('已关闭 Windows 快速启动'),
      detail: tr('Windows 快速启动已关闭（HiberbootEnabled = 0）。'),
    );
  }
  return MdWakeCheck(
    id: MdWakeCheckId.fastStartupOff,
    status: MdCheckStatus.problem,
    title: tr('已关闭 Windows 快速启动'),
    detail: tr('Windows 快速启动处于开启状态（HiberbootEnabled = {0}），关机后可能导致网卡无法接收魔术包。',
        [hiberbootEnabled]),
    fixable: true,
  );
}

Future<List<MdWakeCheck>> runWindowsProbe(MdCommandRunner runner) async {
  final res = await runner.run(
    'powershell',
    buildWindowsProbeArgs(),
    timeout: windowsProbeTimeout,
  );
  if (res.timedOut) {
    return evaluateWindowsChecks(null, errorDetail: tr('PowerShell 查询超时'));
  }
  if (res.error != null) {
    return evaluateWindowsChecks(null, errorDetail: res.error);
  }
  final parsed = parseWindowsProbeJson(res.stdout);
  if (parsed == null) {
    final stderrText = res.stderr.trim();
    return evaluateWindowsChecks(
      null,
      errorDetail: stderrText.isNotEmpty
          ? stderrText
          : tr('PowerShell 输出解析失败（exitCode={0}）', [res.exitCode]),
    );
  }
  return evaluateWindowsChecks(parsed);
}

Future<bool> runWindowsFixAll(MdCommandRunner runner) async {
  final res = await runner.run(
    'powershell',
    buildWindowsFixArgs(),
    timeout: windowsFixTimeout,
  );
  return res.ok;
}
