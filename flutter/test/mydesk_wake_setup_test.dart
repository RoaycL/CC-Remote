import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/mydesk/wake_setup/wake_setup.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordedCall {
  const _RecordedCall(this.executable, this.arguments, this.timeout);

  final String executable;
  final List<String> arguments;
  final Duration timeout;
}

class _FakeCommandRunner implements MdCommandRunner {
  _FakeCommandRunner(this.handler);

  final MdCommandResult Function(
    String executable,
    List<String> arguments,
    Duration timeout,
  ) handler;

  final List<_RecordedCall> calls = <_RecordedCall>[];

  @override
  Future<MdCommandResult> run(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    calls.add(_RecordedCall(executable, List<String>.of(arguments), timeout));
    return handler(executable, arguments, timeout);
  }
}

String _decodeUtf16LeBase64(String b64) {
  final bytes = base64Decode(b64);
  final units = <int>[];
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    units.add(bytes[i] | (bytes[i + 1] << 8));
  }
  return String.fromCharCodes(units);
}

MdWakeCheck _findCheck(List<MdWakeCheck> checks, MdWakeCheckId id) =>
    checks.firstWhere((c) => c.id == id);

const String _winAllOkJson = '''
{
  "Adapters": [
    {
      "Name": "以太网",
      "InterfaceDescription": "Intel(R) Ethernet Connection (7) I219-V",
      "Status": "Up",
      "PhysicalMediaType": "802.3",
      "Virtual": false,
      "HardwareInterface": true,
      "MacAddress": "D8-BB-C1-12-34-56",
      "LinkSpeed": "1 Gbps"
    },
    {
      "Name": "WLAN",
      "InterfaceDescription": "Intel(R) Wi-Fi 6 AX201 160MHz",
      "Status": "Up",
      "PhysicalMediaType": "Native 802.11",
      "Virtual": false,
      "HardwareInterface": true,
      "MacAddress": "A4-B1-C2-34-56-78",
      "LinkSpeed": "866.7 Mbps"
    },
    {
      "Name": "vEthernet (Default Switch)",
      "InterfaceDescription": "Hyper-V Virtual Ethernet Adapter",
      "Status": "Up",
      "PhysicalMediaType": "802.3",
      "Virtual": true,
      "HardwareInterface": false,
      "MacAddress": "00-15-5D-01-02-03",
      "LinkSpeed": "10 Gbps"
    }
  ],
  "PowerManagement": [
    {
      "Name": "以太网",
      "InterfaceDescription": "Intel(R) Ethernet Connection (7) I219-V",
      "WakeOnMagicPacket": "Enabled",
      "AllowComputerToTurnOffDevice": "Enabled",
      "DeviceSleepOnDisconnect": "Disabled"
    },
    {
      "Name": "WLAN",
      "InterfaceDescription": "Intel(R) Wi-Fi 6 AX201 160MHz",
      "WakeOnMagicPacket": "Disabled",
      "AllowComputerToTurnOffDevice": "Enabled",
      "DeviceSleepOnDisconnect": "Unsupported"
    }
  ],
  "WakeArmed": [
    "HID Keyboard Device",
    "Intel(R) Ethernet Connection (7) I219-V"
  ],
  "WakeArmedOk": true,
  "WakeProgrammable": [
    "HID Keyboard Device",
    "Intel(R) Ethernet Connection (7) I219-V"
  ],
  "WakeProgrammableOk": true,
  "HiberbootEnabled": 0
}
''';

const String _winProblemsJson = '''
{
  "Adapters": [
    {
      "Name": "Ethernet",
      "InterfaceDescription": "Realtek PCIe GbE Family Controller",
      "Status": "Up",
      "PhysicalMediaType": "802.3",
      "Virtual": false,
      "HardwareInterface": true
    }
  ],
  "PowerManagement": [
    {
      "Name": "Ethernet",
      "InterfaceDescription": "Realtek PCIe GbE Family Controller",
      "WakeOnMagicPacket": "Disabled",
      "AllowComputerToTurnOffDevice": "Disabled",
      "DeviceSleepOnDisconnect": "Disabled"
    }
  ],
  "WakeArmed": ["NONE"],
  "WakeArmedOk": true,
  "WakeProgrammable": [
    "HID-compliant mouse",
    "Realtek PCIe GbE Family Controller"
  ],
  "WakeProgrammableOk": true,
  "HiberbootEnabled": 1
}
''';

// Simulates PowerShell 5.1 unwrapping 1-element arrays into bare objects/strings.
const String _winSingleObjectJson = '\uFEFF' '''
{
  "Adapters": {
    "Name": "Ethernet 2",
    "InterfaceDescription": "Realtek Gaming 2.5GbE Family Controller",
    "Status": "Up",
    "PhysicalMediaType": "802.3",
    "Virtual": false,
    "HardwareInterface": true
  },
  "PowerManagement": {
    "Name": "Ethernet 2",
    "InterfaceDescription": "Realtek Gaming 2.5GbE Family Controller",
    "WakeOnMagicPacket": "Enabled",
    "AllowComputerToTurnOffDevice": "Enabled"
  },
  "WakeArmed": "Realtek Gaming 2.5GbE Family Controller",
  "WakeArmedOk": true,
  "WakeProgrammable": "Realtek Gaming 2.5GbE Family Controller",
  "WakeProgrammableOk": true,
  "HiberbootEnabled": 0
}
''';

const String _winWifiOnlyJson = '''
{
  "Adapters": [
    {
      "Name": "Wi-Fi",
      "InterfaceDescription": "Intel(R) Wi-Fi 6E AX211 160MHz",
      "Status": "Up",
      "PhysicalMediaType": "Native 802.11",
      "Virtual": false,
      "HardwareInterface": true
    },
    {
      "Name": "vEthernet (WSL)",
      "InterfaceDescription": "Hyper-V Virtual Ethernet Adapter #2",
      "Status": "Up",
      "PhysicalMediaType": "802.3",
      "Virtual": true,
      "HardwareInterface": false
    }
  ],
  "PowerManagement": [
    {
      "Name": "Wi-Fi",
      "InterfaceDescription": "Intel(R) Wi-Fi 6E AX211 160MHz",
      "WakeOnMagicPacket": "Disabled"
    }
  ],
  "WakeArmed": ["无"],
  "WakeArmedOk": true,
  "WakeProgrammable": [],
  "WakeProgrammableOk": true,
  "HiberbootEnabled": 1
}
''';

const String _macPmsetCustomOk = '''
Battery Power:
 lidwake              1
 displaysleep         2
 sleep                1
 womp                 0
AC Power:
 lidwake              1
 displaysleep         10
 sleep                0
 womp                 1
 tcpkeepalive         1
''';

const String _macPmsetCurrentOk = '''
System-wide power settings:
 SleepDisabled\t\t0
Currently in use:
 womp                 1
 sleep                0 (sleep prevented by powerd, sharingd)
 displaysleep         10
''';

const String _macPmsetCustomProblem = '''
Battery Power:
 sleep                5
AC Power:
 displaysleep         10
 sleep                15
 womp                 0
''';

const String _linuxIpLinkSample = '''
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN mode DEFAULT group default qlen 1000\\    link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00
2: enp3s0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq_codel state UP mode DEFAULT group default qlen 1000\\    link/ether d8:bb:c1:12:34:56 brd ff:ff:ff:ff:ff:ff
3: wlp4s0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000\\    link/ether a4:b1:c2:34:56:78 brd ff:ff:ff:ff:ff:ff
4: docker0: <NO-CARRIER,BROADCAST,MULTICAST,UP> mtu 1500 qdisc noqueue state DOWN mode DEFAULT group default \\    link/ether 02:42:ac:11:00:01 brd ff:ff:ff:ff:ff:ff
5: veth1a2b3c@if4: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue master docker0 state UP mode DEFAULT group default \\    link/ether 12:34:56:78:9a:bc brd ff:ff:ff:ff:ff:ff link-netnsid 0
6: enp3s0.100@enp3s0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default \\    link/ether d8:bb:c1:12:34:56 brd ff:ff:ff:ff:ff:ff
''';

const String _linuxEthtoolEnabled = '''
Settings for enp3s0:
\tSupported ports: [ TP ]
\tSpeed: 1000Mb/s
\tDuplex: Full
\tSupports Wake-on: pumbg
\tWake-on: g
\tLink detected: yes
''';

const String _linuxEthtoolDisabled = '''
Settings for enp3s0:
\tSupported ports: [ TP ]
\tSpeed: 1000Mb/s
\tSupports Wake-on: pumbg
\tWake-on: d
\tLink detected: yes
''';

const String _linuxEthtoolUnsupported = '''
Settings for enp3s0:
\tSupports Wake-on: d
\tWake-on: d
\tLink detected: yes
''';

void main() {
  group('Windows parsers and status mapping', () {
    test('all-ok PowerShell JSON ignores Wi-Fi and virtual adapters', () {
      final data = parseWindowsProbeJson(_winAllOkJson);
      expect(data, isNotNull);
      final checks = evaluateWindowsChecks(data);

      expect(_findCheck(checks, MdWakeCheckId.wiredAdapter).status,
          MdCheckStatus.ok);
      expect(_findCheck(checks, MdWakeCheckId.nicMagicPacket).status,
          MdCheckStatus.ok);
      expect(_findCheck(checks, MdWakeCheckId.nicAllowWake).status,
          MdCheckStatus.ok);
      expect(_findCheck(checks, MdWakeCheckId.fastStartupOff).status,
          MdCheckStatus.ok);
      expect(checks.every((c) => !c.fixable), isTrue);
    });

    test('disabled magic packet, unarmed NIC, and fast startup are fixable', () {
      final data = parseWindowsProbeJson(_winProblemsJson);
      final checks = evaluateWindowsChecks(data);

      expect(_findCheck(checks, MdWakeCheckId.wiredAdapter).status,
          MdCheckStatus.ok);
      expect(_findCheck(checks, MdWakeCheckId.wiredAdapter).fixable, isFalse);

      final mp = _findCheck(checks, MdWakeCheckId.nicMagicPacket);
      expect(mp.status, MdCheckStatus.problem);
      expect(mp.fixable, isTrue);

      final allow = _findCheck(checks, MdWakeCheckId.nicAllowWake);
      expect(allow.status, MdCheckStatus.problem);
      expect(allow.fixable, isTrue);
      expect(allow.detail, contains('允许计算机关闭此设备以节约电源'));

      final fast = _findCheck(checks, MdWakeCheckId.fastStartupOff);
      expect(fast.status, MdCheckStatus.problem);
      expect(fast.fixable, isTrue);
    });

    test('handles PowerShell 5.1 bare single-object JSON and UTF-8 BOM', () {
      final data = parseWindowsProbeJson(_winSingleObjectJson);
      expect(data, isNotNull);
      expect(data!.adapters.length, 1);
      expect(data.wakeArmed, ['Realtek Gaming 2.5GbE Family Controller']);

      final checks = evaluateWindowsChecks(data);
      expect(checks.every((c) => c.status == MdCheckStatus.ok), isTrue);
    });

    test('Wi-Fi only machine marks NIC checks notApplicable and never fixable',
        () {
      final data = parseWindowsProbeJson(_winWifiOnlyJson);
      final checks = evaluateWindowsChecks(data);

      final wired = _findCheck(checks, MdWakeCheckId.wiredAdapter);
      expect(wired.status, MdCheckStatus.problem);
      expect(wired.fixable, isFalse);

      final mp = _findCheck(checks, MdWakeCheckId.nicMagicPacket);
      expect(mp.status, MdCheckStatus.notApplicable);
      expect(mp.fixable, isFalse);

      final allow = _findCheck(checks, MdWakeCheckId.nicAllowWake);
      expect(allow.status, MdCheckStatus.notApplicable);
      expect(allow.fixable, isFalse);

      final fast = _findCheck(checks, MdWakeCheckId.fastStartupOff);
      expect(fast.status, MdCheckStatus.problem);
      expect(fast.fixable, isTrue);
    });

    test('unsupported NIC hardware and non-programmable wake are unfixable', () {
      const json = '''
      {
        "Adapters": [{
          "Name": "Ethernet",
          "InterfaceDescription": "Old PCIe NIC",
          "Status": "Up",
          "PhysicalMediaType": "802.3",
          "Virtual": false,
          "HardwareInterface": true
        }],
        "PowerManagement": [{
          "Name": "Ethernet",
          "InterfaceDescription": "Old PCIe NIC",
          "WakeOnMagicPacket": "Unsupported",
          "AllowComputerToTurnOffDevice": "Enabled"
        }],
        "WakeArmed": [],
        "WakeArmedOk": true,
        "WakeProgrammable": ["HID Keyboard Device"],
        "WakeProgrammableOk": true,
        "HiberbootEnabled": 0
      }
      ''';
      final checks = evaluateWindowsChecks(parseWindowsProbeJson(json));
      final mp = _findCheck(checks, MdWakeCheckId.nicMagicPacket);
      expect(mp.status, MdCheckStatus.problem);
      expect(mp.fixable, isFalse);

      final allow = _findCheck(checks, MdWakeCheckId.nicAllowWake);
      expect(allow.status, MdCheckStatus.problem);
      expect(allow.fixable, isFalse);
    });

    test('powercfg empty sentinels are filtered out', () {
      expect(parsePowerCfgDeviceList('NONE\r\n'), isEmpty);
      expect(parsePowerCfgDeviceList('无\n'), isEmpty);
      expect(
        parsePowerCfgDeviceList(
          'HID-compliant mouse\r\nRealtek PCIe GbE Family Controller\r\n',
        ),
        ['HID-compliant mouse', 'Realtek PCIe GbE Family Controller'],
      );
    });

    test('Windows fix args encode UTF-16LE script cleanly without Wi-Fi/reboot',
        () {
      final args = buildWindowsFixArgs();
      expect(args.take(3), ['-NoProfile', '-NonInteractive', '-Command']);
      final cmd = args[3];
      expect(cmd, contains('-Verb RunAs'));
      expect(cmd, contains('-Wait'));
      expect(cmd, contains('-EncodedCommand'));
      expect(cmd, isNot(contains('"')));

      final match =
          RegExp(r"'-EncodedCommand','([A-Za-z0-9+/=]+)'").firstMatch(cmd);
      expect(match, isNotNull);
      final decoded = _decodeUtf16LeBase64(match!.group(1)!);
      expect(decoded, windowsFixInnerScript);
      expect(decoded, contains(r'802\.3'));
      expect(decoded, contains('HiberbootEnabled'));
      expect(decoded, contains('powercfg /deviceenablewake'));
      expect(decoded.toLowerCase(), isNot(contains('restart-computer')));
      expect(decoded.toLowerCase(), isNot(contains('shutdown')));
    });

    test('Windows probe script has no double quotes and handles bad JSON', () {
      expect(windowsProbeScript, isNot(contains('"')));
      expect(parseWindowsProbeJson('not json'), isNull);
      final checks = evaluateWindowsChecks(null, errorDetail: '超时');
      expect(checks.every((c) => c.status == MdCheckStatus.unknown), isTrue);
      expect(checks.every((c) => !c.fixable), isTrue);
    });
  });

  group('macOS pmset parsers and status mapping', () {
    test('AC sleep 0 and womp 1 report ok, local network stays unknown', () {
      final data = parsePmsetOutput(
        customOutput: _macPmsetCustomOk,
        currentOutput: _macPmsetCurrentOk,
      );
      expect(data.acSleep, 0);
      expect(data.acWomp, 1);
      expect(data.batterySleep, 1);
      expect(data.sleepDisabled, 0);

      final checks = evaluateMacOsAgentChecks(data);
      expect(_findCheck(checks, MdWakeCheckId.macAgentNoSleep).status,
          MdCheckStatus.ok);
      expect(_findCheck(checks, MdWakeCheckId.macWakeForNetwork).status,
          MdCheckStatus.ok);

      final localNet = _findCheck(checks, MdWakeCheckId.macLocalNetwork);
      expect(localNet.status, MdCheckStatus.unknown);
      expect(localNet.fixable, isFalse);
      expect(localNet.detail, contains('本地网络'));
    });

    test('AC sleep > 0 and womp 0 report fixable problems', () {
      final data = parsePmsetOutput(customOutput: _macPmsetCustomProblem);
      final checks = evaluateMacOsAgentChecks(data);

      final noSleep = _findCheck(checks, MdWakeCheckId.macAgentNoSleep);
      expect(noSleep.status, MdCheckStatus.problem);
      expect(noSleep.fixable, isTrue);

      final womp = _findCheck(checks, MdWakeCheckId.macWakeForNetwork);
      expect(womp.status, MdCheckStatus.problem);
      expect(womp.fixable, isTrue);
    });

    test('SleepDisabled = 1 satisfies no-sleep check even if AC sleep > 0', () {
      final data = parsePmsetOutput(
        customOutput: _macPmsetCustomProblem,
        currentOutput: 'System-wide power settings:\n SleepDisabled\t1\n',
      );
      final checks = evaluateMacOsAgentChecks(data);
      final noSleep = _findCheck(checks, MdWakeCheckId.macAgentNoSleep);
      expect(noSleep.status, MdCheckStatus.ok);
      expect(noSleep.fixable, isFalse);
    });

    test('missing pmset fields report unknown and non-fixable', () {
      final data = parsePmsetOutput(
        customOutput: 'AC Power:\n tcpkeepalive         1\n',
        currentOutput: 'System-wide power settings:\n SleepDisabled\t\t0\n',
      );
      final checks = evaluateMacOsAgentChecks(data);
      expect(_findCheck(checks, MdWakeCheckId.macAgentNoSleep).status,
          MdCheckStatus.unknown);
      expect(_findCheck(checks, MdWakeCheckId.macWakeForNetwork).status,
          MdCheckStatus.unknown);
      expect(checks.every((c) => !c.fixable), isTrue);
    });
  });

  group('Linux ip link / ethtool parsers and injection safety', () {
    test('ip link parser keeps only physical wired Ethernet interfaces', () {
      final ifaces = parseLinuxIpLinkOutput(_linuxIpLinkSample);
      expect(ifaces.map((i) => i.name).toList(), ['enp3s0']);
      expect(ifaces.first.isUp, isTrue);
      expect(ifaces.first.macAddress, 'd8:bb:c1:12:34:56');
    });

    test('ethtool parser distinguishes enabled, disabled-fixable, unsupported',
        () {
      final ifaces = parseLinuxIpLinkOutput(_linuxIpLinkSample);

      final okEval = evaluateLinuxTargetChecks(
        interfaces: ifaces,
        ethtoolInfos: [parseEthtoolOutput('enp3s0', _linuxEthtoolEnabled)],
      );
      expect(_findCheck(okEval.checks, MdWakeCheckId.nicMagicPacket).status,
          MdCheckStatus.ok);
      expect(okEval.fixableInterfaces, isEmpty);

      final fixableEval = evaluateLinuxTargetChecks(
        interfaces: ifaces,
        ethtoolInfos: [parseEthtoolOutput('enp3s0', _linuxEthtoolDisabled)],
      );
      final fixableCheck =
          _findCheck(fixableEval.checks, MdWakeCheckId.nicMagicPacket);
      expect(fixableCheck.status, MdCheckStatus.problem);
      expect(fixableCheck.fixable, isTrue);
      expect(fixableCheck.detail, contains('重启后会失效'));
      expect(fixableEval.fixableInterfaces, ['enp3s0']);

      final unsupEval = evaluateLinuxTargetChecks(
        interfaces: ifaces,
        ethtoolInfos: [parseEthtoolOutput('enp3s0', _linuxEthtoolUnsupported)],
      );
      final unsupCheck =
          _findCheck(unsupEval.checks, MdWakeCheckId.nicMagicPacket);
      expect(unsupCheck.status, MdCheckStatus.problem);
      expect(unsupCheck.fixable, isFalse);
      expect(unsupEval.fixableInterfaces, isEmpty);
    });

    test('ethtool permission denied reports unknown and non-fixable', () {
      final info = parseEthtoolOutput(
        'enp3s0',
        'Settings for enp3s0:\n\tLink detected: yes\n',
        stderr:
            'netlink error: Operation not permitted\nCannot get wake-on-lan settings: Operation not permitted',
      );
      expect(info.permissionDenied, isTrue);
      final eval = evaluateLinuxTargetChecks(
        interfaces: const [MdLinuxInterface(name: 'enp3s0', isUp: true)],
        ethtoolInfos: [info],
      );
      final wol = _findCheck(eval.checks, MdWakeCheckId.nicMagicPacket);
      expect(wol.status, MdCheckStatus.unknown);
      expect(wol.fixable, isFalse);
    });

    test('interface validation blocks shell/flag injection', () {
      expect(isValidLinuxIfaceName('enp3s0'), isTrue);
      expect(isValidLinuxIfaceName('eth0'), isTrue);
      expect(isValidLinuxIfaceName('-s'), isFalse);
      expect(isValidLinuxIfaceName('enp3s0;id'), isFalse);
      expect(isValidLinuxIfaceName(r'$(whoami)'), isFalse);
      expect(isValidLinuxIfaceName('eth0\nid'), isFalse);
      expect(isValidLinuxIfaceName('abcdefghijklmnop'), isFalse);

      expect(buildLinuxFixPkexecArgs(['enp3s0']),
          ['ethtool', '-s', 'enp3s0', 'wol', 'g']);
      expect(buildLinuxFixPkexecArgs(['enp3s0; rm -rf /', '-flag']), isNull);
      expect(
        buildLinuxFixPkexecArgs(['enp3s0', 'enp4s0']),
        [
          '/bin/sh',
          '-c',
          r'for i in "$@"; do ethtool -s "$i" wol g || exit 1; done',
          '_',
          'enp3s0',
          'enp4s0',
        ],
      );
    });
  });

  group('MdWakeReadiness controller flows', () {
    test('Windows refresh and fixAll run one elevation then refresh', () async {
      var fixed = false;
      final runner = _FakeCommandRunner((exe, args, timeout) {
        expect(exe, 'powershell');
        final cmd = args.last;
        if (cmd.contains('-Verb RunAs')) {
          fixed = true;
          return const MdCommandResult(exitCode: 0, stdout: '', stderr: '');
        }
        return MdCommandResult(
          exitCode: 0,
          stdout: fixed ? _winAllOkJson : _winProblemsJson,
          stderr: '',
        );
      });

      final readiness = MdWakeReadiness.forTesting(
        runner: runner,
        platform: MdWakePlatform.windows,
      );
      addTearDown(readiness.dispose);

      var notifications = 0;
      readiness.addListener(() => notifications++);

      expect(readiness.manualSteps, isNotEmpty);
      await readiness.refresh();
      expect(readiness.checking, isFalse);
      expect(readiness.hasFixable, isTrue);
      expect(readiness.agentChecks, isEmpty);
      expect(readiness.targetChecks.length, 4);

      final success = await readiness.fixAll();
      expect(success, isTrue);
      expect(readiness.checking, isFalse);
      expect(readiness.hasFixable, isFalse);
      expect(
        readiness.targetChecks.every((c) => c.status == MdCheckStatus.ok),
        isTrue,
      );

      final elevatedCalls = runner.calls
          .where((c) => c.arguments.last.contains('-Verb RunAs'))
          .toList();
      expect(elevatedCalls.length, 1);
      expect(notifications, greaterThanOrEqualTo(4));

      // Calling fixAll again when everything is ok should not re-prompt UAC.
      expect(await readiness.fixAll(), isTrue);
      expect(
        runner.calls
            .where((c) => c.arguments.last.contains('-Verb RunAs'))
            .length,
        1,
      );
    });

    test('macOS fixAll invokes single osascript prompt and returns false on cancel',
        () async {
      final runner = _FakeCommandRunner((exe, args, timeout) {
        if (exe == 'pmset' && args.length == 2) {
          return const MdCommandResult(
            exitCode: 0,
            stdout: _macPmsetCustomProblem,
            stderr: '',
          );
        }
        if (exe == 'pmset') {
          return const MdCommandResult(
            exitCode: 0,
            stdout: 'System-wide power settings:\n SleepDisabled\t0\n',
            stderr: '',
          );
        }
        if (exe == 'osascript') {
          expect(args, macOsFixOsascriptArgs);
          return const MdCommandResult(
            exitCode: 1,
            stdout: '',
            stderr: 'User canceled. (-128)',
          );
        }
        return const MdCommandResult(exitCode: 1, stdout: '', stderr: '');
      });

      final readiness = MdWakeReadiness.forTesting(
        runner: runner,
        platform: MdWakePlatform.macos,
      );
      addTearDown(readiness.dispose);

      await readiness.refresh();
      expect(readiness.targetChecks, isEmpty);
      expect(readiness.agentChecks.length, 3);
      expect(readiness.hasFixable, isTrue);

      final ok = await readiness.fixAll();
      expect(ok, isFalse);
      expect(runner.calls.where((c) => c.executable == 'osascript').length, 1);
    });

    test('Linux fixAll invokes single pkexec ethtool then refreshes', () async {
      var wolEnabled = false;
      final runner = _FakeCommandRunner((exe, args, timeout) {
        if (exe == 'ip') {
          return const MdCommandResult(
            exitCode: 0,
            stdout: _linuxIpLinkSample,
            stderr: '',
          );
        }
        if (exe == 'ethtool') {
          expect(args, ['enp3s0']);
          return MdCommandResult(
            exitCode: 0,
            stdout: wolEnabled ? _linuxEthtoolEnabled : _linuxEthtoolDisabled,
            stderr: '',
          );
        }
        if (exe == 'pkexec') {
          expect(args, ['ethtool', '-s', 'enp3s0', 'wol', 'g']);
          wolEnabled = true;
          return const MdCommandResult(exitCode: 0, stdout: '', stderr: '');
        }
        return const MdCommandResult(exitCode: 1, stdout: '', stderr: '');
      });

      final readiness = MdWakeReadiness.forTesting(
        runner: runner,
        platform: MdWakePlatform.linux,
      );
      addTearDown(readiness.dispose);

      await readiness.refresh();
      expect(readiness.hasFixable, isTrue);

      final ok = await readiness.fixAll();
      expect(ok, isTrue);
      expect(readiness.hasFixable, isFalse);
      expect(runner.calls.where((c) => c.executable == 'pkexec').length, 1);
    });

    test('MdProcessCommandRunner enforces timeout without hanging', () async {
      if (Platform.isWindows) return;
      const runner = MdProcessCommandRunner();
      final res = await runner.run(
        '/bin/sleep',
        const ['5'],
        timeout: const Duration(milliseconds: 150),
      );
      expect(res.timedOut, isTrue);
      expect(res.ok, isFalse);
    });
  });
}
