// Account login dialog in MyDesk chrome. All state and behaviour (validation,
// login request, 2FA hand-off, OIDC polling) stay in upstream
// common/widgets/login.dart; the overlay passes them in here and only the
// presentation is ours. OIDC provider buttons keep upstream WidgetOP for the
// auth flow and are restyled through [MdOidcStyle].
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:flutter_hbb/common.dart' show CustomAlertDialog;

import '../account.dart';
import '../brand.dart';
import '../i18n/i18n.dart';
import '../theme.dart';
import 'md_dialog.dart';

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
                        onTap: () => openMdAccountCenter(register: true)),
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
                style:
                    const TextStyle(fontSize: 12, color: MdColors.textMuted),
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
              style:
                  const TextStyle(fontSize: 12.5, color: MdColors.textMuted),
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
  const _LoginField({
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
    const red = Color(0xFFFF3B30);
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

class _PrimaryButton extends StatelessWidget {
  final String label;
  final bool busy;
  final VoidCallback? onTap;
  const _PrimaryButton({required this.label, this.busy = false, this.onTap});

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 38,
        child: TextButton(
          style: TextButton.styleFrom(
            backgroundColor: onTap != null || busy
                ? MdColors.accent
                : MdColors.actionDisabled,
            foregroundColor: Colors.white,
            disabledForegroundColor: Colors.white,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          ),
          onPressed: onTap,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (busy) ...[
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: Colors.white),
              ),
              const SizedBox(width: 8),
            ],
            Text(label,
                style:
                    const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          ]),
        ),
      );
}

class _SecondaryButton extends StatelessWidget {
  final String label;
  final Widget icon;
  final VoidCallback? onTap;
  const _SecondaryButton(
      {required this.label, required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 38,
        width: double.infinity,
        child: OutlinedButton(
          style: OutlinedButton.styleFrom(
            backgroundColor: Colors.white,
            foregroundColor: MdColors.textPrimary,
            disabledForegroundColor: MdColors.textTertiary,
            side: const BorderSide(color: MdColors.cardBorder),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          ),
          onPressed: onTap,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(width: 18, height: 18, child: FittedBox(child: icon)),
            const SizedBox(width: 8),
            Flexible(
              child: Text(label,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 13.5, fontWeight: FontWeight.w500)),
            ),
          ]),
        ),
      );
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
