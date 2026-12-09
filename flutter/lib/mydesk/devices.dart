// Aggregates peers from the account, address book, favorites and recents
// into one de-duplicated "my devices" list, and keeps online state fresh.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart' show RequestException;
import 'package:flutter_hbb/models/platform_model.dart';

import 'account/profile.dart' show MdProfile;
import 'account_devices.dart';
import 'devices/device_info_sync.dart';
import 'devices/device_names.dart';
import 'i18n/i18n.dart';
import 'sync/account_events.dart';
export 'devices/device_groups.dart' show MdDeviceKind, mdKindOf;

IconData mdPlatformIcon(Peer p) {
  final s = p.platform.toLowerCase();
  if (s.contains('mac')) return Icons.apple;
  if (s.contains('ios')) return Icons.phone_iphone;
  if (s.contains('android')) return Icons.android;
  if (s.contains('linux')) return Icons.terminal;
  return Icons.window;
}

String mdDisplayName(Peer p) {
  if (p.alias.isNotEmpty) return p.alias;
  if (p.hostname.isNotEmpty) return p.hostname;
  return tr('远程设备');
}

class MdDevices extends ChangeNotifier {
  static final MdDevices instance = MdDevices._();
  MdDevices._();

  bool _started = false;
  bool _pullingAccount = false;
  bool _pendingAccountRefresh = false;
  Timer? _onlineTimer;
  Timer? _accountRetry;
  StreamSubscription<String>? _accountSub;
  Map<String, Peer> _accountPeers = {};
  String _lastSelfId = '';
  static const _onlineEvent = 'callback_query_onlines';
  static const _onlineListener = 'mydesk_devices';

  void start() {
    if (_started) return;
    _started = true;
    _accountPeers.clear();
    _lastSelfId = selfId;
    gFFI.serverModel.addListener(_onServerChanged);
    gFFI.recentPeersModel.addListener(_changed);
    gFFI.favoritePeersModel.addListener(_changed);
    gFFI.abModel.peersModel.addListener(_changed);
    gFFI.lanPeersModel.addListener(_changed);
    MdDeviceNames.instance.addListener(_changed);
    MdAccountEvents.instance.start();
    _accountSub = gFFI.userModel.userName.listen((username) {
      _accountRetry?.cancel();
      _accountPeers.clear();
      MdDeviceNames.instance.resetAccount();
      _changed();
      if (username.isEmpty) return;
      if (bind.mainGetLocalOption(key: 'access_token').isEmpty) {
        // Password login publishes the username before storing the token.
        _accountRetry = Timer(const Duration(milliseconds: 300), () {
          unawaited(refreshAccount());
        });
      } else {
        unawaited(refreshAccount());
      }
    });
    platformFFI.registerEventHandler(_onlineEvent, _onlineListener,
        (event) async {
      _updateAccountOnline(event);
    });
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
    if (!isWeb && !isTest) bind.mainLoadLanPeers();
    _queryOnlines();
    unawaited(refreshAccount());
    // The native worker holds the last presence snapshot open on supported servers.
    // The account feed pushes device-list changes ('devices'); while it is
    // up the list refresh is a 5-minute fallback (20 s without it).
    var ticks = 0;
    _onlineTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      _queryOnlines();
      if (++ticks >= (MdAccountEvents.instance.healthy ? 600 : 40)) {
        ticks = 0;
        unawaited(refreshAccount());
      }
    });
  }

  void _onServerChanged() {
    final cur = selfId;
    if (cur != _lastSelfId) {
      _lastSelfId = cur;
      notifyListeners();
    }
  }

  void refresh() {
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
    if (!isWeb && !isTest) bind.mainLoadLanPeers();
    _queryOnlines();
    unawaited(refreshAccount());
  }

  Future<void> refreshAccount() async {
    if (!_started) return;
    unawaited(MdDeviceNames.instance.pull());
    if (!gFFI.userModel.isLogin) return;
    if (_pullingAccount) {
      _pendingAccountRefresh = true;
      return;
    }
    final username = gFFI.userModel.userName.value;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token.isEmpty) return;
    _accountRetry?.cancel();
    final headers = getHttpHeaders();
    bool isCurrentSession() =>
        _started &&
        username == gFFI.userModel.userName.value &&
        token == bind.mainGetLocalOption(key: 'access_token');

    _pullingAccount = true;
    try {
      final server = await bind.mainGetApiServer();
      if (server.isEmpty) return;
      final specsBefore = mdAccountDeviceSpecs;
      final peers = await fetchMdAccountDevices(
          apiServer: server, username: username, headers: headers);
      if (!isCurrentSession()) return;
      unawaited(MdProfile.sync());
      unawaited(_adoptLocalNames(peers));
      unawaited(MdDeviceInfo.instance.sync(selfId));
      if (!mapEquals(specsBefore, mdAccountDeviceSpecs)) _changed();
      if (peers.length == _accountPeers.length &&
          peers.values.every((p) => _accountPeers[p.id]?.equal(p) == true)) {
        return;
      }
      for (final peer in peers.values) {
        peer.online = _accountPeers[peer.id]?.online ?? false;
      }
      _accountPeers = peers;
      _changed();
      _queryOnlines();
      _announce(username);
    } catch (error) {
      if (error is RequestException && error.statusCode == 401) {
        if (isCurrentSession()) gFFI.userModel.refreshCurrentUser();
      } else {
        debugPrint('Unable to refresh MyDesk account devices');
      }
    } finally {
      _pullingAccount = false;
      if (_pendingAccountRefresh) {
        _pendingAccountRefresh = false;
        unawaited(refreshAccount());
      }
    }
  }

  String? _announced;

  /// Once per sign-in (and app start): this device may be new to the list,
  /// or changed version/name; let the account's other devices refetch.
  void _announce(String username) {
    if (_announced == username) return;
    _announced = username;
    Future.delayed(const Duration(seconds: 5), () {
      if (_started && gFFI.userModel.userName.value == username) {
        mdAccountEventsBump('devices');
      }
    });
  }

  void _updateAccountOnline(Map<String, dynamic> event) {
    var changed = false;
    void update(String field, bool online) {
      for (final id in (event[field] as String).split(',')) {
        final peer = _accountPeers[id];
        if (peer != null && peer.online != online) {
          peer.online = online;
          changed = true;
        }
      }
    }

    update('onlines', true);
    update('offlines', false);
    if (changed) _changed();
  }

  void _changed() => notifyListeners();

  /// The account server's own record of [id] (hostname, user, login name).
  Peer? accountPeer(String id) => _accountPeers[id];

  static const _adoptedKey = 'mydesk-adopted-device-names';

  /// Names given before renames were synced live only on the device that
  /// gave them. Publish each one once so every device shows the same name;
  /// after that the account-wide name is the only source.
  Future<void> _adoptLocalNames(Map<String, Peer> peers) async {
    final adopted =
        bind.mainGetLocalOption(key: _adoptedKey).split(',').toSet();
    if (peers.keys.every(adopted.contains)) return;
    if (!await MdDeviceNames.instance.pull()) return;
    var changed = false;
    for (final peer in peers.values) {
      if (adopted.contains(peer.id)) continue;
      adopted.add(peer.id);
      changed = true;
      if (MdDeviceNames.instance.nameOf(peer.id) != null) continue;
      var alias = gFFI.abModel.find(peer.id)?.alias ?? '';
      if (alias.isEmpty) {
        alias = await bind.mainGetPeerOption(id: peer.id, key: 'alias');
      }
      alias = alias.trim();
      if (alias.isEmpty || alias == peer.hostname) continue;
      await MdDeviceNames.instance.push(peer.id, alias);
    }
    if (changed) {
      adopted.remove('');
      await bind.mainSetLocalOption(key: _adoptedKey, value: adopted.join(','));
    }
  }

  Peer _withAlias(Peer peer, [String? fallback]) {
    final alias = MdDeviceNames.instance.nameOf(peer.id) ?? fallback;
    return alias == null ? peer : (Peer.copy(peer)..alias = alias);
  }

  Iterable<Peer> get accountPeers {
    final username = gFFI.userModel.userName.value;
    final peers =
        _accountPeers.values.where((peer) => peer.loginName == username);
    if (peers.isEmpty) return peers;
    final aliases = <String, String>{};
    for (final source in [
      gFFI.abModel.currentAbPeers,
      gFFI.favoritePeersModel.peers,
      gFFI.recentPeersModel.peers,
    ]) {
      for (final peer in source) {
        if (peer.alias.isNotEmpty) {
          aliases.putIfAbsent(peer.id, () => peer.alias);
        }
      }
    }
    return peers.map((peer) => _withAlias(peer, aliases[peer.id]));
  }

  void _queryOnlines() {
    final ids = all.map((e) => e.id).toSet().toList(growable: false)..sort();
    if (ids.isNotEmpty) bind.queryOnlines(ids: ids);
  }

  /// Keep address-book credentials and local aliases for duplicate IDs.
  List<Peer> get all {
    final seen = <String>{};
    final out = <Peer>[];
    void addAll(Iterable<Peer> list) {
      for (final p in list) {
        if (p.id.isEmpty || seen.contains(p.id)) continue;
        seen.add(p.id);
        out.add(_withAlias(p));
      }
    }

    final loggedIn = gFFI.userModel.isLogin;
    if (loggedIn) addAll(gFFI.abModel.currentAbPeers);
    addAll(gFFI.favoritePeersModel.peers);
    addAll(gFFI.recentPeersModel.peers);
    if (loggedIn) addAll(_accountPeers.values);
    return out;
  }

  /// Online devices first, then the rest; stable within each group.
  /// 侧栏「我的设备」不列本机（能看不能控，放这里没意义），本机只在「全部设备」里出现。
  List<Peer> get sidebar {
    final me = selfId;
    final list = all.where((p) => me.isEmpty || p.id != me).toList();
    return [
      ...list.where((p) => p.online),
      ...list.where((p) => !p.online),
    ];
  }

  List<Peer> get favorites =>
      gFFI.favoritePeersModel.peers.map(_withAlias).toList();

  bool isFavorite(String id) =>
      gFFI.favoritePeersModel.peers.any((p) => p.id == id);

  Future<bool> toggleFavorite(String id) async {
    final favs = (await bind.mainGetFav()).toList();
    final added = !favs.contains(id);
    if (added) {
      favs.add(id);
    } else {
      favs.remove(id);
    }
    await bind.mainStoreFav(favs: favs);
    await bind.mainLoadFavPeers();
    notifyListeners();
    return added;
  }

  Future<void> removePeer(String id) async {
    await bind.mainRemovePeer(id: id);
    final favs = (await bind.mainGetFav()).toList();
    if (favs.remove(id)) {
      await bind.mainStoreFav(favs: favs);
    }
    refresh();
  }

  String get selfId {
    try {
      return gFFI.serverModel.serverId.text.replaceAll(' ', '');
    } catch (_) {
      return '';
    }
  }

  Peer? selfPeer() {
    final id = selfId;
    if (id.isEmpty) return null;
    String host = tr('本机');
    String platform = 'Windows';
    try {
      if (Platform.localHostname.isNotEmpty) {
        host = Platform.localHostname.replaceAll(RegExp(r'\.local$'), '');
      }
      if (Platform.isMacOS) {
        platform = 'Mac OS';
      } else if (Platform.isLinux) {
        platform = 'Linux';
      } else if (Platform.isWindows) {
        platform = 'Windows';
      }
    } catch (_) {}
    final p = Peer(
      id: id,
      hash: '',
      password: '',
      username: '',
      hostname: host,
      platform: platform,
      alias: '',
      tags: const [],
      forceAlwaysRelay: false,
      rdpPort: '',
      rdpUsername: '',
      loginName: '',
      device_group_name: '',
      note: '',
    );
    p.online = true;
    return _withAlias(p);
  }

  Peer? byId(String id) {
    for (final p in all) {
      if (p.id == id) return p;
    }
    return id == selfId ? selfPeer() : null;
  }

  void stop() {
    if (!_started) return;
    _started = false;
    _pendingAccountRefresh = false;
    _onlineTimer?.cancel();
    _onlineTimer = null;
    _accountRetry?.cancel();
    _accountRetry = null;
    _accountSub?.cancel();
    _accountSub = null;
    platformFFI.unregisterEventHandler(_onlineEvent, _onlineListener);
    MdDeviceNames.instance.removeListener(_changed);
    MdDeviceNames.instance.resetAccount();
    gFFI.abModel.peersModel.removeListener(_changed);
    gFFI.lanPeersModel.removeListener(_changed);
    gFFI.serverModel.removeListener(_onServerChanged);
    gFFI.recentPeersModel.removeListener(_changed);
    gFFI.favoritePeersModel.removeListener(_changed);
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
