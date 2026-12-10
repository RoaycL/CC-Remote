part of 'register_model.dart';

class _NativeRegisterHttp extends http.HttpService {
  String? _scope;
  int? _form;

  @override
  Future<http.Response> sendRequest(
    Uri url,
    http.HttpMethod method, {
    Map<String, String>? headers,
    dynamic body,
  }) async {
    final scope = MdNativeAuth.scope;
    final captcha = method == http.HttpMethod.get;
    if (captcha && (_scope != scope || _form == null)) {
      close();
      _form = MdNativeAuth.openForm();
      _scope = scope;
    }
    final form = _form;
    if (form == null ||
        _scope != scope ||
        (!captcha && method != http.HttpMethod.post)) {
      throw Exception('Native registration request unavailable');
    }
    final reply = await MdNativeAuth.request(
        scope,
        {
          'op': captcha ? 'registrationCaptcha' : 'registrationSubmit',
          'url': url.toString(),
          if (!captcha) 'fields': jsonDecode(body as String),
        },
        form: form);
    final value = reply['value'];
    if (_form != form || reply['result'] != 'ok' || value is! Map<String, dynamic>) {
      // In the Dart model, transport errors trigger a fresh challenge.
      throw Exception('Native registration request unavailable');
    }
    return http.Response(value['body'], value['status'], headers: {
      'content-type': 'application/json; charset=utf-8',
      if (value['retryAfter'] case final String value) 'retry-after': value,
    });
  }

  void close() {
    final form = _form;
    _scope = null;
    _form = null;
    if (form != null) MdNativeAuth.closeForm(form);
  }
}
