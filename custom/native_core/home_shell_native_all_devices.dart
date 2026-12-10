typedef _MdNativeAllDevicesPeer = ({
  String id,
  String alias,
  String hostname,
  String platform,
  bool online,
  bool fileTransfer,
  bool? osPasswordSaved,
});

typedef _MdNativeAllDevicesInputs = ({
  String selfId,
  _MdNativeAllDevicesPeer? selfPeer,
  String? accountScope,
  List<_MdNativeAllDevicesPeer> addressBook,
  List<_MdNativeAllDevicesPeer> favorites,
  List<_MdNativeAllDevicesPeer> recent,
  List<_MdNativeAllDevicesPeer> account,
  bool swiftUI,
  bool tipDismissed,
  bool computerOpen,
  bool mobileOpen,
  Map<String, String> labels,
});

class _MdNativeCoreAllDevices {
  static int _lastRevision = 0;
  int _revision = 0;
  _MdNativeAllDevicesInputs? _inputs;
  bool _onPage = false;
  String? _openedPeer;

  void trackRoute(MdNavState? route) {
    if (route?.nav == MdNav.allDevices) {
      _openedPeer = null;
      return;
    }
    _onPage = false;
    if (_openedPeer == null ||
        route?.nav != MdNav.device ||
        route?.deviceId != _openedPeer) {
      _inputs = null;
      _openedPeer = null;
    }
  }

  bool _matches(_MdNativeAllDevicesInputs next) {
    final current = _inputs;
    return current != null &&
        current.selfId == next.selfId &&
        current.selfPeer == next.selfPeer &&
        current.accountScope == next.accountScope &&
        current.swiftUI == next.swiftUI &&
        current.tipDismissed == next.tipDismissed &&
        current.computerOpen == next.computerOpen &&
        current.mobileOpen == next.mobileOpen &&
        listEquals(current.addressBook, next.addressBook) &&
        listEquals(current.favorites, next.favorites) &&
        listEquals(current.recent, next.recent) &&
        listEquals(current.account, next.account) &&
        mapEquals(current.labels, next.labels);
  }

  bool accepts(
    Object? revision,
    _MdNativeAllDevicesInputs live, {
    required bool onPage,
  }) =>
      revision is int &&
      revision == _revision &&
      (!onPage || _onPage) &&
      _matches(live);

  Map<String, Object> report(_MdNativeAllDevicesInputs next) {
    if (!_onPage || !_matches(next)) {
      _inputs = next;
      _revision = ++_lastRevision;
    }
    _onPage = true;
    Map<String, Object?> peer(_MdNativeAllDevicesPeer p) => {
      'id': p.id,
      'alias': p.alias,
      'hostname': p.hostname,
      'platform': p.platform,
      'online': p.online,
      'fileTransfer': p.fileTransfer,
      'osPasswordSaved': p.osPasswordSaved,
    };
    final self = next.selfPeer;
    return {
      'nativeCoreAllDevices': {
        'revision': _revision,
        'payload': {
          'selfId': next.selfId,
          'selfPeer': self == null ? null : peer(self),
          if (next.accountScope != null) ...{
            'signedIn': true,
            'addressBook': next.addressBook.map(peer).toList(),
            'account': next.account.map(peer).toList(),
          },
          'favorites': next.favorites.map(peer).toList(),
          'recent': next.recent.map(peer).toList(),
          'swiftUI': next.swiftUI,
          'persistPreferences': true,
          'tipDismissed': next.tipDismissed,
          'computerOpen': next.computerOpen,
          'mobileOpen': next.mobileOpen,
          'labels': next.labels,
        },
      },
    };
  }

  Map<String, Object> followReport() => _inputs == null
      ? const {}
      : {
          'nativeCoreAllDevices': {'revision': _revision},
        };

  static _MdNativeAllDevicesInputs inputs() {
    final devices = MdDevices.instance;
    final prefs = MdDevicePrefs.instance;
    prefs.enableNativeReadback();
    final selfId = devices.selfId;
    final self = devices.selfPeer();
    final scope = devices.nativeSignedInScope;
    final swiftUI = MdShell.swiftUIPages;
    final savedPasswords = <String, bool>{};
    bool isSelf(Peer p) =>
        scope == null ? isThisDevice(p, selfId: selfId) : p.id == selfId;
    _MdNativeAllDevicesPeer peer(Peer p) => (
      id: p.id,
      alias: p.alias,
      hostname: p.hostname,
      platform: p.platform,
      online: scope == null ? mdPeerOnline(p) : p.online,
      fileTransfer:
          swiftUI && !isSelf(p) && mdToolVisible(p, MdTool.fileTransfer),
      osPasswordSaved:
          swiftUI &&
              p.id.isNotEmpty &&
              !isThisDevice(p, selfId: selfId) &&
              mdOsPasswordSupported(p.platform)
          ? savedPasswords.putIfAbsent(p.id, () => mdHasSavedOsPassword(p.id))
          : null,
    );
    return (
      selfId: selfId,
      selfPeer: self == null ? null : peer(self),
      accountScope: scope,
      addressBook: scope == null
          ? const []
          : devices.nativeAddressBook.map(peer).toList(),
      favorites: devices.favorites.map(peer).toList(),
      recent: devices.recent.map(peer).toList(),
      account: scope == null
          ? const []
          : devices.nativeOwnedDevices.map(peer).toList(),
      swiftUI: swiftUI,
      tipDismissed: prefs.addDeviceBannerDismissed,
      computerOpen: !prefs.isGroupCollapsed(MdDeviceKind.computer),
      mobileOpen: !prefs.isGroupCollapsed(MdDeviceKind.mobile),
      labels: {
        'computer': tr('电脑'),
        'mobile': tr('手机/平板'),
        'unnamed': tr('远程设备'),
        'selfTag': tr('本机'),
        'connect': tr('连接'),
        'online': tr('在线'),
        'offline': tr('离线'),
        'tipTitle': tr('添加你的其他设备'),
        'tipBody': tr('在其他设备上安装 {0} 并登录同一账号，或将常用设备加入收藏，即可快速进行远程控制和文件传输。', [
          mdAppName,
        ]),
        'close': tr('关闭'),
        'emptyTitle': tr('暂无设备'),
        'emptyHint': tr('还没有设备。连接过的设备、收藏和地址簿里的设备会显示在这里。'),
        'fileTransfer': tr('文件传输'),
        'refresh': tr('刷新'),
        'rename': tr('重命名'),
        'info': tr('设备信息'),
        'osPassword': tr('锁屏密码…'),
        'osPasswordSaved': tr('锁屏密码（已保存）'),
        'favorite': tr('收藏设备'),
        'unfavorite': tr('取消收藏'),
        'copy': tr('复制设备 ID'),
        'delete': tr('删除设备'),
      },
    );
  }
}

extension<T extends StatefulWidget> on MdHomeShell<T> {
  Map<String, Object> _nativeAllDevicesReport(MdNav page) {
    if (gFFI.userModel.isLogin &&
        MdDevices.instance.nativeSignedInScope == null)
      return const {};
    return switch (page) {
      MdNav.allDevices =>
        (_nativeCoreAllDevices ??= _MdNativeCoreAllDevices()).report(
          _MdNativeCoreAllDevices.inputs(),
        ),
      MdNav.device => _nativeCoreAllDevices?.followReport() ?? const {},
      _ => const {},
    };
  }

  void _onNativeAllDevicesAction(String? id, Object? value) {
    if (MdHomeShell._nativeCoreOptIn == true &&
        value is Map &&
        value['preferenceReadback'] == true &&
        (id == 'tip' || id == 'group')) {
      MdDevicePrefs.instance.reload();
      return;
    }
    final tracker = _nativeCoreAllDevices;
    if (MdHomeShell._nativeCoreOptIn != true ||
        tracker == null ||
        !shellOn ||
        _liveNativeCoreContext() == null ||
        (gFFI.userModel.isLogin &&
            MdDevices.instance.nativeSignedInScope == null) ||
        value is! Map) {
      return;
    }
    final nav = shellNav;
    final onPage = nav.nav == MdNav.allDevices;
    final target = value['value'];
    final follow = value['follow'] == true;
    final followingOpen =
        id == 'connect' &&
        nav.nav == MdNav.device &&
        target is String &&
        nav.deviceId == target &&
        tracker._openedPeer == target;
    // WinUI's double tap can arrive before or after the single tap opens detail.
    if (!(follow
            ? followingOpen || (isWindows && onPage && id == 'connect')
            : onPage) ||
        !tracker.accepts(
          value['revision'],
          _MdNativeCoreAllDevices.inputs(),
          onPage: onPage,
        )) {
      return;
    }
    if (isWindows && followingOpen) tracker._openedPeer = null;
    mdAllDevicesNativeEvent(context, id, target, (p) {
      tracker._openedPeer = p.id;
      shellGo(MdNavState(MdNav.device, p.id));
    });
  }
}
