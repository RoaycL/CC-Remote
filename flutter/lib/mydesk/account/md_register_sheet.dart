// macOS and Windows: 注册 as a native sheet,
// driven by MdLoginController in register mode. The server's SVG captcha is
// drawn to a PNG here and shown as a clickable picture after its field.
// [mdRegister] falls back to the Flutter form when sheets are unavailable.
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter_hbb/common.dart' show isMacOS, showToast;
import 'package:flutter_svg/flutter_svg.dart';

import '../account.dart' show openMdAccountCenter;
import '../brand.dart';
import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../widgets/login_dialog.dart'
    show mdFlutterSafeSvg, showMdRegisterDialog;
import 'md_login_controller.dart';
import 'md_login_sheet.dart' show mdLogin;
import 'register_model.dart';

/// Opens the register form; on success asks the user to log in.
Future<void> mdRegister() async {
  if (MdSheet.available && !MdSheet.busy && await _nativeRegister()) return;
  await MdSheet.waitUntilIdle();
  await showMdRegisterDialog();
}

/// The captcha as base64 PNG at 2x of the 96×28 picture, or null.
Future<String?> _captchaPng(String svg) async {
  try {
    final info = await vg.loadPicture(SvgStringLoader(mdFlutterSafeSvg(svg)), null);
    const w = 192, h = 56;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final src = info.size;
    if (src.width > 0 && src.height > 0) {
      final scale = (w / src.width) < (h / src.height)
          ? w / src.width
          : h / src.height;
      canvas.translate(
          (w - src.width * scale) / 2, (h - src.height * scale) / 2);
      canvas.scale(scale);
    }
    canvas.drawPicture(info.picture);
    info.picture.dispose();
    final image = await recorder.endRecording().toImage(w, h);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return bytes == null ? null : base64Encode(bytes.buffer.asUint8List());
  } catch (_) {
    return null;
  }
}

Future<bool> _nativeRegister() async {
  final c = MdLoginController(mode: MdLoginMode.register);
  var registered = false;
  var toLogin = false;
  var captchaRevision = 0;
  MdRegisterCaptcha? drawn;
  String? png;
  var drawFailed = false;
  Future<void>? pendingSubmit;
  MdSheet? open;

  // Redraws the picture whenever the server sends a new captcha.
  void syncCaptcha() {
    final captcha = c.captcha;
    if (identical(captcha, drawn)) return;
    drawn = captcha;
    png = null;
    drawFailed = false;
    if (captcha == null) return;
    captchaRevision++;
    unawaited(_captchaPng(captcha.svg).then((value) {
      if (!identical(drawn, captcha)) return;
      png = value;
      drawFailed = value == null;
      open?.refresh();
    }));
  }

  c.addListener(syncCaptcha);
  unawaited(c.loadCaptcha());

  Map<String, Object?> field(String id, String placeholder,
          {bool secure = false, int? maxLength, String rev = '0'}) =>
      {
        't': 'field',
        'id': id,
        'label': '',
        'placeholder': placeholder,
        if (id != 'captchaAnswer') 'value': c.field(id),
        'secure': secure,
        if (maxLength != null) 'maxLength': maxLength,
        'rev': rev,
      };

  Map<String, Object?> build() {
    final busy = c.busy;
    final failed = c.captcha == null &&
        !busy &&
        c.captchaStatus != null &&
        c.captchaStatus != MdRegisterStatus.success;
    return {
      'title': tr('注册 {0} 账号', [mdAppName]),
      'width': 380,
      if (isMacOS)
        'accountAuth': {
          'kind': 'register',
          'switchPrompt': tr('已有账号？'),
          'emailHint': tr('用于找回密码'),
          'captchaHint': tr('输入右侧字符'),
          'showPassword': tr('显示密码'),
          'hidePassword': tr('隐藏密码'),
        },
      'groups': [
        {
          'rows': [
            field('username', tr('用户名'), maxLength: 64),
            field('email', c.emailRequired ? tr('邮箱') : tr('邮箱（选填）'),
                maxLength: 128),
            field('password',
                tr('密码（{0}–32 位）', ['${c.minPasswordLength}']),
                secure: true, maxLength: 32),
            field('confirm', tr('确认密码'), secure: true, maxLength: 32),
            {
              ...field('captchaAnswer', tr('验证码'),
                  maxLength: 16, rev: '$captchaRevision'),
              'imageId': 'captcha',
              'imageTip': tr('看不清？换一张'),
              'imageEnabled': !busy,
              if (png != null)
                'image': png
              else
                'imageText': failed || drawFailed ? tr('点击重试') : '…',
            },
          ],
        },
        {
          'plain': true,
          'rows': [
            {
              't': 'button',
              'title': tr('网页账号中心'),
              'buttons': [
                {'id': 'web', 'label': tr('在浏览器中注册'), 'enabled': !busy},
              ],
            },
          ],
        },
      ],
      if (c.error != null) 'error': c.error,
      'buttons': [
        {
          'id': 'login',
          'label': tr('去登录'),
          'leading': true,
          'enabled': !busy,
        },
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {
          'id': 'register',
          'label': c.submitting ? tr('正在注册…') : tr('注册'),
          'primary': true,
          'enabled': !busy,
        },
      ],
    };
  }

  Future<void> submit(MdSheet sheet) async {
    try {
      await c.submit();
      if (c.registered) {
        registered = true;
        await sheet.close();
      } else if (c.captchaAnswer.isEmpty) {
        // A new captcha: the old answer is cleared from the field too.
        captchaRevision++;
      }
    } finally {
      pendingSubmit = null;
      if (!sheet.closed) sheet.refresh();
    }
  }

  final shown = await MdSheet.show(
    replaceExisting: false,
    listen: [c],
    build: build,
    onCreate: (sheet) => open = sheet,
    onEvent: (sheet, id, value) async {
      switch (id) {
        case 'cancel':
          return sheet.close();
        case 'login':
          if (c.busy) return;
          toLogin = true;
          return sheet.close();
        case 'captcha':
          if (!c.busy) unawaited(c.loadCaptcha());
          return;
        case 'web':
          if (!c.busy) await openMdAccountCenter(register: true);
          return;
        case 'register':
          if (pendingSubmit != null || c.busy) return;
          for (final f in [
            'username',
            'email',
            'password',
            'confirm',
            'captchaAnswer'
          ]) {
            c.setField(f, mdSheetField(value, f));
          }
          pendingSubmit = submit(sheet);
          return;
      }
    },
  );
  await pendingSubmit;
  c.removeListener(syncCaptcha);
  c.dispose();
  if (!shown) return false;
  if (registered) {
    showToast(tr('注册成功，请登录'));
    unawaited(mdLogin());
  } else if (toLogin) {
    unawaited(mdLogin());
  }
  return true;
}
