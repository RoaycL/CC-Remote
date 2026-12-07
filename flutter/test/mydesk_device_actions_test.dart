import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart'
    show gFFI, initGlobalFFI, isTest, version;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/devices/device_actions.dart';
import 'package:flutter_hbb/mydesk/home.dart';
import 'package:flutter_hbb/mydesk/pages/assist_page.dart';
import 'package:flutter_hbb/mydesk/pages/device_page.dart';
import 'package:flutter_hbb/mydesk/widgets/open_icon.dart';
import 'package:flutter_hbb/mydesk/widgets/sidebar.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';

class _ActionsBinding extends Fake implements RustdeskImpl {
  final local = <String, String>{};
  final peerConfigs = <String, String>{};
  final existingPeers = <String>{};
  final favs = <String>[];
  final lanMacs = <String>{};
  final queriedOnlineBatches = <List<String>>[];
  final removedPeers = <String>[];
  final removedDiscovered = <String>[];
  bool incomingOnly = false;
  int loadLanCount = 0;

  @override
  bool isIncomingOnly({dynamic hint}) => incomingOnly;

  @override
  bool isOutgoingOnly({dynamic hint}) => false;

  @override
  bool mainIsInstalled({dynamic hint}) => false;

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => 'Y';

  @override
  Future<String> mainGetOption({required String key, dynamic hint}) async => '';

  @override
  String mainGetOptionSync({required String key, dynamic hint}) => '';

  @override
  Future<String> mainGetLangs({dynamic hint}) async => '[]';

  @override
  Future<List<String>> mainGetSocks({dynamic hint}) async => [];

  @override
  Future<String> mainGetCommon({required String key, dynamic hint}) async =>
      key == 'is-remote-modify-enabled-by-control-permissions' ? 'true' : '';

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

  @override
  String mainGetCommonSync({required String key, dynamic hint}) =>
      lanMacs.any((id) => key == 'md-wake:has-mac:$id').toString();

  @override
  Future<void> queryOnlines({required List<String> ids, dynamic hint}) async {
    queriedOnlineBatches.add(List<String>.from(ids));
  }

  @override
  Future<List<String>> mainGetFav({dynamic hint}) async => List.of(favs);

  @override
  Future<void> mainStoreFav({required List<String> favs, dynamic hint}) async {
    this.favs
      ..clear()
      ..addAll(favs);
  }

  @override
  Future<bool> mainPeerExists({required String id, dynamic hint}) async =>
      existingPeers.contains(id);

  @override
  Future<void> mainRemovePeer({required String id, dynamic hint}) async {
    removedPeers.add(id);
    existingPeers.remove(id);
  }

  @override
  Future<void> mainRemoveDiscovered({required String id, dynamic hint}) async {
    removedDiscovered.add(id);
  }

  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}

  @override
  Future<void> mainLoadFavPeers({dynamic hint}) async {}

  @override
  Future<void> mainLoadLanPeers({dynamic hint}) async {
    loadLanCount++;
  }

  @override
  String mainGetPeerSync({required String id, dynamic hint}) =>
      peerConfigs[id] ?? '';
}

Peer _peer(
  String id, {
  String platform = kPeerPlatformWindows,
  bool online = true,
  String alias = '',
  String hostname = '',
  String username = '',
  String note = '',
  List<String> tags = const [],
}) {
  return Peer.fromJson({
    'id': id,
    'platform': platform,
    'alias': alias,
    'hostname': hostname,
    'username': username,
    'note': note,
    'tags': tags,
  })
    ..online = online;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final actions = MdDeviceActions.instance;
  late _ActionsBinding binding;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_ActionsBinding());
    await initGlobalFFI();
  });

  tearDownAll(() {
    actions.hostPlatformOverride = null;
    isTest = false;
  });

  setUp(() {
    binding = _ActionsBinding();
    platformFFI.setBindingForTesting(binding);
    actions.hostPlatformOverride = const MdHostPlatform(
      isDesktop: true,
      isWindows: false,
      isIOS: false,
      isWeb: false,
    );
    gFFI.recentPeersModel.peers = [];
    gFFI.favoritePeersModel.peers = [];
    gFFI.lanPeersModel.peers = [];
    gFFI.userModel.userName.value = '';
    gFFI.serverModel.serverId.text = '999 000 111';
    actions.reloadPinned();
  });

  testWidgets(
      'Windows sidebar uses the same weight for online and offline rows',
      (tester) async {
    gFFI.recentPeersModel.peers = [
      Peer.fromJson({'id': '111000001', 'alias': 'Local Mac'})..online = true,
      Peer.fromJson({'id': '111000002', 'alias': '办公室电脑'}),
    ];

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: MdSidebar(
          state: const MdNavState(MdNav.allDevices),
          onNavigate: (_) {},
        ),
      ),
    ));

    TextStyle labelStyle(String label) =>
        tester.widget<Text>(find.text(label)).style!;

    final online = labelStyle('Local Mac');
    final offline = labelStyle('办公室电脑');
    expect(offline.fontWeight, online.fontWeight);
    expect(offline.color, isNot(online.color));
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('showing the verification code keeps the controls in place',
      (tester) async {
    gFFI.serverModel.serverPasswd.text = 'w2yuV7ANB4';
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: AssistPage())),
    );
    await tester.pump(const Duration(milliseconds: 1));
    final share = find.text('复制并分享');
    final initial = tester.getTopLeft(share);
    await tester.tap(find.byIcon(Icons.visibility_outlined));
    await tester.pump();
    expect(find.text('••••••'), findsOneWidget);
    expect(tester.getTopLeft(share), initial);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('the more tools glyph uses the same size as the other tools',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: DevicePage(peer: _peer('101'))),
    ));
    Size iconSize(IconData icon) => tester.getSize(find.descendant(
          of: find.byWidgetPredicate((w) => w is MdOpenIcon && w.icon == icon),
          matching: find.byType(SvgPicture),
        ));
    expect(iconSize(Icons.grid_view_outlined),
        iconSize(Icons.drive_folder_upload_outlined));
  });

  test('tool support matrix across host and peer platforms', () {
    final winPeer = _peer('101', platform: kPeerPlatformWindows, online: true);
    final macPeer = _peer('102', platform: kPeerPlatformMacOS, online: true);
    final linuxPeer = _peer('103', platform: kPeerPlatformLinux, online: true);
    final androidPeer =
        _peer('104', platform: kPeerPlatformAndroid, online: true);
    final iosPeer = _peer('105', platform: 'iOS', online: true);
    final unknownPeer = _peer('106', platform: '', online: true);

    // Windows host
    actions.hostPlatformOverride = const MdHostPlatform(
      isDesktop: true,
      isWindows: true,
      isIOS: false,
      isWeb: false,
    );
    gFFI.lanPeersModel.peers = [winPeer];

    expect(actions.isSupported(winPeer, MdTool.fileTransfer), isTrue);
    expect(actions.isSupported(winPeer, MdTool.viewOnly), isTrue);
    expect(actions.isSupported(winPeer, MdTool.terminal), isTrue);
    expect(actions.isSupported(winPeer, MdTool.terminalAdmin), isTrue);
    expect(actions.isSupported(winPeer, MdTool.portForward), isTrue);
    expect(actions.isSupported(winPeer, MdTool.viewCamera), isTrue);
    expect(actions.isSupported(winPeer, MdTool.rdp), isTrue);
    expect(actions.isSupported(winPeer, MdTool.requestApproval), isTrue);
    expect(actions.isSupported(winPeer, MdTool.wakeOnLan), isTrue);
    expect(actions.isSupported(winPeer, MdTool.createShortcut), isTrue);

    expect(actions.isSupported(macPeer, MdTool.terminalAdmin), isFalse);
    expect(actions.isSupported(macPeer, MdTool.rdp), isFalse);
    expect(actions.isSupported(macPeer, MdTool.portForward), isTrue);
    expect(actions.isSupported(macPeer, MdTool.terminal), isTrue);
    expect(actions.isSupported(macPeer, MdTool.wakeOnLan), isFalse);

    expect(actions.isSupported(linuxPeer, MdTool.portForward), isTrue);
    expect(actions.isSupported(linuxPeer, MdTool.terminal), isTrue);
    expect(actions.isSupported(linuxPeer, MdTool.rdp), isFalse);

    expect(actions.isSupported(androidPeer, MdTool.fileTransfer), isTrue);
    expect(actions.isSupported(androidPeer, MdTool.viewCamera), isTrue);
    expect(actions.isSupported(androidPeer, MdTool.terminal), isTrue);
    expect(actions.isSupported(androidPeer, MdTool.terminalAdmin), isFalse);
    expect(actions.isSupported(androidPeer, MdTool.portForward), isFalse);
    expect(actions.isSupported(androidPeer, MdTool.rdp), isFalse);

    expect(actions.isSupported(iosPeer, MdTool.fileTransfer), isTrue);
    expect(actions.isSupported(iosPeer, MdTool.viewOnly), isTrue);
    expect(actions.isSupported(iosPeer, MdTool.terminal), isTrue);
    expect(actions.isSupported(iosPeer, MdTool.portForward), isFalse);

    expect(actions.isSupported(unknownPeer, MdTool.fileTransfer), isTrue);
    expect(actions.isSupported(unknownPeer, MdTool.portForward), isTrue);
    expect(actions.isSupported(unknownPeer, MdTool.rdp), isFalse);

    for (final peer in [winPeer, macPeer, linuxPeer]) {
      expect(actions.isEnabled(peer, MdTool.restart), isTrue);
      expect(actions.isEnabled(peer, MdTool.shutdown), isTrue);
    }
    for (final peer in [macPeer, iosPeer, androidPeer]) {
      expect(actions.isSupported(peer, MdTool.wakeOnLan), isFalse);
    }
    for (final peer in [iosPeer, androidPeer, unknownPeer]) {
      expect(actions.isSupported(peer, MdTool.restart), isFalse);
      expect(actions.isSupported(peer, MdTool.shutdown), isFalse);
    }

    // macOS / Linux desktop host
    actions.hostPlatformOverride = const MdHostPlatform(
      isDesktop: true,
      isWindows: false,
      isIOS: false,
      isWeb: false,
    );
    expect(actions.isSupported(winPeer, MdTool.rdp), isFalse);
    expect(actions.isSupported(winPeer, MdTool.createShortcut), isFalse);
    expect(actions.isSupported(winPeer, MdTool.portForward), isTrue);
    expect(actions.isSupported(winPeer, MdTool.terminalAdmin), isTrue);
    expect(actions.isSupported(winPeer, MdTool.wakeOnLan), isTrue);

    // iOS host
    actions.hostPlatformOverride = const MdHostPlatform(
      isDesktop: false,
      isWindows: false,
      isIOS: true,
      isWeb: false,
    );
    expect(actions.isSupported(winPeer, MdTool.portForward), isFalse);
    expect(actions.isSupported(winPeer, MdTool.wakeOnLan), isFalse);
    expect(actions.isSupported(winPeer, MdTool.fileTransfer), isTrue);

    // Web host
    actions.hostPlatformOverride = const MdHostPlatform(
      isDesktop: false,
      isWindows: false,
      isIOS: false,
      isWeb: true,
    );
    expect(actions.isSupported(winPeer, MdTool.wakeOnLan), isFalse);
    expect(actions.isSupported(winPeer, MdTool.portForward), isFalse);
    expect(actions.isSupported(winPeer, MdTool.fileTransfer), isTrue);

    // Incoming-only disables outgoing session tools
    actions.hostPlatformOverride = const MdHostPlatform(
      isDesktop: true,
      isWindows: true,
      isIOS: false,
      isWeb: false,
    );
    binding.incomingOnly = true;
    expect(actions.isSupported(winPeer, MdTool.fileTransfer), isFalse);
    expect(actions.isSupported(winPeer, MdTool.rdp), isFalse);
    expect(actions.isSupported(winPeer, MdTool.createShortcut), isFalse);
  });

  test('isEnabled respects online state and needsOnline flag', () {
    final offlineLanPeer =
        _peer('201', platform: kPeerPlatformWindows, online: false);
    gFFI.lanPeersModel.peers = [offlineLanPeer];

    expect(actions.isSupported(offlineLanPeer, MdTool.fileTransfer), isTrue);
    expect(actions.isEnabled(offlineLanPeer, MdTool.fileTransfer), isFalse);
    expect(actions.isEnabled(offlineLanPeer, MdTool.restart), isFalse);
    expect(actions.isEnabled(offlineLanPeer, MdTool.shutdown), isFalse);
    expect(mdWakeAvailable(offlineLanPeer), isFalse);
    binding.lanMacs.add(offlineLanPeer.id);
    expect(actions.isEnabled(offlineLanPeer, MdTool.wakeOnLan), isTrue);

    offlineLanPeer.online = true;
    expect(actions.isEnabled(offlineLanPeer, MdTool.fileTransfer), isTrue);
    expect(mdWakeAvailable(offlineLanPeer), isFalse);
  });

  test('pinned tools persist order, cap at 4, dedupe, and drop unknown ids',
      () async {
    expect(actions.pinned, MdDeviceActions.defaultPinned);

    var notifications = 0;
    void onChanged() => notifications++;
    actions.addListener(onChanged);
    addTearDown(() => actions.removeListener(onChanged));

    await actions.setPinned([
      MdTool.terminal,
      MdTool.wakeOnLan,
      MdTool.terminal, // duplicate
      MdTool.viewCamera,
      MdTool.fileTransfer,
      MdTool.portForward, // exceeds max 4
    ]);
    expect(actions.pinned, [
      MdTool.terminal,
      MdTool.wakeOnLan,
      MdTool.viewCamera,
      MdTool.fileTransfer,
    ]);
    expect(notifications, 1);
    expect(
      jsonDecode(binding.local[MdDeviceActions.pinnedToolsKey]!),
      ['terminal', 'wake_on_lan', 'view_camera', 'file_transfer'],
    );

    // Reload from persisted option containing unknown ids, duplicates, and >4 entries.
    binding.local[MdDeviceActions.pinnedToolsKey] = jsonEncode([
      'bogus_tool',
      'port_forward',
      'rdp',
      'port_forward',
      'unknown_2',
      'view_only',
      'terminal',
      'file_transfer',
    ]);
    actions.reloadPinned();
    expect(actions.pinned, [
      MdTool.portForward,
      MdTool.rdp,
      MdTool.viewOnly,
      MdTool.terminal,
    ]);

    await actions.setPinned([MdTool.restart, MdTool.shutdown, MdTool.viewOnly]);
    actions.reloadPinned();
    expect(actions.pinned, [MdTool.restart, MdTool.shutdown, MdTool.viewOnly]);

    // Explicitly saving an empty list persists as empty rather than reverting to defaults.
    await actions.setPinned(const []);
    actions.reloadPinned();
    expect(actions.pinned, isEmpty);

    // Corrupted JSON falls back safely to defaults.
    binding.local[MdDeviceActions.pinnedToolsKey] = '[{bad json';
    actions.reloadPinned();
    expect(actions.pinned, MdDeviceActions.defaultPinned);
  });

  test('local wake availability, refresh, delete, and info use upstream bindings', () async {
    final lanPeer = _peer('301', platform: kPeerPlatformLinux, online: false);
    final otherPeer =
        _peer('302', platform: kPeerPlatformMacOS, online: true, alias: 'Mac');
    final selfPeer = _peer('999000111', platform: kPeerPlatformMacOS);

    gFFI.lanPeersModel.peers = [lanPeer];
    binding.lanMacs.add(lanPeer.id);

    expect(mdWakeAvailable(lanPeer), isTrue);
    expect(mdWakeAvailable(otherPeer), isFalse);

    await actions.refresh(otherPeer);
    expect(binding.queriedOnlineBatches, [
      ['302']
    ]);

    // Non-removable peers return false.
    expect(await actions.delete(otherPeer), isFalse);
    expect(await actions.delete(selfPeer), isFalse);

    // Removable peer in recent + fav + lan is removed from all local sources.
    binding.existingPeers.add('301');
    binding.favs.add('301');
    gFFI.recentPeersModel.peers = [lanPeer];
    expect(await actions.delete(lanPeer), isTrue);
    expect(binding.removedPeers, ['301']);
    expect(binding.favs, isEmpty);
    expect(binding.removedDiscovered, ['301']);
    expect(binding.loadLanCount, 1);

    // Peer info merges local PeerConfig and exposes version only for this device.
    binding.peerConfigs['302'] = jsonEncode({
      'info': {
        'hostname': 'studio-mac',
        'username': 'alice',
        'platform': 'Mac OS',
      },
      'options': {
        'alias': 'Fallback',
        'rdp_port': '3390',
        'force-always-relay': 'Y',
      },
    });
    final remoteInfo = actions.info(otherPeer);
    expect(remoteInfo.id, '302');
    expect(remoteInfo.alias, 'Mac');
    expect(remoteInfo.hostname, 'studio-mac');
    expect(remoteInfo.username, 'alice');
    expect(remoteInfo.platform, 'Mac OS');
    expect(remoteInfo.rdpPort, '3390');
    expect(remoteInfo.forceAlwaysRelay, isTrue);
    expect(remoteInfo.version, isNull);
    expect(remoteInfo.isSelf, isFalse);

    final prevVersion = version;
    addTearDown(() => version = prevVersion);
    version = '1.5.3';
    final selfInfo = actions.info(selfPeer);
    expect(selfInfo.isSelf, isTrue);
    expect(selfInfo.version, '1.5.3');
  });
}
