typedef _MdNativeAccountInput = ({
  MdLang locale,
  bool hasToken,
  bool disabled,
  String username,
  String name,
  String avatar,
  String? avatarKey,
  String? emailDetail,
  String? initial,
});

class _MdNativeCoreAccount {
  static const changeEvent = 'md_native_core_account_changed';
  static const listener = 'mydesk_native_core_account';
  static int _lastRevision = 0;
  _MdNativeAccountInput? _input;
  Map<String, Object?> _report = const {};

  // An older library leaves the Dart model in control.
  static bool get hasToken =>
      bind.mainGetCommonSync(key: 'md-native-core:has-account-token') != 'false';

  static String? avatarKey(String avatar) {
    final image = mdAvatarImage(avatar);
    return image is MemoryImage ? MdShell.image('avatar', image.bytes) : null;
  }

  void clear() {
    _input = null;
    _report = const {};
  }

  Map<String, Object?> report(Map<String, Object?>? page,
      {required bool hasToken, required String? toolAvatar}) {
    final user = gFFI.userModel;
    final username = user.userName.value;
    final account = page?['kind'] == 'account' ? page : null;
    final handle = account?['handle'];
    final prefix = '@$username · ';
    final detail = handle is String && handle.startsWith(prefix)
        ? handle.substring(prefix.length)
        : null;
    final initial = account?['initial'] as String?;
    final avatar = user.avatar.value;
    final key = account?['avatar'] as String? ?? toolAvatar;
    final input = (
      locale: MdI18n.current,
      hasToken: hasToken,
      disabled: bind.isDisableAccount(),
      username: hasToken ? username : '',
      name: hasToken ? user.displayName.value : '',
      avatar: key == null ? '' : avatar,
      avatarKey: key,
      emailDetail: detail,
      initial: initial,
    );
    if (_input == input) return _report;
    _input = input;
    return _report = {
      'nativeCoreAccount': {
        'revision': ++_lastRevision,
        'payload': {
          'login': tr('登录'),
          'profile': tr('个人中心'),
          'signOut': tr('退出登录'),
          if (key != null) ...{
            'avatarKey': key,
            'avatarDigest': sha256.convert(utf8.encode(avatar)).toString(),
          },
          if (detail != null && initial != null) ...{
            'emailDetail': detail,
            'initial': initial,
          },
        },
      },
    };
  }
}
