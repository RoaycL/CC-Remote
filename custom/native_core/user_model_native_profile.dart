  Future<void> _refreshNativeCurrentUser() async {
    if (refreshingUser) return;
    networkError.value = '';
    networkErrorFromServer.value = false;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token.isEmpty) {
      await updateOtherModels();
      return;
    }
    final scope = MdNativeProfile.scope;
    refreshingUser = true;
    try {
      _updateLocalUserInfo();
      final api = await bind.mainGetApiServer();
      if (scope != MdNativeProfile.scope ||
          token != bind.mainGetLocalOption(key: 'access_token')) return;
      unawaited(MdWallpapers.instance.start(token, userName.value, apiServer: api));
      final reply = await MdNativeProfile.request('refresh', scope: scope);
      switch (reply['result']) {
        case 'ok':
          final current = reply['scope'];
          if (current != MdNativeProfile.scope) return;
          await MdWakeAgent.instance.rememberAccount(api, token, userName.value);
          if (current == MdNativeProfile.scope) {
            unawaited(MdWallpapers.instance.start(token, userName.value, apiServer: api));
          }
        case 'stale':
        case 'reset':
          break;
        default:
          networkErrorFromServer.value = reply['result'] == 'server';
          networkError.value = translate('Failed');
      }
    } catch (_) {
      if (scope == MdNativeProfile.scope) networkError.value = translate('Failed');
    } finally {
      refreshingUser = false;
      await updateOtherModels();
    }
  }

  Future<bool> publishNativeProfile(Map<String, dynamic> reply) async {
    if (!MdNativeProfile.enabled) return false;
    if (reply['result'] == 'reset') {
      final authScope = reply['authScope'];
      bool signedOut() => bind.mainGetLocalOption(key: 'access_token').isEmpty &&
          (authScope == null || authScope == MdNativeAuth.scope);
      if (!signedOut()) return false;
      MdWallpapers.instance.stop();
      MdRemoteSessions.instance.resetAccount();
      userName.value = '';
      displayName.value = '';
      avatar.value = '';
      isAdmin.value = false;
      MdServerSettings.instance.accountChanged();
      if (reply['resetOther'] == true) {
        await gFFI.abModel.reset();
        if (signedOut()) await gFFI.groupModel.reset();
      }
      return signedOut();
    }
    final scope = MdNativeProfile.scope;
    if (scope.isEmpty || reply['scope'] != scope) return false;
    final admin = reply['admin'];
    if (admin is bool) isAdmin.value = admin;
    final cache = reply['cache'];
    if (cache is String && cache == bind.mainGetLocalOption(key: 'user_info')) {
      final profile = UserPayload.fromJson(jsonDecode(cache) as Map<String, dynamic>);
      displayName.value = profile.displayName;
      avatar.value = profile.avatar;
      userName.value = profile.name;
    }
    return true;
  }

