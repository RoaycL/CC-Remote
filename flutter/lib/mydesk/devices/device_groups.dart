import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../devices.dart';

enum MdDeviceKind { computer, mobile }

final _iosPlatformPattern = RegExp(r'(^|[^a-z])ios($|[^a-z])');

MdDeviceKind mdKindOf(Peer p) {
  final s = p.platform.trim().toLowerCase();
  if (s.contains('android') ||
      _iosPlatformPattern.hasMatch(s) ||
      s.contains('iphone') ||
      s.contains('ipad')) {
    return MdDeviceKind.mobile;
  }
  return MdDeviceKind.computer;
}

bool isThisDevice(Peer p, {String? selfId}) {
  final local = (selfId ?? MdDevices.instance.selfId).replaceAll(' ', '');
  if (local.isEmpty) return false;
  return p.id.replaceAll(' ', '') == local;
}

Map<MdDeviceKind, List<Peer>> groupPeers(Iterable<Peer> peers) {
  final grouped = <MdDeviceKind, List<Peer>>{
    MdDeviceKind.computer: <Peer>[],
    MdDeviceKind.mobile: <Peer>[],
  };
  for (final peer in peers) {
    grouped[mdKindOf(peer)]!.add(peer);
  }
  int comparePeers(Peer a, Peer b) {
    if (a.online != b.online) return a.online ? -1 : 1;
    final nameA = mdDisplayName(a);
    final nameB = mdDisplayName(b);
    final lowerCmp = nameA.toLowerCase().compareTo(nameB.toLowerCase());
    if (lowerCmp != 0) return lowerCmp;
    final exactCmp = nameA.compareTo(nameB);
    if (exactCmp != 0) return exactCmp;
    return a.id.compareTo(b.id);
  }

  for (final list in grouped.values) {
    list.sort(comparePeers);
  }
  return grouped;
}

class MdDevicePrefs extends ChangeNotifier {
  MdDevicePrefs._();

  static final MdDevicePrefs instance = MdDevicePrefs._();

  static const addDeviceBannerDismissedKey =
      'mydesk-add-device-banner-dismissed';
  static const groupCollapsedKeyPrefix = 'mydesk-device-group-collapsed-';

  bool _loaded = false;
  bool _addDeviceBannerDismissed = false;
  final Map<MdDeviceKind, bool> _collapsed = {
    for (final kind in MdDeviceKind.values) kind: false,
  };

  static String groupCollapsedKey(MdDeviceKind kind) =>
      '$groupCollapsedKeyPrefix${kind.name}';

  void _ensureLoaded() {
    if (_loaded) return;
    _readFromStorage();
  }

  void _readFromStorage() {
    _loaded = true;
    _addDeviceBannerDismissed =
        bind.mainGetLocalOption(key: addDeviceBannerDismissedKey) == 'Y';
    for (final kind in MdDeviceKind.values) {
      _collapsed[kind] =
          bind.mainGetLocalOption(key: groupCollapsedKey(kind)) == 'Y';
    }
  }

  void reload() {
    _readFromStorage();
    notifyListeners();
  }

  bool get addDeviceBannerDismissed {
    _ensureLoaded();
    return _addDeviceBannerDismissed;
  }

  Future<void> setAddDeviceBannerDismissed(bool dismissed) async {
    _ensureLoaded();
    await bind.mainSetLocalOption(
      key: addDeviceBannerDismissedKey,
      value: dismissed ? 'Y' : '',
    );
    if (_addDeviceBannerDismissed != dismissed) {
      _addDeviceBannerDismissed = dismissed;
      notifyListeners();
    }
  }

  bool isGroupCollapsed(MdDeviceKind kind) {
    _ensureLoaded();
    return _collapsed[kind] ?? false;
  }

  Future<void> setGroupCollapsed(MdDeviceKind kind, bool collapsed) async {
    _ensureLoaded();
    await bind.mainSetLocalOption(
      key: groupCollapsedKey(kind),
      value: collapsed ? 'Y' : '',
    );
    if (_collapsed[kind] != collapsed) {
      _collapsed[kind] = collapsed;
      notifyListeners();
    }
  }

  Future<void> toggleGroupCollapsed(MdDeviceKind kind) =>
      setGroupCollapsed(kind, !isGroupCollapsed(kind));
}
