extension _MdHomeTopBar<T extends StatefulWidget> on MdHomeShell<T> {
  static Map<String, Object?> inputs(
      String title, Peer? peer, {String? toolAvatar}) {
    return {
      'locale': MdI18n.current.name,
      if (MdUiStyle.instance.selected != null) 'uiStyle': MdUiStyle.instance.selected,
      if (peer != null) 'copyPeerId': formatID(peer.id),
      'title': title,
      if (isMacOS)
        'windowTitle': MdI18n.current == MdLang.zhCN ? getWindowName() : mdAppName,
      if (isWindows) 'captions': {'minimize': tr('最小化'), 'close': tr('关闭')},
      if (peer != null)
        'peer': {
          'online': mdPeerOnline(peer),
          'dim': !peer.online,
          'favorite': MdDevices.instance.isFavorite(peer.id),
          if (!isThisDevice(peer) && mdOsPasswordSupported(peer.platform))
            'osPasswordSaved': mdHasSavedOsPassword(peer.id),
        },
      'account': {
        'login': tr('登录'),
        'profile': tr('个人中心'),
        'signOut': tr('退出登录'),
        if (toolAvatar != null) ...{
          'avatarKey': toolAvatar,
          'avatarDigest': sha256.convert(utf8.encode(gFFI.userModel.avatar.value)).toString(),
        },
      },
      'lockAvailable': MdAppLock.instance.available,
      'updatePending': mdUpdatePending,
      'labels': {
        'refreshDevices': tr('刷新设备'),
        'menu': tr('菜单'),
        'settings': tr('设置'),
        'server': tr('服务器设置'),
        'lock': tr('安全锁定'),
        'update': tr('检查更新'),
        'newVersion': tr('新版本'),
        'about': tr('关于'),
        'online': tr('在线'),
        'offline': tr('离线'),
        'more': tr('更多操作'),
        'refresh': tr('刷新'),
        'rename': tr('重命名'),
        'info': tr('设备信息'),
        'osPassword': tr('锁屏密码…'),
        'osPasswordSaved': tr('锁屏密码（已保存）'),
        'addFavorite': tr('收藏设备'),
        'removeFavorite': tr('取消收藏'),
        'copy': tr('复制设备 ID'),
        'delete': tr('删除设备'),
      },
    };
  }

  String _topBarInstance(Peer? peer, bool hasToken) {
    final user = gFFI.userModel;
    return jsonEncode([
      MdI18n.current.name,
      peer?.id,
      hasToken,
      bind.isDisableAccount(),
      MdDevices.instance.nativeSignedInScope,
      if (hasToken) user.accountLabelWithHandle,
    ]);
  }

  void _reportNativeTopBar(Map<String, Object?> report,
      String title, Peer? peer, bool hasToken, String? toolAvatar) {
    if (!_nativePresentationEligible || shellFullWindow) return;
    _nativeTopBarAvatar = toolAvatar;
    (_nativeCoreTopBar ??= _MdNativePresentation()).report(
      report, 'nativeCoreTopBar',
      inputs(title, peer, toolAvatar: toolAvatar),
      instance: _topBarInstance(peer, hasToken),
    );
  }

  Future<void> _onNativeTopBarAction(String? id, Object? event) async {
    if (id == null || event is! Map) return;
    final revision = event['revision'];
    final choice = event['value'];
    if (choice != null && choice is! int) return;

    Peer? peer;
    bool current() {
      if (!mounted || !_nativePresentationEligible || !shellOn ||
          shellFullWindow || _nativeCoreTopBar?.revision != revision) {
        return false;
      }
      final hasToken = _MdNativeCoreAccount.hasToken;
      final nav = _nativeShellNav(hasAccountToken: hasToken);
      final page = mdHomePage(nav);
      final native = shellNativePage(nav);
      peer = isWindows && !native ? null : page.peer;
      final title = isWindows && !native && page.page == MdNav.device
          ? '' : page.title;
      return _nativeCoreTopBar?.accepts(
        revision, inputs(title, peer, toolAvatar: _nativeTopBarAvatar),
        instance: _topBarInstance(peer, hasToken),
      ) == true;
    }

    if (!current()) return;
    if (id != 'peerMenu') {
      await _onTool(id, choice as int?, stillCurrent: current);
      return;
    }
    final target = peer;
    if (target == null || choice is! int) return;
    final items = mdPeerMenuItems(target);
    if (choice < 0 || choice >= items.length || !items[choice].enabled) return;
    await mdPeerMenuRun(context, target, items[choice].value,
        () => shellGo(const MdNavState(MdNav.allDevices)));
    shellChanged();
  }
}
