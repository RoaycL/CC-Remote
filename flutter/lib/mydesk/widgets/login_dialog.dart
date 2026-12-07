import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:flutter_hbb/common.dart'
    show CustomAlertDialog, gFFI, showToast;

import '../account.dart' show openMdAccountCenter;
import '../account/md_login_controller.dart';
import '../account/md_register_sheet.dart' show mdRegister;
import '../account/register_model.dart';
import '../brand.dart';
import '../i18n/i18n.dart';
import '../native/md_shell.dart';
import '../theme.dart';
import 'md_dialog.dart';
import 'md_overlay_dialog.dart';
import '../account/md_login_sheet.dart';

// Extends CustomAlertDialog only because upstream DialogBuilder must return
// one; build() is fully replaced.
class MdLoginDialog extends CustomAlertDialog {
  final TextEditingController username;
  final TextEditingController password;
  final FocusNode userFocusNode;
  final String? usernameMsg;
  final String? passwordMsg;
  final bool isInProgress;
  final RxString curOP;
  final bool showUserPass;
  final VoidCallback onLogin;
  final VoidCallback onClose;
  final RxList loginOptions;
  final Rxn<Object> optionsError;
  final RxBool optionsInProgress;
  final VoidCallback onRetryOptions;
  final Widget Function(Map op) buildOidc;

  MdLoginDialog({
    super.key,
    required this.username,
    required this.password,
    required this.userFocusNode,
    required this.usernameMsg,
    required this.passwordMsg,
    required this.isInProgress,
    required this.curOP,
    required this.showUserPass,
    required this.onLogin,
    required this.onClose,
    required this.loginOptions,
    required this.optionsError,
    required this.optionsInProgress,
    required this.onRetryOptions,
    required this.buildOidc,
  }) : super(content: const SizedBox.shrink());

  @override
  Widget build(BuildContext context) {
    return mdThemed(CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): onClose,
      },
      child: FocusScope(
        autofocus: true,
        child: MdDialogFrame(
          width: 360,
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 18),
          title: tr('登录 {0} 账号', [mdAppName]),
          titleTrailing: _CloseButton(onTap: onClose),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showUserPass) ..._userPass(),
                _oidc(),
                const SizedBox(height: 14),
                Center(
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(tr('还没有账号？'),
                        style: const TextStyle(
                            fontSize: 12.5, color: MdColors.textSecondary)),
                    _Link(
                        label: tr('注册'),
                        onTap: () {
                          onClose();
                          mdRegister();
                        }),
                  ]),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
  }

  List<Widget> _userPass() => [
        _LoginField(
          controller: username,
          focusNode: userFocusNode,
          hint: tr('用户名'),
          icon: Icons.person_outline_rounded,
          error: usernameMsg,
          onSubmitted: onLogin,
        ),
        const SizedBox(height: 10),
        _LoginField(
          controller: password,
          hint: tr('密码'),
          icon: Icons.lock_outline_rounded,
          error: passwordMsg,
          obscure: true,
          onSubmitted: onLogin,
        ),
        const SizedBox(height: 16),
        Obx(() => _PrimaryButton(
              label: isInProgress ? tr('正在登录…') : tr('登录'),
              busy: isInProgress,
              onTap: curOP.value.isEmpty && !isInProgress ? onLogin : null,
            )),
      ];

  Widget _oidc() => Obx(() {
        final error = optionsError.value;
        final loading = optionsInProgress.value;
        if (error != null) {
          return Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Column(children: [
              Text(
                loading ? tr('正在获取登录方式…') : tr('无法获取其他登录方式'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: MdColors.textMuted),
              ),
              if (!loading) _Link(label: tr('重试'), onTap: onRetryOptions),
            ]),
          );
        }
        if (!showUserPass && loginOptions.isEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              loading ? tr('正在获取登录方式…') : tr('账号密码登录已关闭，且没有可用的其他登录方式'),
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12.5, color: MdColors.textMuted),
            ),
          );
        }
        if (loginOptions.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (showUserPass)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Row(children: [
                  const Expanded(child: Divider(height: 1)),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text(tr('或'),
                        style: const TextStyle(
                            fontSize: 12, color: MdColors.textTertiary)),
                  ),
                  const Expanded(child: Divider(height: 1)),
                ]),
              ),
            MdOidcStyle(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < loginOptions.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    buildOidc(loginOptions[i] as Map),
                  ],
                ],
              ),
            ),
          ],
        );
      });
}

/// Marks a subtree whose upstream OIDC buttons (ButtonOP) render in MyDesk
/// style; the overlay makes ButtonOP.build defer to [buildButton].
class MdOidcStyle extends InheritedWidget {
  const MdOidcStyle({super.key, required super.child});

  static MdOidcStyle? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MdOidcStyle>();

  Widget buildButton(String label, Widget icon, VoidCallback? onTap) =>
      _SecondaryButton(label: label, icon: icon, onTap: onTap);

  @override
  bool updateShouldNotify(MdOidcStyle oldWidget) => false;
}

class _LoginField extends StatefulWidget {
  final TextEditingController controller;
  final FocusNode? focusNode;
  final String hint;
  final IconData icon;
  final String? error;
  final bool obscure;
  final VoidCallback onSubmitted;
  final TextInputAction? action;
  const _LoginField({
    this.action,
    required this.controller,
    this.focusNode,
    required this.hint,
    required this.icon,
    required this.error,
    this.obscure = false,
    required this.onSubmitted,
  });

  @override
  State<_LoginField> createState() => _LoginFieldState();
}

class _LoginFieldState extends State<_LoginField> {
  late bool _hidden = widget.obscure;

  @override
  Widget build(BuildContext context) {
    final hasError = widget.error != null && widget.error!.isNotEmpty;
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(9),
          borderSide: BorderSide(color: c, width: w),
        );
    const red = Color(0xFFE63E2A);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: 40,
          child: TextField(
            controller: widget.controller,
            focusNode: widget.focusNode,
            obscureText: _hidden,
            textInputAction: widget.action,
            onSubmitted: (_) => widget.onSubmitted(),
            cursorColor: MdColors.accent,
            cursorWidth: 1.5,
            textAlignVertical: TextAlignVertical.center,
            style: const TextStyle(fontSize: 14, color: MdColors.textPrimary),
            decoration: InputDecoration(
              isDense: true,
              hintText: widget.hint,
              hintStyle:
                  const TextStyle(fontSize: 14, color: MdColors.textTertiary),
              filled: true,
              fillColor: const Color(0xFFF4F5F7),
              contentPadding: const EdgeInsets.symmetric(vertical: 11),
              prefixIcon:
                  Icon(widget.icon, size: 18, color: MdColors.textMuted),
              prefixIconConstraints:
                  const BoxConstraints(minWidth: 40, minHeight: 40),
              suffixIcon: widget.obscure
                  ? IconButton(
                      splashRadius: 16,
                      iconSize: 17,
                      color: MdColors.textMuted,
                      tooltip: _hidden ? tr('显示密码') : tr('隐藏密码'),
                      icon: Icon(_hidden
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () => setState(() => _hidden = !_hidden),
                    )
                  : null,
              border: border(Colors.transparent),
              enabledBorder:
                  border(hasError ? red.mdAlpha(0.6) : Colors.transparent),
              focusedBorder: border(hasError ? red : MdColors.accent, 1.5),
            ),
          ),
        ),
        if (hasError)
          Padding(
            padding: const EdgeInsets.only(top: 5, left: 4),
            child: Text(widget.error!,
                style: const TextStyle(fontSize: 12, color: red)),
          ),
      ],
    );
  }
}

// Drawn by hand: inside upstream dialogs the desktop button theme painted an
// opaque white hover layer over TextButton, hiding the label.
class _PrimaryButton extends StatefulWidget {
  final String label;
  final bool busy;
  final VoidCallback? onTap;
  const _PrimaryButton({required this.label, this.busy = false, this.onTap});

  @override
  State<_PrimaryButton> createState() => _PrimaryButtonState();
}

class _PrimaryButtonState extends State<_PrimaryButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    Color fill;
    if (!enabled && !widget.busy) {
      fill = MdColors.actionDisabled;
    } else if (enabled && _down) {
      fill = const Color(0xFF1F66D6);
    } else if (enabled && _hover) {
      fill = MdColors.accentLight;
    } else {
      fill = MdColors.accent;
    }
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() {
          _hover = false;
          _down = false;
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: enabled ? () => setState(() => _down = false) : null,
          onTapUp: enabled ? (_) => setState(() => _down = false) : null,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (widget.busy) ...[
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white),
                ),
                const SizedBox(width: 8),
              ],
              Text(widget.label,
                  style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: Colors.white)),
            ]),
          ),
        ),
      ),
    );
  }
}

class _SecondaryButton extends StatefulWidget {
  final String label;
  final Widget icon;
  final VoidCallback? onTap;
  const _SecondaryButton(
      {required this.label, required this.icon, required this.onTap});

  @override
  State<_SecondaryButton> createState() => _SecondaryButtonState();
}

class _SecondaryButtonState extends State<_SecondaryButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: 38,
            width: double.infinity,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: enabled && _hover ? MdColors.cardHover : Colors.white,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: MdColors.cardBorder),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(
                  width: 18, height: 18, child: FittedBox(child: widget.icon)),
              const SizedBox(width: 8),
              Flexible(
                child: Text(widget.label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: enabled
                            ? MdColors.textPrimary
                            : MdColors.textTertiary)),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Link extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _Link({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) => TextButton(
        style: TextButton.styleFrom(
          foregroundColor: MdColors.accent,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          minimumSize: const Size(0, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onTap,
        child: Text(label,
            style:
                const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
      );
}

class _CloseButton extends StatelessWidget {
  final VoidCallback onTap;
  const _CloseButton({required this.onTap});

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: tr('关闭'),
        onPressed: onTap,
        splashRadius: 14,
        iconSize: 18,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
        color: MdColors.textMuted,
        icon: const Icon(Icons.close_rounded),
      );
}

// ---------------------------------------------------------------------------
// Registration uses the API server's image captcha.

const _kRegisterTag = 'md-register';

Future<void> showMdRegisterDialog() async {
  await MdShellRouteObserver.instance.withFormOverlay(
    () => gFFI.dialogManager.show<void>(
      (setState, close, context) => MdOverlayDialog(
        onEscape: () => close(),
        child: _RegisterForm(close: () => close()),
      ),
      tag: _kRegisterTag,
    ),
  );
}

class _RegisterForm extends StatefulWidget {
  final VoidCallback close;
  const _RegisterForm({required this.close});

  @override
  State<_RegisterForm> createState() => _RegisterFormState();
}

class _RegisterFormState extends State<_RegisterForm> {
  final _controller = MdLoginController(mode: MdLoginMode.register);
  final _username = TextEditingController();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _captcha = TextEditingController();
  final _userFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _controller.addListener(_changed);
    _controller.loadCaptcha();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _userFocus.requestFocus();
    });
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.dispose();
    for (final c in [_username, _email, _password, _confirm, _captcha]) {
      c.dispose();
    }
    _userFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_controller.busy) return;
    _controller.setField('username', _username.text);
    _controller.setField('email', _email.text);
    _controller.setField('password', _password.text);
    _controller.setField('confirm', _confirm.text);
    _controller.setField('captchaAnswer', _captcha.text);
    await _controller.submit();
    if (!mounted) return;
    if (_controller.registered) {
      widget.close();
      showToast(tr('注册成功，请登录'));
      mdLogin();
    } else if (_controller.captchaAnswer.isEmpty) {
      _captcha.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _controller.busy;
    final formError = _controller.registrationFormError;
    return MdDialogFrame(
      width: 360,
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 18),
      title: tr('注册 {0} 账号', [mdAppName]),
      titleTrailing: _CloseButton(onTap: widget.close),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _LoginField(
              controller: _username,
              focusNode: _userFocus,
              hint: tr('用户名'),
              icon: Icons.person_outline_rounded,
              error: _controller.errorFor('username'),
              action: TextInputAction.next,
              onSubmitted: _submit,
            ),
            const SizedBox(height: 10),
            _LoginField(
              controller: _email,
              hint: _controller.emailRequired ? tr('邮箱') : tr('邮箱（选填）'),
              icon: Icons.mail_outline_rounded,
              error: _controller.errorFor('email'),
              action: TextInputAction.next,
              onSubmitted: _submit,
            ),
            const SizedBox(height: 10),
            _LoginField(
              controller: _password,
              hint: tr('密码（{0}–32 位）', ['${_controller.minPasswordLength}']),
              icon: Icons.lock_outline_rounded,
              error: _controller.errorFor('password'),
              obscure: true,
              action: TextInputAction.next,
              onSubmitted: _submit,
            ),
            const SizedBox(height: 10),
            _LoginField(
              controller: _confirm,
              hint: tr('确认密码'),
              icon: Icons.lock_outline_rounded,
              error: _controller.errorFor('confirm'),
              obscure: true,
              action: TextInputAction.next,
              onSubmitted: _submit,
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _LoginField(
                    controller: _captcha,
                    hint: tr('验证码'),
                    icon: Icons.verified_user_outlined,
                    error: _controller.errorFor('captchaAnswer'),
                    onSubmitted: _submit,
                  ),
                ),
                const SizedBox(width: 8),
                _CaptchaImage(controller: _controller),
              ],
            ),
            if (formError != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(formError,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 12.5, color: Color(0xFFE63E2A))),
              ),
            const SizedBox(height: 16),
            _PrimaryButton(
              label: busy ? tr('正在注册…') : tr('注册'),
              busy: busy,
              onTap: busy ? null : _submit,
            ),
            const SizedBox(height: 14),
            Center(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(tr('已有账号？'),
                    style: const TextStyle(
                        fontSize: 12.5, color: MdColors.textSecondary)),
                _Link(
                    label: tr('去登录'),
                    onTap: () {
                      widget.close();
                      mdLogin();
                    }),
              ]),
            ),
            if (!busy)
              Center(
                child: _Link(
                  label: tr('在浏览器中注册'),
                  onTap: () => openMdAccountCenter(register: true),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// flutter_svg cannot parse percentage lengths (e.g. a background
// <rect width="100%">); swap them for the viewBox size.
String mdFlutterSafeSvg(String svg) {
  final box = RegExp(
          r'viewBox="\s*[-\d.]+[\s,]+[-\d.]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*"')
      .firstMatch(svg);
  if (box == null) return svg;
  return svg
      .replaceAll('width="100%"', 'width="${box[1]}"')
      .replaceAll('height="100%"', 'height="${box[2]}"');
}

class _CaptchaImage extends StatelessWidget {
  final MdLoginController controller;
  const _CaptchaImage({required this.controller});

  @override
  Widget build(BuildContext context) {
    final captcha = controller.captcha;
    final failed = captcha == null &&
        !controller.busy &&
        controller.captchaStatus != null &&
        controller.captchaStatus != MdRegisterStatus.success;
    Widget content;
    if (captcha != null) {
      content = SvgPicture.string(
        mdFlutterSafeSvg(captcha.svg),
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => Text(tr('点击重试'),
            style: const TextStyle(fontSize: 12, color: MdColors.accent)),
      );
    } else if (failed) {
      content = Text(tr('点击重试'),
          style: const TextStyle(fontSize: 12, color: MdColors.accent));
    } else {
      content = const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(
            strokeWidth: 2, color: MdColors.textMuted),
      );
    }
    return Tooltip(
      message: tr('看不清？换一张'),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: controller.busy ? null : controller.loadCaptcha,
          child: Container(
            width: 112,
            height: 40,
            alignment: Alignment.center,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: const Color(0xFFF4F5F7),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: MdColors.cardBorder),
            ),
            child: content,
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
Widget mdRegisterFormForTest(VoidCallback close) => _RegisterForm(close: close);

@visibleForTesting
String mdFlutterSafeSvgForTest(String svg) => mdFlutterSafeSvg(svg);
