import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'command_runner.dart';
import 'wake_check.dart';
import '../i18n/i18n.dart';

const Duration linuxProbeTimeout = Duration(seconds: 10);
const Duration linuxFixTimeout = Duration(seconds: 120);

List<String> get linuxManualSteps => <String>[
      tr('进入主板 BIOS/UEFI，开启 Wake-on-LAN（PCIe 设备唤醒）并关闭 ErP / EuP 深度节能。'),
      tr('通过 ethtool -s <网卡> wol g 开启的设置重启后会失效，如需持久化请在 NetworkManager（nmcli connection modify <连接名> 802-3-ethernet.wake-on-lan magic）或 systemd-networkd / udev 规则中配置。'),
      tr('请使用网线连接局域网，并确保同网段内有一台在线的唤醒代理设备。'),
    ];

const List<String> linuxIpLinkArgs = <String>['-o', 'link', 'show'];

// Linux IFNAMSIZ is 16 bytes (including NUL). Disallow leading '-' and any
// shell/path metacharacters so interface names are strictly safe as argv items.
final RegExp _validLinuxIfaceRegex =
    RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,14}$');
final RegExp _physicalWiredLinuxIfaceRegex = RegExp(
  r'^(eth\d+|en[a-z0-9]+|em\d+|p\d+p\d+)$',
  caseSensitive: false,
);

bool isValidLinuxIfaceName(String name) => _validLinuxIfaceRegex.hasMatch(name);

bool isLikelyPhysicalWiredLinuxIface(String name) =>
    isValidLinuxIfaceName(name) && _physicalWiredLinuxIfaceRegex.hasMatch(name);

@immutable
class MdLinuxInterface {
  const MdLinuxInterface({
    required this.name,
    required this.isUp,
    this.macAddress = '',
  });

  final String name;
  final bool isUp;
  final String macAddress;
}

@immutable
class MdEthtoolWolInfo {
  const MdEthtoolWolInfo({
    required this.interfaceName,
    this.supportsWakeOn,
    this.wakeOn,
    this.linkDetected,
    this.permissionDenied = false,
    this.toolMissing = false,
    this.errorDetail,
  });

  final String interfaceName;
  final String? supportsWakeOn;
  final String? wakeOn;
  final bool? linkDetected;
  final bool permissionDenied;
  final bool toolMissing;
  final String? errorDetail;

  bool get supportsMagicPacket =>
      supportsWakeOn != null && supportsWakeOn!.contains('g');

  bool get magicPacketEnabled => wakeOn != null && wakeOn!.contains('g');
}

@immutable
class MdLinuxProbeEvaluation {
  const MdLinuxProbeEvaluation({
    required this.checks,
    required this.fixableInterfaces,
  });

  final List<MdWakeCheck> checks;
  final List<String> fixableInterfaces;
}

final RegExp _ipLinkLineRegex = RegExp(
  r'^\s*\d+:\s+([^:\s@]+)(?:@[^:\s]+)?:\s+<([^>]*)>.*?\bstate\s+(\S+).*?\blink/(\S+)\s*([0-9a-fA-F:]{17})?',
);

List<MdLinuxInterface> parseLinuxIpLinkOutput(String output) {
  final interfaces = <MdLinuxInterface>[];
  for (final line in const LineSplitter().convert(output)) {
    final match = _ipLinkLineRegex.firstMatch(line);
    if (match == null) continue;
    final rawName = match.group(1)!;
    // Skip VLAN subinterfaces or veth pairs that carry '@peer' in ip link.
    if (line.contains('$rawName@')) continue;
    final flags = match.group(2)!.split(',');
    final state = match.group(3)!.toUpperCase();
    final linkType = match.group(4)!.toLowerCase();
    final mac = match.group(5) ?? '';

    if (linkType != 'ether') continue;
    if (!isLikelyPhysicalWiredLinuxIface(rawName)) continue;

    final isUp = state == 'UP' || flags.contains('LOWER_UP');
    interfaces.add(
      MdLinuxInterface(
        name: rawName,
        isUp: isUp,
        macAddress: mac,
      ),
    );
  }
  return interfaces;
}

final RegExp _supportsWolRegex =
    RegExp(r'^\s*Supports\s+Wake-on:\s*(\S+)', caseSensitive: false);
final RegExp _wakeOnRegex =
    RegExp(r'^\s*Wake-on:\s*(\S+)', caseSensitive: false);
final RegExp _linkDetectedRegex =
    RegExp(r'^\s*Link\s+detected:\s*(yes|no)', caseSensitive: false);

MdEthtoolWolInfo parseEthtoolOutput(
  String interfaceName,
  String stdout, {
  String stderr = '',
  bool toolMissing = false,
  String? errorDetail,
}) {
  String? supports;
  String? wakeOn;
  bool? linkDetected;

  for (final line in const LineSplitter().convert(stdout)) {
    final supMatch = _supportsWolRegex.firstMatch(line);
    if (supMatch != null) {
      supports = supMatch.group(1)!.trim().toLowerCase();
      continue;
    }
    final wolMatch = _wakeOnRegex.firstMatch(line);
    if (wolMatch != null) {
      wakeOn = wolMatch.group(1)!.trim().toLowerCase();
      continue;
    }
    final linkMatch = _linkDetectedRegex.firstMatch(line);
    if (linkMatch != null) {
      linkDetected = linkMatch.group(1)!.toLowerCase() == 'yes';
    }
  }

  final combined = '$stdout\n$stderr'.toLowerCase();
  final permissionDenied = combined.contains('operation not permitted') ||
      combined.contains('permission denied');

  return MdEthtoolWolInfo(
    interfaceName: interfaceName,
    supportsWakeOn: supports,
    wakeOn: wakeOn,
    linkDetected: linkDetected,
    permissionDenied: permissionDenied,
    toolMissing: toolMissing,
    errorDetail: errorDetail,
  );
}

MdLinuxProbeEvaluation evaluateLinuxTargetChecks({
  required List<MdLinuxInterface>? interfaces,
  required List<MdEthtoolWolInfo> ethtoolInfos,
  String? ipError,
}) {
  if (interfaces == null) {
    final reason = ipError == null || ipError.isEmpty
        ? tr('无法通过 ip link 获取网卡列表。')
        : tr('无法通过 ip link 获取网卡列表：{0}', [ipError]);
    return MdLinuxProbeEvaluation(
      checks: <MdWakeCheck>[
        MdWakeCheck(
          id: MdWakeCheckId.wiredAdapter,
          status: MdCheckStatus.unknown,
          title: tr('有线网卡已连接'),
          detail: reason,
        ),
        MdWakeCheck(
          id: MdWakeCheckId.nicMagicPacket,
          status: MdCheckStatus.unknown,
          title: tr('网卡魔术包唤醒（ethtool）'),
          detail: reason,
        ),
      ],
      fixableInterfaces: const <String>[],
    );
  }

  final upWired = interfaces.where((i) => i.isUp).toList();
  final targetIfaces = upWired.isNotEmpty ? upWired : interfaces;

  final MdWakeCheck wiredCheck;
  if (upWired.isNotEmpty) {
    wiredCheck = MdWakeCheck(
      id: MdWakeCheckId.wiredAdapter,
      status: MdCheckStatus.ok,
      title: tr('有线网卡已连接'),
      detail:
          tr('检测到已连接的有线网卡：{0}。', [upWired.map((e) => e.name).join(tr('、'))]),
    );
  } else if (interfaces.isNotEmpty) {
    wiredCheck = MdWakeCheck(
      id: MdWakeCheckId.wiredAdapter,
      status: MdCheckStatus.problem,
      title: tr('有线网卡已连接'),
      detail: tr('检测到有线网卡（{0}），但当前未连接网线。',
          [interfaces.map((e) => e.name).join(tr('、'))]),
    );
  } else {
    return MdLinuxProbeEvaluation(
      checks: <MdWakeCheck>[
        MdWakeCheck(
          id: MdWakeCheckId.wiredAdapter,
          status: MdCheckStatus.problem,
          title: tr('有线网卡已连接'),
          detail: tr('未检测到物理有线网卡，局域网唤醒通常需要网线连接。'),
        ),
        MdWakeCheck(
          id: MdWakeCheckId.nicMagicPacket,
          status: MdCheckStatus.notApplicable,
          title: tr('网卡魔术包唤醒（ethtool）'),
          detail: tr('未检测到物理有线网卡，不适用此项检测。'),
        ),
      ],
      fixableInterfaces: <String>[],
    );
  }

  final infoByName = <String, MdEthtoolWolInfo>{
    for (final info in ethtoolInfos) info.interfaceName: info,
  };

  final fixableIfaces = <String>[];
  final unsupportedIfaces = <String>[];
  final unknownDetails = <String>[];
  final enabledIfaces = <String>[];

  for (final iface in targetIfaces) {
    final info = infoByName[iface.name];
    if (info == null) {
      unknownDetails.add(tr('{0}（未获取到 ethtool 输出）', [iface.name]));
      continue;
    }
    if (info.toolMissing) {
      return MdLinuxProbeEvaluation(
        checks: <MdWakeCheck>[
          wiredCheck,
          MdWakeCheck(
            id: MdWakeCheckId.nicMagicPacket,
            status: MdCheckStatus.unknown,
            title: tr('网卡魔术包唤醒（ethtool）'),
            detail: tr('未检测到 ethtool 命令，请先安装 ethtool 后再检测。'),
          ),
        ],
        fixableInterfaces: const <String>[],
      );
    }
    if (info.magicPacketEnabled) {
      enabledIfaces.add('${iface.name}（Wake-on: ${info.wakeOn}）');
      continue;
    }
    if (info.wakeOn != null) {
      if (info.supportsWakeOn != null && !info.supportsMagicPacket) {
        unsupportedIfaces
            .add('${iface.name}（Supports Wake-on: ${info.supportsWakeOn}）');
      } else {
        fixableIfaces.add(iface.name);
      }
      continue;
    }
    if (info.permissionDenied) {
      unknownDetails.add(tr('{0}（需要 root 权限读取 ethtool 唤醒状态）', [iface.name]));
    } else if (info.errorDetail != null && info.errorDetail!.isNotEmpty) {
      unknownDetails.add('${iface.name}（${info.errorDetail}）');
    } else {
      unknownDetails.add(tr('{0}（ethtool 未返回 Wake-on 字段）', [iface.name]));
    }
  }

  final MdWakeCheck wolCheck;
  if (fixableIfaces.isNotEmpty) {
    wolCheck = MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.problem,
      title: tr('网卡魔术包唤醒（ethtool）'),
      detail: tr(
          '有线网卡未开启魔术包唤醒（Wake-on 不含 g）：{0}。一键修复将执行 pkexec ethtool -s <网卡> wol g（注意：该设置在系统重启后会失效，需另行持久化）。',
          [fixableIfaces.join(tr('、'))]),
      fixable: true,
    );
  } else if (unsupportedIfaces.isNotEmpty) {
    wolCheck = MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.problem,
      title: tr('网卡魔术包唤醒（ethtool）'),
      detail: tr('网卡报告不支持魔术包唤醒：{0}。', [unsupportedIfaces.join(tr('、'))]),
    );
  } else if (unknownDetails.isNotEmpty) {
    wolCheck = MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.unknown,
      title: tr('网卡魔术包唤醒（ethtool）'),
      detail: tr('无法确定网卡魔术包唤醒状态：{0}。', [unknownDetails.join('；')]),
    );
  } else {
    wolCheck = MdWakeCheck(
      id: MdWakeCheckId.nicMagicPacket,
      status: MdCheckStatus.ok,
      title: tr('网卡魔术包唤醒（ethtool）'),
      detail: tr('已开启魔术包唤醒：{0}。注意：仅通过 ethtool 临时设置的规则在重启后会失效。',
          [enabledIfaces.join(tr('、'))]),
    );
  }

  return MdLinuxProbeEvaluation(
    checks: <MdWakeCheck>[wiredCheck, wolCheck],
    fixableInterfaces: List<String>.unmodifiable(fixableIfaces),
  );
}

Future<MdLinuxProbeEvaluation> runLinuxProbe(MdCommandRunner runner) async {
  final ipRes = await runner.run(
    'ip',
    linuxIpLinkArgs,
    timeout: linuxProbeTimeout,
  );
  if (!ipRes.ok) {
    return evaluateLinuxTargetChecks(
      interfaces: null,
      ethtoolInfos: const <MdEthtoolWolInfo>[],
      ipError: ipRes.timedOut
          ? tr('ip link 执行超时')
          : (ipRes.error ?? ipRes.stderr.trim()),
    );
  }

  final interfaces = parseLinuxIpLinkOutput(ipRes.stdout);
  final upWired = interfaces.where((i) => i.isUp).toList();
  final targetIfaces = upWired.isNotEmpty ? upWired : interfaces;

  final infos = <MdEthtoolWolInfo>[];
  for (final iface in targetIfaces) {
    if (!isValidLinuxIfaceName(iface.name)) continue;
    final res = await runner.run(
      'ethtool',
      <String>[iface.name],
      timeout: linuxProbeTimeout,
    );
    final missing = res.exitCode == 127 ||
        (res.error != null &&
            res.error!.toLowerCase().contains('no such file'));
    infos.add(
      parseEthtoolOutput(
        iface.name,
        res.stdout,
        stderr: res.stderr,
        toolMissing: missing,
        errorDetail: res.timedOut ? tr('ethtool 执行超时') : res.error,
      ),
    );
    if (missing) break;
  }

  return evaluateLinuxTargetChecks(
    interfaces: interfaces,
    ethtoolInfos: infos,
  );
}

List<String>? buildLinuxFixPkexecArgs(List<String> interfaces) {
  final safe = interfaces.where(isValidLinuxIfaceName).toSet().toList();
  if (safe.isEmpty) return null;
  if (safe.length == 1) {
    return <String>['ethtool', '-s', safe.first, 'wol', 'g'];
  }
  return <String>[
    '/bin/sh',
    '-c',
    r'for i in "$@"; do ethtool -s "$i" wol g || exit 1; done',
    '_',
    ...safe,
  ];
}

Future<bool> runLinuxFixAll(
  MdCommandRunner runner,
  List<String> interfaces,
) async {
  final args = buildLinuxFixPkexecArgs(interfaces);
  if (args == null) return false;
  final res = await runner.run(
    'pkexec',
    args,
    timeout: linuxFixTimeout,
  );
  return res.ok;
}
