// macOS and Windows: 登录 as a native sheet,
// driven by MdLoginController; 注册 opens md_register_sheet.dart.
// [mdLogin] falls back to the Flutter dialog when sheets are unavailable.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show isMacOS, showToast, translate;
import 'package:flutter_hbb/common/widgets/login.dart' show loginDialog;
import 'package:flutter_hbb/consts.dart' show kOptionHideAccountPasswordLogin;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:flutter_hbb/models/user_model.dart' show UserModel;

import '../brand.dart';
import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../native/md_shell.dart';
import 'md_login_controller.dart';
import 'md_register_sheet.dart';

/// Opens the login form and completes with true once logged in.
Future<bool?> mdLogin() => loginDialog(present: mdPresentLogin);

Future<bool?> mdPresentLogin(Future<bool?> Function() fallback) async {
  if (MdSheet.available && !MdSheet.busy) {
    final native = await _nativeLogin();
    if (native.shown || native.result != null) return native.result;
  }
  await MdSheet.waitUntilIdle();
  return MdShellRouteObserver.instance.withFormOverlay(fallback);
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
  var codeRevision = 0;
  var backRequested = false;
  Future<void>? pendingSubmit;

  Map<String, Object?> credentials() {
    final oidc = c.oidcProvider;
    final providers = [
      for (final p in c.oidcProviders)
        if (p is Map && '${p['name'] ?? ''}'.isNotEmpty) '${p['name']}',
    ];
    final optionsError = c.optionsError != null;
    final canCopy = c.oidcUrl != null;
    return {
      'title': tr('登录 {0} 账号', [mdAppName]),
      'width': 400,
      if (isMacOS)
        'accountAuth': {
          'kind': 'login',
          'switchPrompt': tr('还没有账号？'),
          'browser': tr('用浏览器登录'),
          'or': tr('或'),
          'note': tr('登录后，同账号的设备会自动出现在「我的设备」里，服务器设置也会同步。'),
          'showPassword': tr('显示密码'),
          'hidePassword': tr('隐藏密码'),
        },
      if (oidc != null)
        'message': [
          '${_providerLabel(oidc)}：${c.oidcStatus ?? ''}',
          if (canCopy) tr('浏览器未打开？复制链接后在浏览器中打开。'),
        ].join('\n')
      else if (c.loadingOptions && (hidePassword || optionsError))
        'message': tr('正在获取登录方式…')
      else if (optionsError)
        'message': tr('无法获取其他登录方式')
      else if (hidePassword && providers.isEmpty)
        'message': tr('账号密码登录已关闭，且没有可用的其他登录方式'),
      'groups': [
        if (!hidePassword)
          {
            'rows': [
              {
                't': 'field',
                'id': 'username',
                'label': tr('用户名'),
                'placeholder': tr('用户名或邮箱'),
                'value': c.username,
                'rev': '0',
              },
              {
                't': 'field',
                'id': 'password',
                'label': tr('密码'),
                'value': c.password,
                'secure': true,
                'rev': '0',
              },
            ],
          },
        if (oidc == null && providers.isNotEmpty)
          {
            'rows': [
              for (final p in providers)
                {
                  't': 'button',
                  'title': _providerLabel(p),
                  'buttons': [
                    {
                      'id': 'oidc:$p',
                      'label': tr('登录'),
                      'enabled': c.canStartOidc() && !c.busy,
                    },
                  ],
                },
            ],
          },
      ],
      if (c.error != null) 'error': c.error,
      'buttons': [
        if (oidc == null)
          {
            'id': 'register',
            'label': tr('注册'),
            'leading': true,
            'enabled': !c.busy,
          },
        if (oidc == null && optionsError)
          {
            'id': 'retry',
            'label': tr('重试'),
            'leading': true,
            'enabled': !c.loadingOptions,
          },
        if (canCopy)
          {
            'id': 'copy',
            'label': translate('Copy to clipboard'),
            'leading': true,
          },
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
    final email = twoFactor ? null : c.verificationUser?.email;
    return {
      'title': twoFactor ? tr('两步验证') : tr('邮箱验证'),
      'width': 380,
      if (isMacOS) 'accountAuth': {'kind': 'verification'},
      'message': [
        if (email != null && email.isNotEmpty) email,
        twoFactor
            ? tr('请输入身份验证器中的 6 位验证码。')
            : tr('验证码已发送到你的邮箱，请输入 6 位验证码。'),
      ].join('\n'),
      'groups': [
        {
          'rows': [
            {
              't': 'field',
              'id': 'code',
              'label': tr('验证码'),
              'placeholder': tr('请输入验证码'),
              'value': c.verificationCode,
              'rev': '$codeRevision',
            },
          ],
        },
      ],
      if (c.error != null) 'error': c.error,
      'buttons': [
        {'id': 'back', 'label': translate('Back'), 'cancel': true},
        {
          'id': 'verify',
          'label': c.submitting ? tr('正在验证…') : translate('Verify'),
          'primary': true,
          'enabled': !c.busy,
        },
      ],
    };
  }

  Future<void> submit(MdSheet sheet) async {
    try {
      if (await c.submit()) {
        result = true;
        await sheet.close();
      } else if (backRequested) {
        await c.cancel();
      }
    } finally {
      pendingSubmit = null;
      backRequested = false;
      sheet.refresh();
    }
  }

  final shown = await MdSheet.show(
    replaceExisting: false,
    fallbackOnShellFailure: true,
    listen: [c],
    build: () =>
        c.pendingStep == null || backRequested ? credentials() : code(),
    onEvent: (sheet, id, value) async {
      if (result == true || register) return sheet.close();
      switch (id) {
        case 'cancel':
          if (c.oidcProvider != null) {
            unawaited(c.cancel());
            return;
          }
          result = false;
          return sheet.close();
        case 'back':
          if (c.pendingStep == null || backRequested) return;
          codeRevision++;
          if (pendingSubmit == null) {
            unawaited(c.cancel());
          } else {
            // The request can still commit a login. Release the code view
            // while it settles, then return to the credentials on failure.
            backRequested = true;
            sheet.refresh();
          }
          return;
        case 'register':
          if (c.busy || c.pendingStep != null) return;
          register = true;
          result = false;
          return sheet.close();
        case 'retry':
          unawaited(c.loadOidcProviders());
          return;
        case 'copy':
          final url = c.oidcUrl;
          if (url == null) return;
          try {
            await Clipboard.setData(ClipboardData(text: url));
            showToast(translate('Copied'));
          } catch (_) {
            showToast(translate('Failed'));
          }
          return;
        case 'login':
        case 'verify':
          if (pendingSubmit != null || c.busy) return;
          if (id == 'login' && c.pendingStep == null && !hidePassword) {
            c.setField('username', mdSheetField(value, 'username'));
            c.setField('password', mdSheetField(value, 'password'));
          } else if (id == 'verify' && c.pendingStep != null) {
            c.setField('verificationCode', mdSheetField(value, 'code'));
          } else {
            return;
          }
          pendingSubmit = submit(sheet);
          return;
      }
      if (id.startsWith('oidc:') && !c.busy && c.canStartOidc()) {
        unawaited(c.loginWithOidc(id.substring(5)).then((ok) async {
          if (ok) {
            result = true;
            await sheet.close();
          }
        }));
      }
    },
  );
  try {
    await pendingSubmit;
    if (result != true) await c.cancel();
  } finally {
    c.dispose();
  }
  if (result == true) await UserModel.updateOtherModels();
  if (register) unawaited(mdRegister());
  return (shown: shown, result: result);
}
