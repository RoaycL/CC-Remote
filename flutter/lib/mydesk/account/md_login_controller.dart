import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart' show gFFI, isWeb, translate;
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/consts.dart' show kOptionHideAccountPasswordLogin;
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:url_launcher/url_launcher.dart';

import '../devices.dart';
import '../i18n/i18n.dart';
import 'register_model.dart';

enum MdLoginMode { login, register }

enum MdLoginStep { emailCode, twoFactor }

class MdLoginBackend {
  const MdLoginBackend();

  bool get passwordLoginEnabled =>
      bind.mainGetBuildinOption(key: kOptionHideAccountPasswordLogin) != 'Y';

  String get initialUsername => UserModel.getLocalUserInfo()?['name'] ?? '';

  Future<LoginResponse> login(LoginRequest request) async {
    request.id = await bind.mainGetMyId();
    request.uuid = await bind.mainGetUuid();
    return gFFI.userModel.login(request);
  }

  Future<void> storeLogin(LoginResponse response,
      {required bool withUser}) async {
    final token = response.access_token;
    if (token == null) return;
    await bind.mainSetLocalOption(key: 'access_token', value: token);
    if (withUser) {
      await bind.mainSetLocalOption(
          key: 'user_info', value: jsonEncode(response.user ?? {}));
    }
  }

  Future<List<dynamic>> loginOptions() => UserModel.queryOidcLoginOptions();
  Future<void> startOidc(String provider) =>
      bind.mainAccountAuth(op: provider, rememberMe: true);
  Future<void> cancelOidc() => bind.mainAccountAuthCancel();
  Future<String> oidcResult() => bind.mainAccountAuthResult();
  LoginResponse parseOidc(Map<String, dynamic> body) =>
      gFFI.userModel.getLoginResponseFromAuthBody(body);

  Future<bool> openBrowser(String url) =>
      launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);

  Future<void> refreshAccount() async {
    await UserModel.updateOtherModels();
    await MdDevices.instance.refreshAccount();
  }
}

class MdLoginController extends ChangeNotifier {
  MdLoginController({
    this.mode = MdLoginMode.login,
    bool? passwordLoginEnabled,
    String? initialUsername,
    MdLoginBackend backend = const MdLoginBackend(),
    MdRegisterModel? registration,
    String Function(String) translateMessage = translate,
    // Flutter dialogs refresh after closing, including on some cancel paths.
    this.refreshAfterLogin = true,
  })  : passwordLoginEnabled = passwordLoginEnabled ??
            (mode == MdLoginMode.login && backend.passwordLoginEnabled),
        _initialUsername = initialUsername ??
            (mode == MdLoginMode.login ? backend.initialUsername : ''),
        _backend = backend,
        _translate = translateMessage,
        _registration = mode == MdLoginMode.register
            ? registration ?? MdRegisterModel()
            : null {
    _fields['username'] = _initialUsername;
    _registration?.addListener(_changed);
  }

  final MdLoginMode mode;
  final bool passwordLoginEnabled;
  final bool refreshAfterLogin;
  final String _initialUsername;
  final MdLoginBackend _backend;
  final String Function(String) _translate;
  final MdRegisterModel? _registration;
  final Map<String, String> _fields = {};
  final Map<String, String> _fieldErrors = {};
  bool _disposed = false;
  bool _submitting = false;
  bool _refreshing = false;
  int _attempt = 0;
  LoginResponse? _challenge;
  String? _registrationError;
  bool _registered = false;

  String get username => field('username');
  String get password => field('password');
  String get email => field('email');
  String get verificationCode => field('verificationCode');
  String get captchaAnswer => field('captchaAnswer');
  String field(String name) => _fields[name] ?? '';
  String? errorFor(String name) => _fieldErrors[name];
  bool get submitting => _submitting;
  bool get busy =>
      _submitting ||
      _refreshing ||
      _cancelingOidc ||
      _oidcCompletion != null ||
      (_registration?.busy ?? false);
  String? get error =>
      oidcError ?? _fieldErrors.values.lastOrNull ?? registrationFormError;

  MdLoginStep? get pendingStep => _challenge == null
      ? null
      : _challenge?.tfa_type == HttpType.kAuthResTypeTfaCheck
          ? MdLoginStep.twoFactor
          : MdLoginStep.emailCode;
  UserPayload? get verificationUser => _challenge?.user;
  bool get codeReady =>
      verificationCode.length == 6 &&
      (pendingStep != MdLoginStep.twoFactor || _codeIsNumeric);
  bool get _codeIsNumeric =>
      verificationCode.codeUnits.every((unit) => unit >= 48 && unit <= 57);
  String get _codeError => _translate(pendingStep == MdLoginStep.twoFactor
      ? '2FA code must be 6 digits.'
      : 'Email verification code must be 6 characters.');

  bool get registered => _registered;
  MdRegisterCaptcha? get captcha => _registration?.captcha;
  MdRegisterStatus? get captchaStatus => _registration?.captchaResult?.status;
  bool get emailRequired => _registration?.emailRequired ?? false;
  int get minPasswordLength => _registration?.minPasswordLength ?? 8;
  Future<void> loadCaptcha() async {
    if (!_disposed) await _registration?.loadCaptcha();
  }

  String? get registrationFormError =>
      _registrationError ??
      switch (captchaStatus) {
        MdRegisterStatus.disabled => tr('服务器暂未开放注册，请联系管理员'),
        MdRegisterStatus.unsupported => tr('当前服务器不支持在客户端内注册'),
        MdRegisterStatus.rateLimited => tr('操作太频繁了，请稍等片刻再试'),
        _ => null,
      };

  void setField(String name, String value) {
    if (_disposed || field(name) == value) return;
    _fields[name] = value;
    if (mode == MdLoginMode.login) {
      _fieldErrors.remove(name);
      if (name == 'verificationCode' &&
          (value.length > 6 ||
              (pendingStep == MdLoginStep.twoFactor && !_codeIsNumeric))) {
        _fieldErrors[name] = _codeError;
      }
    }
    _changed();
  }

  Future<bool> submit() async {
    if (_disposed || busy) return false;
    if (mode == MdLoginMode.register) {
      await _register();
      return false;
    }

    final challenge = _challenge;
    final LoginRequest request;
    if (challenge != null) {
      if (!codeReady) return _invalid('verificationCode', _codeError);
      request = LoginRequest(
        verificationCode: verificationCode,
        tfaCode: pendingStep == MdLoginStep.twoFactor ? verificationCode : null,
        secret: challenge.secret,
        username: challenge.user?.name,
        autoLogin: true,
        type: HttpType.kAuthReqTypeEmailCode,
      );
    } else {
      if (!passwordLoginEnabled) return false;
      if (username.isEmpty) {
        return _invalid('username', _translate('Username missed'));
      }
      if (password.isEmpty) {
        return _invalid('password', _translate('Password missed'));
      }
      request = LoginRequest(
        username: username,
        password: password,
        autoLogin: true,
        type: HttpType.kAuthReqTypeAccount,
      );
    }

    final attempt = ++_attempt;
    final errorField = challenge == null ? 'password' : 'verificationCode';
    _oidcError = null;
    _oidcErrorProvider = null;
    _submitting = true;
    _changed();
    try {
      final response = await _backend.login(request);
      if (response.type == HttpType.kAuthResTypeToken) {
        if (response.access_token == null) return false;
        // UserModel.login has already applied the returned user by this point.
        await _backend.storeLogin(response, withUser: challenge == null);
        if (challenge != null && !_isCurrent(attempt)) return false;
        await _refresh();
        if (!_isCurrent(attempt)) return false;
        _challenge = null;
        _fieldErrors.remove(errorField);
        return true;
      }
      if (!_isCurrent(attempt)) return false;
      if (challenge == null &&
          response.type == HttpType.kAuthResTypeEmailCheck) {
        _setChallenge(response);
      } else {
        _fieldErrors[errorField] = 'Failed, bad response from server';
      }
    } on RequestException catch (error) {
      if (_isCurrent(attempt)) {
        _fieldErrors[errorField] = _translate(error.cause);
      }
    } catch (error) {
      if (_isCurrent(attempt)) {
        _fieldErrors[errorField] = 'Unknown Error: $error';
      }
    } finally {
      if (challenge == null || _isCurrent(attempt)) {
        _submitting = false;
        _changed();
      }
    }
    return false;
  }

  bool _invalid(String field, String message) {
    _fieldErrors[field] = message;
    _changed();
    return false;
  }

  void _setChallenge(LoginResponse response) {
    switch (response.tfa_type) {
      case null:
      case HttpType.kAuthResTypeEmailCheck:
      case HttpType.kAuthResTypeTfaCheck:
        _challenge = response;
        _fields.remove('verificationCode');
        _fieldErrors.remove('verificationCode');
      default:
        _fieldErrors['password'] = 'Failed, bad tfa type from server';
    }
  }

  Future<void> _register() async {
    final registration = _registration;
    if (registration == null) return;
    final attempt = ++_attempt;
    _fieldErrors.clear();
    _registrationError = null;
    _registered = false;
    _submitting = true;
    _changed();
    try {
      final result = await registration.register(
        username: username,
        email: email,
        password: password,
        confirm: field('confirm'),
        captchaAnswer: captchaAnswer,
      );
      if (!_isCurrent(attempt)) return;
      switch (result.status) {
        case MdRegisterStatus.success:
          _registered = true;
        case MdRegisterStatus.invalidInput:
          switch (result.field) {
            case MdRegisterField.username:
              _fieldErrors['username'] = tr('用户名需为 2–32 个字符');
            case MdRegisterField.email:
              _fieldErrors['email'] =
                  emailRequired ? tr('请填写正确的邮箱') : tr('邮箱格式不正确，不填也可以');
            case MdRegisterField.password:
              _fieldErrors['password'] =
                  tr('密码需为 {0}–32 位', ['$minPasswordLength']);
            case MdRegisterField.confirm:
              _fieldErrors['confirm'] = tr('两次输入的密码不一致');
            case MdRegisterField.captchaAnswer:
              _fieldErrors['captchaAnswer'] = tr('请输入图中的验证码');
            case null:
              _registrationError = tr('填写的信息有误，请检查后重试');
          }
        case MdRegisterStatus.captchaWrong:
          _fields.remove('captchaAnswer');
          _fieldErrors['captchaAnswer'] = tr('验证码不正确或已过期，已换一张');
        case MdRegisterStatus.disabled:
          _registrationError = tr('服务器暂未开放注册，请联系管理员');
        case MdRegisterStatus.rateLimited:
          final seconds = result.retryAfter?.inSeconds ?? 0;
          _registrationError = seconds <= 0
              ? tr('操作太频繁了，请稍等片刻再试')
              : tr('操作太频繁了，请 {0} 分钟后再试', ['${(seconds / 60).ceil()}']);
        case MdRegisterStatus.unavailable:
          _fields.remove('captchaAnswer');
          _registrationError = tr('暂时连不上账号服务器，请检查网络后重试');
        case MdRegisterStatus.failed:
          _fields.remove('captchaAnswer');
          _registrationError = tr('注册没有成功，用户名可能已被占用，换一个试试');
        case MdRegisterStatus.unsupported:
          _registrationError = tr('当前服务器不支持在客户端内注册');
      }
    } finally {
      _submitting = false;
      _changed();
    }
  }

  List<dynamic> _oidcProviders = const [];
  Object? _optionsError;
  bool _loadingOptions = false;

  List<dynamic> get oidcProviders => _oidcProviders;
  Object? get optionsError => _optionsError;
  bool get loadingOptions => _loadingOptions;

  Future<void> loadOidcProviders() async {
    if (_disposed || _loadingOptions || mode != MdLoginMode.login) return;
    _loadingOptions = true;
    _changed();
    try {
      final providers = await _backend.loginOptions();
      if (_disposed) return;
      _oidcProviders = List.unmodifiable(providers);
      _optionsError = null;
    } catch (error) {
      debugPrint('queryOidcLoginOptions failed: $error');
      if (!_disposed) _optionsError = error;
    } finally {
      _loadingOptions = false;
      _changed();
    }
  }

  Future<void> _oidcOperation = Future<void>.value();
  Completer<bool>? _oidcCompletion;
  Timer? _pollTimer;
  int? _pollingAttempt;
  bool _cancelingOidc = false;
  String? _oidcProvider;
  String? _oidcErrorProvider;
  String? _oidcError;
  String? _oidcUrl;
  String? _oidcStatus;
  String? _oidcResponseProvider;

  String? get oidcProvider => _oidcProvider;
  String? get oidcErrorProvider => _oidcErrorProvider;
  String? get oidcError => _oidcError;
  String? get oidcUrl => _oidcUrl;
  String? get oidcStatus => _oidcStatus;
  String? get oidcResponseProvider => _oidcResponseProvider;

  bool canStartOidc() =>
      !_disposed &&
      mode == MdLoginMode.login &&
      _challenge == null &&
      !_submitting &&
      !_refreshing &&
      !_cancelingOidc;

  Future<bool> loginWithOidc(String provider) {
    if (!canStartOidc() || provider.isEmpty) return Future.value(false);
    _stopOidc();
    final attempt = ++_attempt;
    final completion = _oidcCompletion = Completer<bool>();
    _oidcProvider = provider;
    _oidcErrorProvider = null;
    _oidcError = null;
    _oidcResponseProvider = null;
    _oidcStatus = _translate('Waiting account auth');
    // Web auth must begin synchronously during the original user gesture.
    final start = isWeb
        ? _startOidc(attempt, provider)
        : _oidcOperation.then((_) => _startOidc(attempt, provider));
    _oidcOperation = start;
    _changed();
    return completion.future;
  }

  Future<void> _startOidc(int attempt, String provider) async {
    try {
      if (!_isCurrent(attempt)) return;
      if (!isWeb) {
        await _backend.cancelOidc();
        if (!_isCurrent(attempt)) return;
      }
      await _backend.startOidc(provider);
      if (!_isCurrent(attempt)) return;
      unawaited(_pollOidc(attempt, provider));
      _pollTimer = Timer.periodic(const Duration(seconds: 1),
          (_) => unawaited(_pollOidc(attempt, provider)));
    } catch (error) {
      _failOidc(attempt, provider, 'start', error);
    }
  }

  Future<void> _pollOidc(int attempt, String provider) async {
    if (_pollingAttempt == attempt || !_isCurrent(attempt)) return;
    _pollingAttempt = attempt;
    try {
      final result = await _backend.oidcResult();
      if (!_isCurrent(attempt) || result.isEmpty) return;
      final body = jsonDecode(result) as Map<String, dynamic>?;
      if (body == null) return;

      final String state = body['state_msg'];
      final String failed = body['failed_msg'];
      final String? url = body['url'];
      final urlLaunched = (body['url_launched'] as bool?) ?? false;
      final authBody = body['auth_body'] as Map<String, dynamic>?;
      if (authBody != null) {
        await _completeOidc(provider, authBody);
        return;
      }
      if (failed.isNotEmpty) {
        _oidcErrorProvider = provider;
        _oidcError = _translate(failed);
        _stopOidc();
        _changed();
        return;
      }
      final status = _translate(
          state == 'Requesting account auth' && (url == null || url.isEmpty)
              ? 'Waiting account auth'
              : state);
      final newUrl = _oidcUrl == null && url != null && url.isNotEmpty;
      if (newUrl || _oidcStatus != status) {
        _oidcStatus = status;
        if (newUrl) _oidcUrl = url;
        _changed();
        if (newUrl && !urlLaunched && _isCurrent(attempt)) {
          unawaited(_openOidcUrl(url));
        }
      }
    } catch (error) {
      _failOidc(attempt, provider, 'query', error);
    } finally {
      if (_pollingAttempt == attempt) _pollingAttempt = null;
    }
  }

  Future<void> _completeOidc(
      String provider, Map<String, dynamic> body) async {
    // The backend stores OIDC tokens before returning the body.
    var loggedIn = false;
    try {
      final response = _backend.parseOidc(body);
      loggedIn = response.type == HttpType.kAuthResTypeToken &&
          response.access_token != null;
      if (response.type == HttpType.kAuthResTypeEmailCheck) {
        _setChallenge(response);
      } else if (response.type != HttpType.kAuthResTypeToken) {
        _oidcError = 'Failed, bad response from server';
        _oidcErrorProvider = provider;
      }
    } catch (error) {
      debugPrint('Failed to parse OIDC login body (${error.runtimeType})');
      _oidcError = _translate('Failed');
      _oidcErrorProvider = provider;
    }
    final attempt = _attempt;
    final completion = _oidcCompletion;
    _oidcCompletion = null;
    _oidcResponseProvider = provider;
    _stopOidc();
    if (loggedIn && refreshAfterLogin) await _refresh();
    completion?.complete(loggedIn && _isCurrent(attempt));
    _changed();
  }

  Future<void> _refresh() async {
    if (!refreshAfterLogin) return;
    _refreshing = true;
    try {
      await _backend.refreshAccount();
    } catch (error, stackTrace) {
      debugPrint('Failed to refresh account models: $error');
      debugPrintStack(stackTrace: stackTrace);
    } finally {
      _refreshing = false;
      _changed();
    }
  }

  Future<void> _openOidcUrl(String url) async {
    try {
      if (!await _backend.openBrowser(url)) {
        debugPrint('Failed to open OIDC authentication URL');
      }
    } catch (error, stackTrace) {
      debugPrint(
          'Failed to open OIDC authentication URL (${error.runtimeType})');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  void _failOidc(int attempt, String provider, String operation, Object error) {
    debugPrint('Failed to $operation account authentication $error');
    if (!_isCurrent(attempt)) return;
    _oidcErrorProvider = provider;
    _oidcError = _translate('Failed');
    unawaited(_cancelOidc());
  }

  void _stopOidc() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _oidcCompletion?.complete(false);
    _oidcCompletion = null;
    _oidcProvider = null;
    _oidcUrl = null;
    _oidcStatus = null;
  }

  Future<void> _cancelBackend() async {
    try {
      await _backend.cancelOidc();
    } catch (error, stackTrace) {
      debugPrint('Failed to cancel account authentication $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  Future<void> _cancelOidc({bool interrupt = false}) {
    if (_oidcCompletion == null) return _oidcOperation;
    _stopOidc();
    ++_attempt;
    _cancelingOidc = true;
    final previous = _oidcOperation;
    final canceled = interrupt ? _cancelBackend() : Future<void>.value();
    _oidcOperation = Future.wait([previous, canceled]).then((_) async {
      await _cancelBackend();
      _cancelingOidc = false;
      _changed();
    });
    _changed();
    return _oidcOperation;
  }

  Future<void> cancel() {
    ++_attempt;
    if (_challenge != null) _submitting = false;
    _challenge = null;
    _fields.remove('verificationCode');
    _fieldErrors.remove('verificationCode');
    _oidcResponseProvider = null;
    final canceled = _cancelOidc(interrupt: true);
    _changed();
    return canceled;
  }

  void reset() {
    if (_disposed) return;
    _fields
      ..clear()
      ..['username'] = _initialUsername;
    _fieldErrors.clear();
    _registrationError = null;
    _registered = false;
    _oidcErrorProvider = null;
    _oidcError = null;
    unawaited(cancel());
  }

  bool _isCurrent(int attempt) => !_disposed && attempt == _attempt;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(cancel());
    _registration?.dispose();
    super.dispose();
  }
}
