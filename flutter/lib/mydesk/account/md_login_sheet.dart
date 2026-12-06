// macOS: 登录 as a native sheet (MdSheet → custom/macos/md_shell.swift),
// driven by MdLoginController. Registration stays the Flutter form.
// [mdLogin] falls back to the Flutter dialog when sheets are unavailable.
import 'package:flutter_hbb/common.dart' show translate;
import 'package:flutter_hbb/common/widgets/login.dart' show loginDialog;
import 'package:flutter_hbb/consts.dart' show kOptionHideAccountPasswordLogin;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:flutter_hbb/models/user_model.dart' show UserModel;

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../widgets/login_dialog.dart' show showMdRegisterDialog;
import 'md_login_controller.dart';

Future<bool?>? _active;

/// Opens the login form: native on macOS, else the Flutter dialog.
/// Completes with true once logged in.
Future<bool?> mdLogin() async {
  final active = _active;
  if (active != null) return active;
  final run = _run();
  _active = run;
  try {
    return await run;
  } finally {
    _active = null;
  }
}

Future<bool?> _run() async {
  if (!MdSheet.available) return loginDialog();
  final native = await _nativeLogin();
  if (native.shown) return native.result;
  return loginDialog();
}

String _providerLabel(String name) {
  final lower = name.toLowerCase();
  const known = {
    'github': 'GitHub',
    'google': 'Google',
    'apple': 'Apple',
    'azure': 'Microsoft',
    'okta': 'Okta',
    'facebook': 'Facebook',
    'auth0': 'Auth0',
    'gitlab': 'GitLab',
  };
  return known[lower] ?? name;
}

Future<({bool shown, bool? result})> _nativeLogin() async {
  final hidePassword =
      bind.mainGetBuildinOption(key: kOptionHideAccountPasswordLogin) == 'Y';
  final c = MdLoginController(
    passwordLoginEnabled: !hidePassword,
    refreshAfterLogin: false,
  );
  c.loadOidcProviders();
  bool? result;
  var register = false;

  Map<String, Object?> credentials() {
    final oidc = c.oidcProvider;
    final providers = [
      for (final p in c.oidcProviders)
        if (p is Map && '${p['name'] ?? ''}'.isNotEmpty) '${p['name']}',
    ];
    return {
      'title': tr('登录'),
      'width': 400,
      if (oidc != null)
        'message': '${_providerLabel(oidc)}：${c.oidcStatus ?? ''}'
      else if (c.loadingOptions && hidePassword)
        'message': tr('正在加载登录方式…'),
      'groups': [
        if (!hidePassword)
          {
            'rows': [
              {
                't': 'field',
                'id': 'username',
                'label': translate('Username'),
                'placeholder': tr('用户名或邮箱'),
                'value': c.username,
                'rev': '0',
              },
              {
                't': 'field',
                'id': 'password',
                'label': translate('Password'),
                'value': c.password,
                'secure': true,
                'rev': '0',
              },
            ],
          },
      ],
      if (c.error != null) 'error': c.error,
      'buttons': [
        if (oidc == null) ...[
          {'id': 'register', 'label': tr('注册账号'), 'leading': true},
          for (final p in providers)
            {
              'id': 'oidc:$p',
              'label': _providerLabel(p),
              'leading': true,
              'enabled': c.canStartOidc(),
            },
        ],
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        if (!hidePassword)
          {
            'id': 'login',
            'label': c.submitting ? tr('正在登录…') : tr('登录'),
            'primary': true,
            'enabled': !c.busy,
          },
      ],
    };
  }

  Map<String, Object?> code() {
    final twoFactor = c.pendingStep == MdLoginStep.twoFactor;
    return {
      'title': twoFactor ? tr('两步验证') : tr('邮箱验证'),
      'width': 380,
      'message': twoFactor
          ? tr('请输入身份验证器中的 6 位验证码。')
          : tr('验证码已发送到你的邮箱，请输入 6 位验证码。'),
      'groups': [
        {
          'rows': [
            {
              't': 'field',
              'id': 'code',
              'label': tr('验证码'),
              'placeholder': '000000',
              'value': c.verificationCode,
              'rev': '1',
            },
          ],
        },
      ],
      if (c.error != null) 'error': c.error,
      'buttons': [
        {'id': 'back', 'label': tr('返回'), 'cancel': true},
        {
          'id': 'verify',
          'label': c.submitting ? tr('正在验证…') : tr('验证'),
          'primary': true,
          'enabled': !c.busy,
        },
      ],
    };
  }

  final shown = await MdSheet.show(
    listen: [c],
    build: () => c.pendingStep == null ? credentials() : code(),
    onEvent: (sheet, id, value) async {
      if (c.pendingStep == null && !hidePassword) {
        c.setField('username', mdSheetField(value, 'username').trim());
        c.setField('password', mdSheetField(value, 'password'));
      }
      switch (id) {
        case 'cancel':
          if (c.oidcProvider != null) {
            await c.cancel();
            return sheet.refresh();
          }
          return sheet.close();
        case 'back':
          await c.cancel();
          return sheet.refresh();
        case 'register':
          register = true;
          return sheet.close();
        case 'login':
        case 'verify':
          if (id == 'verify') {
            c.setField('verificationCode', mdSheetField(value, 'code').trim());
          }
          if (await c.submit()) {
            result = true;
            return sheet.close();
          }
          return sheet.refresh();
      }
      if (id.startsWith('oidc:')) {
        // Not awaited: the sheet keeps taking clicks (取消) while the
        // browser sign-in runs.
        c.loginWithOidc(id.substring(5)).then((ok) {
          if (ok && !sheet.closed) {
            result = true;
            sheet.close();
          }
        });
        sheet.refresh();
      }
    },
  );
  if (shown && result != true) await c.cancel();
  c.dispose();
  if (result == true) await UserModel.updateOtherModels();
  if (register) showMdRegisterDialog();
  return (shown: shown, result: result);
}
