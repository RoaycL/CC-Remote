import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter_hbb/mydesk/account/register_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:flutter_test/flutter_test.dart';

const _svg =
    '<svg xmlns="http://www.w3.org/2000/svg"><text>ABC123</text></svg>';
const _password = 'ExamplePass';

class _FakeHttp extends http.HttpService {
  final requests = <({
    Uri url,
    http.HttpMethod method,
    Map<String, String>? headers,
    dynamic body,
  })>[];
  final responses = Queue<FutureOr<http.Response> Function()>();

  @override
  Future<http.Response> sendRequest(
    Uri url,
    http.HttpMethod method, {
    Map<String, String>? headers,
    dynamic body,
  }) async {
    requests.add((url: url, method: method, headers: headers, body: body));
    return responses.removeFirst()();
  }
}

http.Response _json(
  int status,
  Map<String, Object> body, {
  Map<String, String> headers = const {},
}) =>
    http.Response(jsonEncode(body), status, headers: headers);

http.Response _captcha(String id, {int ttl = 60}) => _json(200, {
      'captcha_id': id,
      'image_svg':
          'data:image/svg+xml;base64,${base64Encode(utf8.encode(_svg))}',
      'expires_in': ttl,
    });

Future<MdRegisterResult> _register(
  MdRegisterModel model, {
  String username = ' Alice Smith ',
  String email = ' Alice@EXAMPLE.com ',
  String password = _password,
  String confirm = _password,
  String captchaAnswer = ' ABC123 ',
}) =>
    model.register(
      username: username,
      email: email,
      password: password,
      confirm: confirm,
      captchaAnswer: captchaAnswer,
    );

void main() {
  late _FakeHttp fake;
  late String apiServer;
  setUp(() {
    fake = _FakeHttp();
    apiServer = 'https://account.example/base/';
  });

  MdRegisterModel createModel({
    DateTime Function()? now,
    int minPasswordLength = 8,
    bool emailRequired = false,
    bool requiresTurnstile = false,
  }) {
    final model = MdRegisterModel.test(
      getApiServer: () async => apiServer,
      httpService: fake,
      now: now,
      minPasswordLength: minPasswordLength,
      emailRequired: emailRequired,
      requiresTurnstile: requiresTurnstile,
    );
    addTearDown(model.dispose);
    return model;
  }

  test(
    'loads SVG and submits the one-time challenge to the configured API',
    () async {
      final now = DateTime.utc(2026, 12, 4);
      final model = createModel(now: () => now);
      fake.responses
        ..add(() => _captcha('first'))
        ..add(() => _json(200, {'code': 0}));
      expect((await model.loadCaptcha()).status, MdRegisterStatus.success);
      expect(model.captcha?.svg, _svg);
      expect(model.captcha?.expiresAt, now.add(const Duration(seconds: 60)));
      expect(fake.requests.single.url.path, '/base/api/mydesk/auth/captcha');
      expect(fake.requests.single.method, http.HttpMethod.get);

      expect(
        (await _register(model, email: ' ')).status,
        MdRegisterStatus.success,
      );
      expect(model.captcha, isNull);
      expect(fake.requests, hasLength(2));
      final post = fake.requests.last;
      expect(
        post.url.toString(),
        'https://account.example/base/api/mydesk/auth/register',
      );
      expect(post.method, http.HttpMethod.post);
      expect(post.headers, {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
      });
      expect(jsonDecode(post.body as String), {
        'username': 'alicesmith',
        'email': '',
        'password': _password,
        'confirm_password': _password,
        'captcha_id': 'first',
        'captcha': 'ABC123',
      });
    },
  );

  test('reports invalid fields before doing network work', () async {
    final model = createModel(minPasswordLength: 10, emailRequired: true);
    final invalid = {
      MdRegisterField.username: _register(model, username: ' x '),
      MdRegisterField.email: _register(model, email: ''),
      MdRegisterField.password: _register(model, password: '123456789'),
      MdRegisterField.confirm: _register(model, confirm: 'another-pass'),
      MdRegisterField.captchaAnswer: _register(model, captchaAnswer: ' '),
    };
    for (final entry in invalid.entries) {
      final result = await entry.value;
      expect(result.status, MdRegisterStatus.invalidInput);
      expect(result.field, entry.key);
    }
    final longPassword = 'a' * 33;
    expect(
      (await _register(
        model,
        password: longPassword,
        confirm: longPassword,
      ))
          .field,
      MdRegisterField.password,
    );
    expect(
      (await _register(model, email: 'broken@')).field,
      MdRegisterField.email,
    );
    expect(fake.requests, isEmpty);
  });

  final outcomes = <MdRegisterStatus, ({http.Response response, bool refresh})>{
    MdRegisterStatus.disabled: (
      response: _json(403, {'error': 'registration_disabled'}),
      refresh: false,
    ),
    MdRegisterStatus.captchaWrong: (
      response: _json(400, {'error': 'verification_failed'}),
      refresh: true,
    ),
    MdRegisterStatus.rateLimited: (
      response: _json(
        429,
        {'error': 'rate_limited'},
        headers: {'Retry-After': '45'},
      ),
      refresh: false,
    ),
    MdRegisterStatus.unavailable: (
      response: _json(502, {'error': 'bad_gateway'}),
      refresh: true,
    ),
    MdRegisterStatus.failed: (
      response: _json(400, {'error': 'registration_failed'}),
      refresh: true,
    ),
  };
  for (final entry in outcomes.entries) {
    test('registration returns ${entry.key.name}', () async {
      final model = createModel();
      fake.responses
        ..add(() => _captcha('old'))
        ..add(() => entry.value.response);
      if (entry.value.refresh)
        fake.responses.add(() => _captcha('replacement'));

      await model.loadCaptcha();
      final oldCaptcha = model.captcha;
      final result = await _register(model);
      expect(result.status, entry.key);
      expect(
        result.retryAfter,
        entry.key == MdRegisterStatus.rateLimited
            ? const Duration(seconds: 45)
            : null,
      );
      expect(fake.requests.map((request) => request.method), [
        http.HttpMethod.get,
        http.HttpMethod.post,
        if (entry.value.refresh) http.HttpMethod.get,
      ]);
      if (entry.value.refresh) {
        expect(model.captcha?.svg, _svg);
        expect(model.captcha, isNot(same(oldCaptcha)));
      } else {
        expect(model.captcha, isNull);
      }
    });
  }

  test('reports captcha endpoint restrictions and invalid data', () async {
    final model = createModel();
    fake.responses
      ..add(() => _json(403, {'error': 'registration_disabled'}))
      ..add(() => _json(404, {'error': 'not_found'}))
      ..add(
        () => _json(
          429,
          {'error': 'rate_limited'},
          headers: {'retry-after': '12'},
        ),
      )
      ..add(
        () => _json(200, {
          'captcha_id': 'bad',
          'image_svg': 'data:image/png;base64,AAAA',
          'expires_in': 60,
        }),
      )
      ..add(() => throw TimeoutException('Test timeout'));

    expect((await model.loadCaptcha()).status, MdRegisterStatus.disabled);
    expect((await model.loadCaptcha()).status, MdRegisterStatus.unsupported);
    final limited = await model.loadCaptcha();
    expect(limited.status, MdRegisterStatus.rateLimited);
    expect(limited.retryAfter, const Duration(seconds: 12));
    expect((await model.loadCaptcha()).status, MdRegisterStatus.failed);
    expect((await model.loadCaptcha()).status, MdRegisterStatus.unavailable);
    expect(model.captcha, isNull);
  });

  test('known Turnstile requirements prevent native requests', () async {
    final model = createModel(requiresTurnstile: true);
    expect((await model.loadCaptcha()).status, MdRegisterStatus.unsupported);
    expect((await _register(model)).status, MdRegisterStatus.unsupported);
    expect(fake.requests, isEmpty);
  });

  testWidgets('refreshes the challenge on expiry', (tester) async {
    final model = createModel(now: tester.binding.clock.now);
    fake.responses
      ..add(() => _captcha('old', ttl: 1))
      ..add(() => _captcha('fresh'))
      ..add(() => _json(200, {'code': 0}));
    await model.loadCaptcha();
    final oldCaptcha = model.captcha;
    await tester.pump(const Duration(seconds: 1));
    expect(model.captcha, isNot(same(oldCaptcha)));
    expect(fake.requests, hasLength(2));
    expect((await _register(model)).status, MdRegisterStatus.success);
    expect(
      jsonDecode(fake.requests.last.body as String)['captcha_id'],
      'fresh',
    );
  });

  test(
    'refreshes before sending credentials after the API server changes',
    () async {
      final model = createModel();
      fake.responses
        ..add(() => _captcha('old'))
        ..add(() => _captcha('new'));
      await model.loadCaptcha();
      apiServer = 'https://other.example';
      expect((await _register(model)).status, MdRegisterStatus.captchaWrong);
      expect(fake.requests.last.url.host, 'other.example');
      expect(
        fake.requests.every((request) => request.method == http.HttpMethod.get),
        isTrue,
      );
      expect(model.captcha?.svg, _svg);
    },
  );

  test('does not send credentials to the upstream public fallback', () async {
    final model = createModel();
    apiServer = 'https://admin.rustdesk.com';
    expect((await model.loadCaptcha()).status, MdRegisterStatus.unavailable);
    expect((await _register(model)).status, MdRegisterStatus.unavailable);
    expect(fake.requests, isEmpty);
  });
}
