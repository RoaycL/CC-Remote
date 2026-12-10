import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/mydesk/account/md_login_controller.dart';
import 'package:flutter_hbb/mydesk/account/register_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:flutter_test/flutter_test.dart';

class _DartLogin extends MdLoginBackend {
  _DartLogin(this.replies);

  final List<Map<String, dynamic>> replies;
  final requests = <Map<String, Object?>>[];
  final polling = Completer<void>();
  final oidcReply = Completer<String>();

  @override
  Future<LoginResponse> login(LoginRequest request) async {
    requests.add({
      'type': request.type,
      'autoLogin': request.autoLogin,
      if (request.username != null) 'username': request.username,
      if (request.password != null) 'password': request.password,
      if (request.secret != null) 'secret': request.secret,
      if (request.verificationCode != null)
        'verificationCode': request.verificationCode,
      if (request.tfaCode != null) 'tfaCode': request.tfaCode,
    });
    return LoginResponse.fromJson(replies.removeAt(0));
  }

  @override
  Future<void> storeLogin(LoginResponse response,
      {required bool withUser}) async {}

  @override
  Future<void> startOidc(String provider) async {}

  @override
  Future<void> cancelOidc() async {}

  @override
  Future<String> oidcResult() {
    polling.complete();
    return oidcReply.future;
  }

  @override
  LoginResponse parseOidc(Map<String, dynamic> body) =>
      LoginResponse.fromJson(body);
}

class _DartRegistration extends http.HttpService {
  final requests = <(Uri, http.HttpMethod, Object?)>[];
  final responses = <http.Response>[];

  void respond(int status, Object? body, {String? retryAfter}) {
    responses.add(http.Response(jsonEncode(body), status, headers: {
      if (retryAfter != null) 'retry-after': retryAfter,
    }));
  }

  @override
  Future<http.Response> sendRequest(
    Uri url,
    http.HttpMethod method, {
    Map<String, String>? headers,
    dynamic body,
  }) async {
    requests.add((url, method, body == null ? null : jsonDecode(body)));
    return responses.removeAt(0);
  }
}

void main() {
  final fixture = jsonDecode(
    File('../custom/native_core/auth_fixtures.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  MdLoginController login(_DartLogin backend) {
    final controller = MdLoginController(
      backend: backend,
      initialUsername: '',
      passwordLoginEnabled: true,
      refreshAfterLogin: false,
      translateMessage: (message) => message,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  test('Dart password, email and 2FA requests match the shared fixtures',
      () async {
    final password = fixture['password'];
    final success = fixture['success'] as Map<String, dynamic>;
    expect(LoginResponse.fromJson(success).user?.toJson(), fixture['cache']);
    for (final challenge in fixture['challenges'] as List) {
      final backend = _DartLogin([challenge['reply'], success]);
      final controller = login(backend);
      controller.setField('username', password['username']);
      controller.setField('password', password['password']);
      expect(await controller.submit(), isFalse);
      expect(
          controller.pendingStep,
          challenge['verify'].containsKey('tfaCode')
              ? MdLoginStep.twoFactor
              : MdLoginStep.emailCode);
      controller.setField(
          'verificationCode', challenge['verify']['verificationCode']);
      expect(await controller.submit(), isTrue);
      expect(backend.requests, [password, challenge['verify']]);
    }
  });

  test('Dart ignores an OIDC completion after cancellation', () async {
    final backend = _DartLogin([]);
    final controller = login(backend);
    final result = controller.loginWithOidc('azure');
    await backend.polling.future;
    await controller.cancel();
    backend.oidcReply.complete(jsonEncode({
      'state_msg': 'Login account auth',
      'failed_msg': '',
      'auth_body': fixture['success'],
    }));
    expect(await result, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(controller.oidcResponseProvider, isNull);
  });

  final registration = jsonDecode(
    File('../custom/native_core/registration_fixtures.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  Future<MdRegisterResult> register(MdRegisterModel model, {String? confirm}) =>
      model.register(
        username: ' Fixture User ',
        email: ' Fixture@EXAMPLE.invalid ',
        password: registration['fields']['password'],
        confirm: confirm ?? registration['fields']['confirm_password'],
        captchaAnswer: ' ABC123 ',
      );

  testWidgets('Dart refreshes expired and switched-server CAPTCHA fixtures',
      (tester) async {
    String api = registration['api'];
    final transport = _DartRegistration();
    final model = MdRegisterModel.test(
      getApiServer: () async => api,
      httpService: transport,
      now: tester.binding.clock.now,
    );
    addTearDown(model.dispose);
    expect((await register(model, confirm: 'different')).field,
        MdRegisterField.confirm);
    expect(transport.requests, isEmpty);

    final captcha = registration['captcha'];
    transport
      ..respond(200, captcha)
      ..respond(200, captcha)
      ..respond(200, captcha)
      ..respond(200, {'code': 0});
    expect((await model.loadCaptcha()).status, MdRegisterStatus.success);
    expect(model.captcha?.svg, '<svg/>');
    await tester.pump(Duration(seconds: captcha['expires_in']));

    final initialApi = api;
    api = registration['nextApi'];
    expect((await register(model)).status, MdRegisterStatus.captchaWrong);
    expect((await register(model)).status, MdRegisterStatus.success);
    final captchaPath = registration['captchaPath'];
    final registerPath = registration['registerPath'];
    expect(transport.requests.map((request) => (request.$1, request.$2)), [
      (Uri.parse('$initialApi$captchaPath'), http.HttpMethod.get),
      (Uri.parse('$initialApi$captchaPath'), http.HttpMethod.get),
      (Uri.parse('$api$captchaPath'), http.HttpMethod.get),
      (Uri.parse('$api$registerPath'), http.HttpMethod.post),
    ]);
    expect(transport.requests.last.$3, registration['fields']);
  });

  test('Dart retains the registration status and Retry-After contracts',
      () async {
    final transport = _DartRegistration();
    final model = MdRegisterModel.test(
      getApiServer: () async => registration['api'],
      httpService: transport,
    );
    addTearDown(model.dispose);
    for (final response in registration['responses'] as List) {
      final status = response['status'] as int;
      final String? retryAfter = response['retryAfter'];
      final outcome = response['outcome'];
      if (status != 404) {
        transport.respond(200, registration['captcha']);
        expect((await model.loadCaptcha()).status, MdRegisterStatus.success);
      }
      transport.respond(status, response['body'], retryAfter: retryAfter);
      if (outcome == 'captchaWrong') {
        transport.respond(200, registration['captcha']);
      }
      final result =
          status == 404 ? await model.loadCaptcha() : await register(model);
      expect(result.status.name, outcome);
      expect(result.retryAfter?.inSeconds,
          retryAfter == null ? null : int.parse(retryAfter.trim()));
    }
  });
}
