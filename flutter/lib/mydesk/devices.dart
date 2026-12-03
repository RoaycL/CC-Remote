// Aggregates peers from address book (when logged in), favorites and recents
// into one de-duplicated "my devices" list, and keeps online state fresh.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

enum MdDeviceKind { computer, mobile }

MdDeviceKind mdKindOf(Peer p) {
  final s = p.platform.toLowerCase();
  if (s.contains('android') || s.contains('ios')) return MdDeviceKind.mobile;
  return MdDeviceKind.computer;
}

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
  return p.id;
}

class MdDevices extends ChangeNotifier {
  static final MdDevices instance = MdDevices._();
  MdDevices._();

  bool _started = false;
  Timer? _onlineTimer;
  StreamSubscription? _abSub;
  String _lastSelfId = '';

  void start() {
    if (_started) return;
    _started = true;
    _lastSelfId = selfId;
    gFFI.serverModel.addListener(_onServerChanged);
    gFFI.recentPeersModel.addListener(_changed);
    gFFI.favoritePeersModel.addListener(_changed);
    _abSub = gFFI.abModel.currentAbPeers.listen((_) => _changed());
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
    _queryOnlines();
    _onlineTimer =
        Timer.periodic(const Duration(seconds: 20), (_) => _queryOnlines());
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
    _queryOnlines();
  }

  void _changed() => notifyListeners();

  void _queryOnlines() {
    final ids = all.map((e) => e.id).toSet().toList(growable: false);
    if (ids.isNotEmpty) bind.queryOnlines(ids: ids);
  }

  /// Address book first, then favorites, then recents; first occurrence wins.
  List<Peer> get all {
    final seen = <String>{};
    final out = <Peer>[];
    void addAll(Iterable<Peer> list) {
      for (final p in list) {
        if (p.id.isEmpty || seen.contains(p.id)) continue;
        seen.add(p.id);
        out.add(p);
      }
    }

    addAll(gFFI.abModel.currentAbPeers);
    addAll(gFFI.favoritePeersModel.peers);
    addAll(gFFI.recentPeersModel.peers);
    return out;
  }

  /// Online devices first, then the rest; stable within each group.
  List<Peer> get sidebar {
    final list = all;
    return [
      ...list.where((p) => p.online),
      ...list.where((p) => !p.online),
    ];
  }

  List<Peer> get favorites => gFFI.favoritePeersModel.peers.toList();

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

  Future<void> renamePeer(String id, String alias) async {
    await bind.mainSetPeerAlias(id: id, alias: alias);
    refresh();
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
    String host = '本机';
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
    return p;
  }

  Peer? byId(String id) {
    for (final p in all) {
      if (p.id == id) return p;
    }
    return null;
  }

  @override
  void dispose() {
    _onlineTimer?.cancel();
    _abSub?.cancel();
    gFFI.serverModel.removeListener(_onServerChanged);
    gFFI.recentPeersModel.removeListener(_changed);
    gFFI.favoritePeersModel.removeListener(_changed);
    super.dispose();
  }
}
