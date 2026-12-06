import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/mydesk/account/md_login_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class _Backend extends MdLoginBackend {
  final requests = <LoginRequest>[];
  final stored = <(String?, bool)>[];
  final oidcPolling = Completer<void>();
  final oidcReply = Completer<String>();
  late Future<LoginResponse> Function(LoginRequest) reply;
  int refreshes = 0;
  int cancellations = 0;

  @override
  Future<LoginResponse> login(LoginRequest request) {
    requests.add(request);
    return reply(request);
  }

  @override
  Future<void> storeLogin(LoginResponse response,
      {required bool withUser}) async {
    stored.add((response.access_token, withUser));
  }

  @override
  Future<void> refreshAccount() async => refreshes++;

  @override
  Future<List<dynamic>> loginOptions() async => [
        {'name': 'azure'},
      ];

  @override
  Future<void> startOidc(String provider) async {
    expect(provider, 'azure');
  }

  @override
  Future<String> oidcResult() {
    if (!oidcPolling.isCompleted) oidcPolling.complete();
    return oidcReply.future;
  }

  @override
  Future<void> cancelOidc() async => cancellations++;

  @override
  LoginResponse parseOidc(Map<String, dynamic> body) =>
      LoginResponse.fromJson(body);
}

void main() {
  late _Backend backend;
  late MdLoginController controller;

  setUp(() {
    backend = _Backend();
    controller = MdLoginController(
      backend: backend,
      passwordLoginEnabled: true,
      initialUsername: '',
      translateMessage: (message) => message,
    );
  });

  test('required fields and password login errors use the dialog messages',
      () async {
    addTearDown(controller.dispose);
    expect(await controller.submit(), isFalse);
    expect(controller.error, 'Username missed');

    controller.setField('username', 'alice');
    expect(controller.error, isNull);
    expect(await controller.submit(), isFalse);
    expect(controller.error, 'Password missed');
    expect(backend.requests, isEmpty);

    backend.reply =
        (_) async => throw RequestException(401, 'Invalid password');
    controller.setField('password', 'incorrect');
    expect(await controller.submit(), isFalse);
    expect(controller.error, 'Invalid password');

    backend.reply = (_) async => LoginResponse(
          type: HttpType.kAuthResTypeToken,
          access_token: 'token',
        );
    controller.setField('password', 'correct');
    expect(await controller.submit(), isTrue);
    expect(controller.error, isNull);
    expect(backend.stored, [('token', true)]);
    expect(backend.refreshes, 1);
  });

  test('a TOTP challenge submits the existing verification request', () async {
    addTearDown(controller.dispose);
    final firstReply = Completer<LoginResponse>();
    backend.reply = (_) => firstReply.future;
    controller.setField('username', 'alice');
    controller.setField('password', 'password');

    final submitted = controller.submit();
    expect(controller.busy, isTrue);
    expect(await controller.submit(), isFalse);
    firstReply.complete(LoginResponse(
      type: HttpType.kAuthResTypeEmailCheck,
      tfa_type: HttpType.kAuthResTypeTfaCheck,
      user: UserPayload.fromJson({'name': 'alice'}),
      secret: 'challenge',
    ));
    expect(await submitted, isFalse);
    expect(controller.pendingStep, MdLoginStep.twoFactor);
    expect(controller.busy, isFalse);

    controller.setField('verificationCode', '12345');
    expect(await controller.submit(), isFalse);
    expect(controller.error, '2FA code must be 6 digits.');
    expect(backend.requests, hasLength(1));

    backend.reply = (_) async => LoginResponse(
          type: HttpType.kAuthResTypeToken,
          access_token: 'verified',
        );
    controller.setField('verificationCode', '123456');
    expect(await controller.submit(), isTrue);
    expect(controller.pendingStep, isNull);
    final request = backend.requests.last;
    expect(request.type, HttpType.kAuthReqTypeEmailCode);
    expect(request.username, 'alice');
    expect(request.secret, 'challenge');
    expect(request.verificationCode, '123456');
    expect(request.tfaCode, '123456');
    expect(request.autoLogin, isTrue);
    expect(backend.stored, [('verified', false)]);
    expect(backend.refreshes, 1);
  });

  test('a malformed OIDC result remains a login failure', () async {
    addTearDown(controller.dispose);
    final login = controller.loginWithOidc('azure');
    await backend.oidcPolling.future;
    backend.oidcReply.complete(jsonEncode({
      'state_msg': 'Waiting account auth',
      'failed_msg': '',
      'auth_body': 'invalid',
    }));

    expect(await login, isFalse);
    expect(controller.oidcResponseProvider, isNull);
    expect(controller.oidcError, 'Failed');
    expect(backend.refreshes, 0);
  });

  test('reset cancels OIDC and disposal ignores a late result', () async {
    await controller.loadOidcProviders();
    expect(controller.oidcProviders, [
      {'name': 'azure'},
    ]);
    var notifications = 0;
    controller.addListener(() => notifications++);
    controller.setField('password', 'unsent');

    final login = controller.loginWithOidc('azure');
    await backend.oidcPolling.future;
    expect(controller.busy, isTrue);
    expect(controller.oidcProvider, 'azure');

    controller.reset();
    expect(await login, isFalse);
    await controller.cancel();
    expect(controller.password, isEmpty);
    expect(controller.oidcProvider, isNull);
    expect(backend.cancellations, greaterThan(0));

    controller.dispose();
    final before = notifications;
    backend.oidcReply.complete(jsonEncode({
      'auth_body': {'type': HttpType.kAuthResTypeToken, 'access_token': 'late'},
    }));
    await Future<void>.delayed(Duration.zero);
    expect(notifications, before);
    expect(backend.refreshes, 0);
  });
}
