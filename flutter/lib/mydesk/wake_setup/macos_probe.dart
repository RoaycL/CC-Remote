import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'command_runner.dart';
import 'wake_check.dart';
import '../i18n/i18n.dart';

const Duration macOsProbeTimeout = Duration(seconds: 10);
const Duration macOsFixTimeout = Duration(seconds: 120);

List<String> get macOsManualSteps => <String>[
      tr('前往「系统设置 → 隐私与安全性 → 本地网络」，确认已允许本应用访问本地网络（macOS 无法通过命令查询此项权限）。'),
      tr('保持本机接入电源并与目标设备处于同一局域网网段，以便可靠发送唤醒魔术包。'),
      tr('在目标被唤醒设备的主板 BIOS/UEFI 中开启 Wake-on-LAN 并关闭 ErP 深度节能。'),
    ];

const List<String> macOsPmsetCustomArgs = <String>['-g', 'custom'];
const List<String> macOsPmsetCurrentArgs = <String>['-g'];
const List<String> macOsFixOsascriptArgs = <String>[
  '-e',
  'do shell script "pmset -c sleep 0 womp 1" with administrator privileges',
];

@immutable
class MdMacPmsetData {
  const MdMacPmsetData({
    this.acSleep,
    this.acWomp,
    this.batterySleep,
    this.currentSleep,
    this.currentWomp,
    this.sleepDisabled,
    this.hasAcSection = false,
  });

  final int? acSleep;
  final int? acWomp;
  final int? batterySleep;
  final int? currentSleep;
  final int? currentWomp;
  final int? sleepDisabled;
  final bool hasAcSection;
}

final RegExp _pmsetKeyIntPattern = RegExp(
  r'^\s*(sleep|womp|SleepDisabled)\s+(-?\d+)\b',
  caseSensitive: false,
);

MdMacPmsetData parsePmsetOutput({
  String customOutput = '',
  String currentOutput = '',
}) {
  int? acSleep;
  int? acWomp;
  int? batterySleep;
  int? currentSleep;
  int? currentWomp;
  int? sleepDisabled;
  var hasAcSection = false;

  String section = '';
  for (final rawLine in const LineSplitter().convert(customOutput)) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) continue;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('ac power:')) {
      section = 'ac';
      hasAcSection = true;
      continue;
    }
    if (lower.startsWith('battery power:')) {
      section = 'battery';
      continue;
    }
    if (lower.startsWith('system-wide power settings:')) {
      section = 'system';
      continue;
    }
    if (lower.endsWith(':')) {
      section = 'other';
      continue;
    }

    final match = _pmsetKeyIntPattern.firstMatch(rawLine);
    if (match == null) continue;
    final key = match.group(1)!.toLowerCase();
    final value = int.tryParse(match.group(2)!);
    if (value == null) continue;

    if (key == 'sleepdisabled') {
      sleepDisabled = value;
    } else if (section == 'ac') {
      if (key == 'sleep') acSleep = value;
      if (key == 'womp') acWomp = value;
    } else if (section == 'battery') {
      if (key == 'sleep') batterySleep = value;
    }
  }

  String currentSection = '';
  for (final rawLine in const LineSplitter().convert(currentOutput)) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) continue;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('system-wide power settings:')) {
      currentSection = 'system';
      continue;
    }
    if (lower.startsWith('currently in use:')) {
      currentSection = 'current';
      continue;
    }
    if (lower.endsWith(':')) {
      currentSection = 'other';
      continue;
    }

    final match = _pmsetKeyIntPattern.firstMatch(rawLine);
    if (match == null) continue;
    final key = match.group(1)!.toLowerCase();
    final value = int.tryParse(match.group(2)!);
    if (value == null) continue;

    if (key == 'sleepdisabled') {
      sleepDisabled = value;
    } else if (currentSection == 'current') {
      if (key == 'sleep') currentSleep = value;
      if (key == 'womp') currentWomp = value;
    }
  }

  return MdMacPmsetData(
    acSleep: acSleep,
    acWomp: acWomp,
    batterySleep: batterySleep,
    currentSleep: currentSleep,
    currentWomp: currentWomp,
    sleepDisabled: sleepDisabled,
    hasAcSection: hasAcSection,
  );
}

List<MdWakeCheck> evaluateMacOsAgentChecks(
  MdMacPmsetData data, {
  bool commandFailed = false,
  String? errorDetail,
}) {
  final MdWakeCheck noSleepCheck;
  final MdWakeCheck wompCheck;

  if (commandFailed) {
    final detail = errorDetail == null || errorDetail.isEmpty
        ? tr('无法执行 pmset 查询电源管理设置。')
        : tr('无法执行 pmset 查询电源管理设置：{0}', [errorDetail]);
    noSleepCheck = MdWakeCheck(
      id: MdWakeCheckId.macAgentNoSleep,
      status: MdCheckStatus.unknown,
      title: tr('接入电源时不自动休眠'),
      detail: detail,
    );
    wompCheck = MdWakeCheck(
      id: MdWakeCheckId.macWakeForNetwork,
      status: MdCheckStatus.unknown,
      title: tr('网络访问唤醒（womp）'),
      detail: detail,
    );
  } else {
    final effectiveSleep = data.acSleep ?? data.currentSleep;
    if (data.sleepDisabled == 1) {
      noSleepCheck = MdWakeCheck(
        id: MdWakeCheckId.macAgentNoSleep,
        status: MdCheckStatus.ok,
        title: tr('接入电源时不自动休眠'),
        detail: tr('系统已禁用自动休眠（SleepDisabled = 1），接入电源时可保持在线担任唤醒代理。'),
      );
    } else if (effectiveSleep == 0) {
      final sourceLabel = data.acSleep != null ? 'AC sleep = 0' : 'sleep = 0';
      noSleepCheck = MdWakeCheck(
        id: MdWakeCheckId.macAgentNoSleep,
        status: MdCheckStatus.ok,
        title: tr('接入电源时不自动休眠'),
        detail: tr('已开启「接入电源时不自动休眠」（{0}），可保持在线担任唤醒代理。', [sourceLabel]),
      );
    } else if (effectiveSleep != null && effectiveSleep > 0) {
      noSleepCheck = MdWakeCheck(
        id: MdWakeCheckId.macAgentNoSleep,
        status: MdCheckStatus.problem,
        title: tr('接入电源时不自动休眠'),
        detail: tr('当前接入电源后 {0} 分钟将自动休眠（sleep = {1}），休眠后无法作为唤醒代理发送魔术包。',
            [effectiveSleep, effectiveSleep]),
        fixable: true,
      );
    } else {
      noSleepCheck = MdWakeCheck(
        id: MdWakeCheckId.macAgentNoSleep,
        status: MdCheckStatus.unknown,
        title: tr('接入电源时不自动休眠'),
        detail: tr('未能从 pmset 读取到接入电源休眠配置，请在「系统设置 → 电池 / 能源」中确认已阻止显示器关闭时自动休眠。'),
      );
    }

    final effectiveWomp = data.acWomp ?? data.currentWomp;
    if (effectiveWomp == 1) {
      wompCheck = MdWakeCheck(
        id: MdWakeCheckId.macWakeForNetwork,
        status: MdCheckStatus.ok,
        title: tr('网络访问唤醒（womp）'),
        detail: tr('已开启接入电源时的网络访问唤醒（womp = 1）。'),
      );
    } else if (effectiveWomp == 0) {
      wompCheck = MdWakeCheck(
        id: MdWakeCheckId.macWakeForNetwork,
        status: MdCheckStatus.problem,
        title: tr('网络访问唤醒（womp）'),
        detail: tr('当前未开启接入电源时的网络访问唤醒（womp = 0），建议一键开启以提升局域网可达性。'),
        fixable: true,
      );
    } else {
      wompCheck = MdWakeCheck(
        id: MdWakeCheckId.macWakeForNetwork,
        status: MdCheckStatus.unknown,
        title: tr('网络访问唤醒（womp）'),
        detail: tr('未能从 pmset 读取到 womp 配置（部分机型或受限环境中可能不显示该项）。'),
      );
    }
  }

  final localNetworkCheck = MdWakeCheck(
    id: MdWakeCheckId.macLocalNetwork,
    status: MdCheckStatus.unknown,
    title: tr('本地网络访问权限'),
    detail: tr(
        'macOS 无法通过命令行直接查询「本地网络」权限状态；若局域网唤醒失败，请前往「系统设置 → 隐私与安全性 → 本地网络」确认已允许本应用。'),
  );

  return <MdWakeCheck>[
    noSleepCheck,
    wompCheck,
    localNetworkCheck,
  ];
}

Future<List<MdWakeCheck>> runMacOsProbe(MdCommandRunner runner) async {
  final customRes = await runner.run(
    'pmset',
    macOsPmsetCustomArgs,
    timeout: macOsProbeTimeout,
  );
  final currentRes = await runner.run(
    'pmset',
    macOsPmsetCurrentArgs,
    timeout: macOsProbeTimeout,
  );

  if (!customRes.ok && !currentRes.ok) {
    final err = customRes.timedOut || currentRes.timedOut
        ? tr('pmset 执行超时')
        : (customRes.error ??
            currentRes.error ??
            (customRes.stderr.trim().isNotEmpty
                ? customRes.stderr.trim()
                : currentRes.stderr.trim()));
    return evaluateMacOsAgentChecks(
      const MdMacPmsetData(),
      commandFailed: true,
      errorDetail: err,
    );
  }

  final parsed = parsePmsetOutput(
    customOutput: customRes.ok ? customRes.stdout : '',
    currentOutput: currentRes.ok ? currentRes.stdout : '',
  );
  return evaluateMacOsAgentChecks(parsed);
}

Future<bool> runMacOsFixAll(MdCommandRunner runner) async {
  final res = await runner.run(
    'osascript',
    macOsFixOsascriptArgs,
    timeout: macOsFixTimeout,
  );
  return res.ok;
}
