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

  Future<Map<String, dynamic>> _request(Map<String, Object?> op) async {
    final form = _form;
    if (form == null) throw RequestException(0, 'Failed');
    final reply = await MdNativeAuth.request(_scope, op, form: form);
    if (_form != form) throw RequestException(0, 'Failed');
    switch (reply['result']) {
      case 'ok':
        return reply;
      case 'http':
        throw RequestException(
            reply['status'] as int, reply['message'] as String);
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
        : {
            'op': 'login',
            'username': request.username,
            'password': request.password
          });
    return _NativeLoginResponse(
      reply['value'] as Map<String, dynamic>,
      _committedUserScope(reply),
    );
  }

  @override
  bool hasToken(LoginResponse response) =>
      response is _NativeLoginResponse && response.committed;

  @override
  Future<void> storeLogin(LoginResponse response, {required bool withUser}) =>
      _bindLogin((response as _NativeLoginResponse).scope);

  String? _committedUserScope(Map<String, dynamic> reply) {
    final account = reply['account'];
    return account is Map && account['admin'] is bool
        ? account['scope'] as String?
        : null;
  }

  Future<void> _bindLogin(String? scope) async {
    if (scope == null || scope != MdNativeAuth.scope) return;
    final api = await bind.mainGetApiServer();
    final token = bind.mainGetLocalOption(key: 'access_token');
    final user = gFFI.userModel.userName.value;
    if (scope != MdNativeAuth.scope) return;
    await MdWakeAgent.instance.rememberAccount(api, token, user);
    if (scope == MdNativeAuth.scope) {
      unawaited(MdWallpapers.instance.start(token, user, apiServer: api));
    }
  }

  @override
  Future<List<dynamic>> loginOptions() async =>
      (await _request({'op': 'loginOptions'}))['value'] as List<dynamic>;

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
  Future<String> oidcResult() async {
    final reply = await _request({'op': 'oidcPoll'});
    await _bindLogin(_committedUserScope(reply));
    return jsonEncode(reply['value']);
  }

  @override
  LoginResponse parseOidc(Map<String, dynamic> body) =>
      _NativeLoginResponse(body, null);

  void reset() {
    final form = _form;
    if (form != null) _form = MdNativeAuth.resetForm(form);
  }

  void dispose() {
    final form = _form;
    _form = null;
    if (form != null) MdNativeAuth.closeForm(form);
  }
}

class _NativeLoginResponse extends LoginResponse {
  _NativeLoginResponse(Map<String, dynamic> value, this.scope)
      : committed = value['committed'] == true,
        super.fromJson(value);

  final String? scope;
  final bool committed;
}
