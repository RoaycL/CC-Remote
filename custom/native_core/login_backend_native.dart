part of 'md_login_controller.dart';

class _NativeLoginBackend extends MdLoginBackend {
  _NativeLoginBackend(this._form, this._scope);

  int? _form;
  final String _scope;

  static MdLoginBackend create() {
    if (MdNativeAuth.enabled) {
      final scope = MdNativeAuth.scope;
      final form = MdNativeAuth.openForm();
      if (form != null) return _NativeLoginBackend(form, scope);
    }
    return const MdLoginBackend();
  }

  Future<Object?> _request(Map<String, Object?> op) async {
    final form = _form;
    if (form == null) throw RequestException(0, 'Failed');
    final reply = await MdNativeAuth.request(_scope, op, form: form);
    switch (reply['result']) {
      case 'ok':
        return reply['value'];
      case 'http':
        throw RequestException(reply['status'] as int, reply['message'] as String);
      case 'badResponse':
        final status = reply['status'] as int;
        if (status != 200 && op['op'] != 'loginOptions') {
          showToast('HTTP $status');
        }
        throw const FormatException('Invalid auth response');
      default:
        throw RequestException(0, 'Failed');
    }
  }

  @override
  Future<LoginResponse> login(LoginRequest request) async {
    final reply = await _request(request.type == HttpType.kAuthReqTypeEmailCode
        ? {'op': 'verify', 'code': request.verificationCode}
        : {'op': 'login', 'username': request.username, 'password': request.password});
    return LoginResponse.fromJson(reply as Map<String, dynamic>);
  }

  @override
  bool hasToken(LoginResponse response) =>
      response.type == HttpType.kAuthResTypeToken;

  @override
  Future<void> storeLogin(LoginResponse response, {required bool withUser}) async {
    final token = bind.mainGetLocalOption(key: 'access_token');
    final user = gFFI.userModel.userName.value;
    await MdWakeAgent.instance.rememberLogin(token, user);
    if (token == bind.mainGetLocalOption(key: 'access_token')) {
      unawaited(MdWallpapers.instance.start(token, user));
    }
  }

  @override
  Future<List<dynamic>> loginOptions() async =>
      await _request({'op': 'loginOptions'}) as List<dynamic>;

  @override
  Future<void> startOidc(String provider) async {
    await _request({'op': 'oidcStart', 'provider': provider});
  }

  @override
  Future<void> cancelOidc() async {
    final form = _form;
    if (form != null) MdNativeAuth.cancelOidc(form);
  }

  @override
  Future<String> oidcResult() async => jsonEncode(await _request({'op': 'oidcPoll'}));

  @override
  LoginResponse parseOidc(Map<String, dynamic> body) => LoginResponse.fromJson(body);

  void clearVerification() {
    if (_form == null) return;
    dispose();
    _form = MdNativeAuth.openForm();
  }

  void dispose() {
    final form = _form;
    _form = null;
    if (form != null) MdNativeAuth.closeForm(form);
  }
}
