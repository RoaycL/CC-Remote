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
  static int _lastRevision = 0;
  _MdNativeAccountInput? _input;
  Map<String, Object?> _report = const {};

  void clear() {
    _input = null;
    _report = const {};
  }

  Map<String, Object?> report(Map<String, Object?>? page) {
    final user = gFFI.userModel;
    final username = user.userName.value;
    final disabled = bind.isDisableAccount();
    final handle =
        page != null && page['kind'] == 'account' ? page['handle'] : null;
    final prefix = '@$username · ';
    final detail = handle is String && handle.startsWith(prefix)
        ? handle.substring(prefix.length)
        : null;
    final initial = page?['initial'] as String?;
    final avatar = user.avatar.value;
    final image = detail != null || (!disabled && username.trim().isNotEmpty)
        ? mdAvatarImage(avatar)
        : null;
    final key =
        image is MemoryImage ? MdShell.image('avatar', image.bytes) : null;
    final input = (
      locale: MdI18n.current,
      // Login can update the Dart model before it stores the token.
      hasToken: bind.mainGetLocalOption(key: 'access_token').isNotEmpty,
      disabled: disabled,
      username: username,
      name: user.displayName.value,
      avatar: avatar,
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
