import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

enum MdRegisterStatus {
  success,
  disabled,
  invalidInput,
  captchaWrong,
  rateLimited,
  unavailable,
  failed,
  unsupported,
}

enum MdRegisterField { username, email, password, confirm, captchaAnswer }

class MdRegisterResult {
  const MdRegisterResult._(this.status, {this.field, this.retryAfter});

  final MdRegisterStatus status;
  final MdRegisterField? field;
  final Duration? retryAfter;
}

class MdRegisterCaptcha {
  const MdRegisterCaptcha._(this.svg, this.expiresAt, this._id, this._server);

  final String svg;
  final DateTime expiresAt;
  final String _id;
  final Uri _server;
}

/// Use one model per registration form and dispose it when the form closes.
class MdRegisterModel extends ChangeNotifier {
  MdRegisterModel({
    this.minPasswordLength = 8,
    this.emailRequired = false,
    this.requiresTurnstile = false,
  })  : _getApiServer = (() => bind.mainGetApiServer()),
        _http = http.HttpService(),
        _now = DateTime.now;

  @visibleForTesting
  MdRegisterModel.test({
    required Future<String> Function() getApiServer,
    required http.HttpService httpService,
    DateTime Function()? now,
    this.minPasswordLength = 8,
    this.emailRequired = false,
    this.requiresTurnstile = false,
  })  : _getApiServer = getApiServer,
        _http = httpService,
        _now = now ?? DateTime.now;

  // The captcha endpoint does not advertise the server's registration policy.
  final int minPasswordLength;
  final bool emailRequired;
  final bool requiresTurnstile;
  final Future<String> Function() _getApiServer;
  final http.HttpService _http;
  final DateTime Function() _now;

  static const _captchaPath = 'api/mydesk/auth/captcha';
  // /api/admin/* is behind a Cloudflare browser challenge; sync serves the
  // same guarded handler here for the app.
  static const _registerPath = 'api/mydesk/auth/register';
  static const _acceptJson = {'Accept': 'application/json'};
  static final _control = RegExp(r'[\x00-\x1f\x7f]');
  static final _email = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
  static const _success = MdRegisterResult._(MdRegisterStatus.success);
  static const _captchaWrong = MdRegisterResult._(
    MdRegisterStatus.captchaWrong,
  );
  static const _unavailable = MdRegisterResult._(MdRegisterStatus.unavailable);
  static const _failed = MdRegisterResult._(MdRegisterStatus.failed);
  static const _unsupported = MdRegisterResult._(MdRegisterStatus.unsupported);

  MdRegisterCaptcha? _captcha;
  MdRegisterResult? _captchaResult;
  Timer? _expiry;
  bool _busy = false;
  bool _disposed = false;

  MdRegisterCaptcha? get captcha => _captcha;
  MdRegisterResult? get captchaResult => _captchaResult;
  bool get busy => _busy;

  Future<MdRegisterResult> loadCaptcha() => _run(_refreshCaptcha);

  Future<MdRegisterResult> register({
    required String username,
    required String email,
    required String password,
    required String confirm,
    required String captchaAnswer,
  }) async {
    if (requiresTurnstile) return _unsupported;
    final user = username.replaceAll(' ', '').toLowerCase();
    final address = email.trim().toLowerCase();
    final answer = captchaAnswer.trim();
    final userLength = user.runes.length;
    final passwordLength = password.runes.length;
    if (userLength < 2 || userLength > 32 || _control.hasMatch(username)) {
      return _invalid(MdRegisterField.username);
    }
    if (_control.hasMatch(email) ||
        (address.isEmpty
            ? emailRequired
            : address.runes.length > 254 || !_email.hasMatch(address))) {
      return _invalid(MdRegisterField.email);
    }
    if (passwordLength < minPasswordLength || passwordLength > 32) {
      return _invalid(MdRegisterField.password);
    }
    if (password != confirm) return _invalid(MdRegisterField.confirm);
    if (answer.isEmpty) return _invalid(MdRegisterField.captchaAnswer);

    return _run(() async {
      final challenge = _captcha;
      _clearCaptcha();
      final server = await _server();
      if (server == null || _disposed) return _unavailable;
      if (challenge == null ||
          challenge._server != server ||
          !_now().isBefore(challenge.expiresAt)) {
        final refresh = await _refreshCaptcha();
        return refresh.status == MdRegisterStatus.success
            ? _captchaWrong
            : refresh;
      }
      final result = await _submit(server, {
        'username': user,
        'email': address,
        'password': password,
        'confirm_password': confirm,
        'captcha_id': challenge._id,
        'captcha': answer,
      });
      if (result.status == MdRegisterStatus.captchaWrong ||
          result.status == MdRegisterStatus.failed ||
          result.status == MdRegisterStatus.unavailable) {
        await _refreshCaptcha();
      }
      return result;
    });
  }

  static MdRegisterResult _invalid(MdRegisterField field) =>
      MdRegisterResult._(MdRegisterStatus.invalidInput, field: field);

  Future<MdRegisterResult> _run(
    Future<MdRegisterResult> Function() action,
  ) async {
    if (_busy || _disposed) return _unavailable;
    _busy = true;
    notifyListeners();
    try {
      return await action();
    } on Exception {
      return _unavailable;
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<Uri?> _server() async {
    final uri = Uri.tryParse((await _getApiServer()).trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.host.replaceFirst(RegExp(r'\.$'), '') == 'admin.rustdesk.com' ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535) {
      return null;
    }
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    return uri.replace(path: '$path/');
  }

  void _clearCaptcha() {
    _expiry?.cancel();
    _captcha = null;
    _captchaResult = null;
  }

  Future<MdRegisterResult> _refreshCaptcha() async {
    _clearCaptcha();
    return _captchaResult = await _fetchCaptcha();
  }

  Future<MdRegisterResult> _fetchCaptcha() async {
    if (_disposed) return _unavailable;
    if (requiresTurnstile) return _unsupported;
    try {
      final server = await _server();
      if (server == null || _disposed) return _unavailable;
      final startedAt = _now();
      final response = await _http.sendRequest(
        server.resolve(_captchaPath),
        http.HttpMethod.get,
        headers: _acceptJson,
      );
      if (_disposed) return _unavailable;
      final body = _json(response);
      if (response.statusCode != 200) {
        if (response.statusCode == 404 && body?['error'] == 'not_found') {
          return _unsupported;
        }
        return _httpResult(response, body);
      }
      final id = body?['captcha_id'];
      final image = body?['image_svg'];
      final seconds = body?['expires_in'];
      if (id is! String ||
          id.isEmpty ||
          image is! String ||
          seconds is! int ||
          seconds <= 0) {
        return _failed;
      }
      final data = UriData.parse(image);
      if (data.mimeType != 'image/svg+xml') return _failed;
      final svg = data.contentAsString(encoding: utf8);
      if (svg.trim().isEmpty) return _failed;
      final expiresAt = startedAt.add(Duration(seconds: seconds));
      final remaining = expiresAt.difference(_now());
      if (remaining <= Duration.zero) return _unavailable;
      _captcha = MdRegisterCaptcha._(svg, expiresAt, id, server);
      _expiry = Timer(remaining, () => unawaited(loadCaptcha()));
      return _success;
    } on FormatException {
      return _failed;
    } on Exception {
      return _unavailable;
    }
  }

  Future<MdRegisterResult> _submit(
    Uri server,
    Map<String, String> fields,
  ) async {
    try {
      final response = await _http.sendRequest(
        server.resolve(_registerPath),
        http.HttpMethod.post,
        headers: {..._acceptJson, 'Content-Type': 'application/json'},
        body: jsonEncode(fields),
      );
      return _httpResult(response, _json(response));
    } on Exception {
      return _unavailable;
    }
  }

  static Map<String, dynamic>? _json(http.Response response) {
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      return body is Map<String, dynamic> ? body : null;
    } on FormatException {
      return null;
    }
  }

  static MdRegisterResult _httpResult(
    http.Response response,
    Map<String, dynamic>? body,
  ) {
    final status = response.statusCode;
    final error = body?['error'];
    if (status == 200 && body?['code'] == 0 && error == null) return _success;
    if (status == 403 && error == 'registration_disabled') {
      return const MdRegisterResult._(MdRegisterStatus.disabled);
    }
    if (status == 400 && error == 'verification_failed') return _captchaWrong;
    if (status == 429) {
      for (final header in response.headers.entries) {
        if (header.key.toLowerCase() != 'retry-after') continue;
        final seconds = int.tryParse(header.value.trim());
        return MdRegisterResult._(
          MdRegisterStatus.rateLimited,
          retryAfter: seconds != null && seconds >= 0
              ? Duration(seconds: seconds)
              : null,
        );
      }
      return const MdRegisterResult._(MdRegisterStatus.rateLimited);
    }
    return status >= 500 ? _unavailable : _failed;
  }

  @override
  void dispose() {
    _disposed = true;
    _clearCaptcha();
    super.dispose();
  }
}
