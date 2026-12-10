import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/common.dart' show gFFI, initGlobalFFI, isTest;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/devices/device_groups.dart';
import 'package:flutter_test/flutter_test.dart';

class _PrefsBinding extends Fake implements RustdeskImpl {
  final local = <String, String>{};

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableAccount({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      local[key] ?? '';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    local[key] = value;
  }
}

Peer _makePeer(
  String id, {
  String platform = '',
  String alias = '',
  String hostname = '',
  bool online = false,
}) {
  return Peer.fromJson({
    'id': id,
    'platform': platform,
    'alias': alias,
    'hostname': hostname,
  })
    ..online = online;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _PrefsBinding binding;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_PrefsBinding());
    await initGlobalFFI();
  });

  tearDownAll(() => isTest = false);

  setUp(() {
    binding = _PrefsBinding();
    platformFFI.setBindingForTesting(binding);
    gFFI.serverModel.serverId.text = '123 456 789';
    MdDevicePrefs.instance.reload();
  });

  test('mdKindOf classifies platforms into computer or mobile', () {
    expect(
        mdKindOf(_makePeer('1', platform: kPeerPlatformWindows)), MdDeviceKind.computer);
    expect(
        mdKindOf(_makePeer('2', platform: kPeerPlatformMacOS)), MdDeviceKind.computer);
    expect(
        mdKindOf(_makePeer('3', platform: kPeerPlatformLinux)), MdDeviceKind.computer);
    expect(mdKindOf(_makePeer('4', platform: '')), MdDeviceKind.computer);
    expect(mdKindOf(_makePeer('5', platform: 'Helios OS')), MdDeviceKind.computer);

    expect(
        mdKindOf(_makePeer('6', platform: kPeerPlatformAndroid)), MdDeviceKind.mobile);
    expect(mdKindOf(_makePeer('7', platform: 'iOS')), MdDeviceKind.mobile);
    expect(mdKindOf(_makePeer('8', platform: 'iOS 18')), MdDeviceKind.mobile);
    expect(mdKindOf(_makePeer('9', platform: 'iPadOS')), MdDeviceKind.mobile);
  });

  test('groupPeers groups by kind and sorts online first then display name', () {
    final peers = [
      _makePeer('1', platform: kPeerPlatformWindows, hostname: 'Zeta', online: false),
      _makePeer('2', platform: kPeerPlatformMacOS, alias: 'beta', online: true),
      _makePeer('3', platform: kPeerPlatformLinux, hostname: 'Alpha', online: true),
      _makePeer('4', platform: '', hostname: 'aardvark', online: false),
      _makePeer('5', platform: kPeerPlatformAndroid, hostname: 'Pixel', online: false),
      _makePeer('6', platform: 'iOS', alias: 'iPhone', online: true),
      _makePeer('7', platform: kPeerPlatformAndroid, alias: 'galaxy', online: true),
    ];

    final grouped = groupPeers(peers);
    expect(grouped.keys, containsAll(MdDeviceKind.values));
    expect(grouped[MdDeviceKind.computer]!.map((p) => p.id), ['3', '2', '4', '1']);
    expect(grouped[MdDeviceKind.mobile]!.map((p) => p.id), ['7', '6', '5']);
  });

  test('isThisDevice compares normalized IDs against local ID', () {
    expect(isThisDevice(_makePeer('123456789')), isTrue);
    expect(isThisDevice(_makePeer('123 456 789')), isTrue);
    expect(isThisDevice(_makePeer('987654321')), isFalse);
    expect(isThisDevice(_makePeer('555'), selfId: '555'), isTrue);
    expect(isThisDevice(_makePeer('555'), selfId: ''), isFalse);
  });

  test('MdDevicePrefs persists banner dismissed and group collapsed state',
      () async {
    final prefs = MdDevicePrefs.instance;
    var notifications = 0;
    void onChange() => notifications++;
    prefs.addListener(onChange);
    addTearDown(() => prefs.removeListener(onChange));

    expect(prefs.addDeviceBannerDismissed, isFalse);
    expect(prefs.isGroupCollapsed(MdDeviceKind.computer), isFalse);
    expect(prefs.isGroupCollapsed(MdDeviceKind.mobile), isFalse);

    await prefs.setAddDeviceBannerDismissed(true);
    expect(prefs.addDeviceBannerDismissed, isTrue);
    expect(binding.local[MdDevicePrefs.addDeviceBannerDismissedKey], 'Y');
    expect(notifications, 1);

    await prefs.setGroupCollapsed(MdDeviceKind.mobile, true);
    expect(prefs.isGroupCollapsed(MdDeviceKind.mobile), isTrue);
    expect(
      binding.local[MdDevicePrefs.groupCollapsedKey(MdDeviceKind.mobile)],
      'Y',
    );
    expect(notifications, 2);

    await prefs.toggleGroupCollapsed(MdDeviceKind.computer);
    expect(prefs.isGroupCollapsed(MdDeviceKind.computer), isTrue);
    expect(notifications, 3);

    // Reload from persisted local options.
    prefs.reload();
    expect(prefs.addDeviceBannerDismissed, isTrue);
    expect(prefs.isGroupCollapsed(MdDeviceKind.computer), isTrue);
    expect(prefs.isGroupCollapsed(MdDeviceKind.mobile), isTrue);

    await prefs.setAddDeviceBannerDismissed(false);
    await prefs.setGroupCollapsed(MdDeviceKind.mobile, false);
    prefs.reload();
    expect(prefs.addDeviceBannerDismissed, isFalse);
    expect(prefs.isGroupCollapsed(MdDeviceKind.mobile), isFalse);
  });

  test('All Devices preference effects match the Dart fallback', () async {
    final cases = jsonDecode(File(
      '../custom/native_core/all_devices_preference_fixtures.json',
    ).readAsStringSync()) as List;
    final prefs = MdDevicePrefs.instance;
    final tip = MdDevicePrefs.addDeviceBannerDismissedKey;
    final computer = MdDevicePrefs.groupCollapsedKey(MdDeviceKind.computer);
    final mobile = MdDevicePrefs.groupCollapsedKey(MdDeviceKind.mobile);
    for (final fixture in cases) {
      binding.local
        ..clear()
        ..[tip] = fixture['tipDismissed'] == true ? 'Y' : ''
        ..[computer] = fixture['computerOpen'] == true ? '' : 'Y'
        ..[mobile] = fixture['mobileOpen'] == true ? '' : 'Y';
      prefs.reload();
      final before = Map.of(binding.local);
      final action = fixture['action'];
      switch (action['id']) {
        case 'tip' when !prefs.addDeviceBannerDismissed:
          await prefs.setAddDeviceBannerDismissed(true);
        case 'group':
          for (final kind in MdDeviceKind.values) {
            if (kind.name == action['value']) {
              await prefs.toggleGroupCollapsed(kind);
            }
          }
      }
      final changes = [
        for (final entry in binding.local.entries)
          if (before[entry.key] != entry.value)
            {'key': entry.key, 'value': entry.value},
      ];
      expect(changes, fixture['dart'] == null ? [] : [fixture['dart']],
          reason: '$action');
    }
  });
}
