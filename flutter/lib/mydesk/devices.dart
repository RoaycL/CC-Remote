// Aggregates peers from address book (when logged in), favorites and recents
// into one de-duplicated "my devices" list, and keeps online state fresh.
import 'dart:async';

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

  void start() {
    if (_started) return;
    _started = true;
    gFFI.recentPeersModel.addListener(_changed);
    gFFI.favoritePeersModel.addListener(_changed);
    _abSub = gFFI.abModel.currentAbPeers.listen((_) => _changed());
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
    _queryOnlines();
    _onlineTimer =
        Timer.periodic(const Duration(seconds: 20), (_) => _queryOnlines());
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
    gFFI.recentPeersModel.removeListener(_changed);
    gFFI.favoritePeersModel.removeListener(_changed);
    super.dispose();
  }
}
