// Shared dialog chrome: frame (glass on macOS, flat card elsewhere), buttons,
// confirm and single-field input dialogs. Used instead of Material
// AlertDialog so every popup matches the rest of the UI.
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import 'popover.dart';
import '../i18n/i18n.dart';
import '../native/md_native.dart';
import '../native/md_sheet.dart';

/// Opens [builder] as a centered modal with the shared barrier and a short
/// fade/scale transition.
Future<T?> showMdDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: tr('关闭'),
    barrierColor: Colors.black.mdAlpha(0.18),
    transitionDuration: const Duration(milliseconds: 150),
    pageBuilder: (ctx, _, __) => mdThemed(Builder(builder: builder)),
    transitionBuilder: (_, a, __, child) {
      final c = CurvedAnimation(parent: a, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: c,
        child: ScaleTransition(
            scale: Tween(begin: 0.97, end: 1.0).animate(c), child: child),
      );
    },
  );
}

/// Card with a title row, body and a right-aligned action row.
class MdDialogFrame extends StatelessWidget {
  final String? title;
  final Widget? titleTrailing;
  final Widget child;
  final List<Widget> actions;
  final Widget? leadingAction;
  final double width;
  final EdgeInsets padding;
  // Windows-only shell overrides for dialogs that copy a specific UU window.
  final double? winRadius;
  final Color? winBorder;

  const MdDialogFrame({
    super.key,
    this.title,
    this.titleTrailing,
    required this.child,
    this.actions = const [],
    this.leadingAction,
    this.width = 380,
    this.padding = const EdgeInsets.fromLTRB(22, 20, 22, 16),
    this.winRadius,
    this.winBorder,
  });

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.of(context).size.height - 80;
    return Center(
      child: Material(
        type: MaterialType.transparency,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: width, maxHeight: maxH),
          child: MdGlass(
            glass: (defaultTargetPlatform == TargetPlatform.macOS),
            radius: (defaultTargetPlatform == TargetPlatform.macOS)
                ? 16
                : MdWin.on
                    ? winRadius ?? 10
                    : 10,
            borderColor: MdWin.on ? winBorder : null,
            padding: padding,
            child: SizedBox(
              width: width,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (title != null) ...[
                    Row(children: [
                      Expanded(
                        child: Text(title!,
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: MdColors.primaryText(context))),
                      ),
                      if (titleTrailing != null) titleTrailing!,
                    ]),
                    const SizedBox(height: 14),
                  ],
                  Flexible(child: child),
                  if (actions.isNotEmpty || leadingAction != null) ...[
                    const SizedBox(height: 18),
                    Row(children: [
                      if (leadingAction != null) leadingAction!,
                      const Spacer(),
                      for (var i = 0; i < actions.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        actions[i],
                      ],
                    ]),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum MdButtonKind { normal, primary, danger, plain }

class MdButton extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  final MdButtonKind kind;
  final IconData? icon;
  const MdButton(
      {super.key,
      required this.label,
      this.onTap,
      this.kind = MdButtonKind.normal,
      this.icon});

  @override
  Widget build(BuildContext context) {
    final (Color bg, Color fg) = switch (kind) {
      MdButtonKind.primary => (MdColors.accent, Colors.white),
      MdButtonKind.danger => (
          MdColors.adaptive(context, MdColors.danger, MdColors.darkDanger),
          Colors.white,
        ),
      MdButtonKind.normal => (
          MdColors.adaptive(
              context, Colors.black.mdAlpha(0.06), MdColors.darkBorder),
          MdColors.primaryText(context),
        ),
      MdButtonKind.plain => (Colors.transparent, MdColors.accent),
    };
    final enabled = onTap != null;
    // UU dialog buttons: 68×32 on Windows, 118×36 on macOS.
    final mac = (defaultTargetPlatform == TargetPlatform.macOS);
    return SizedBox(
      height: mac ? 36 : 32,
      child: TextButton(
        style: TextButton.styleFrom(
          minimumSize: Size(mac ? 118 : 68, mac ? 36 : 32),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          backgroundColor: enabled ? bg : bg.mdAlpha(0.5),
          foregroundColor: fg,
          disabledForegroundColor: fg.mdAlpha(0.6),
          // UU Windows uikit buttons (QSS 192–224) are R4.
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(MdWin.on ? 4 : 7)),
        ),
        onPressed: onTap,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[
            Icon(icon, size: 15),
            const SizedBox(width: 5),
          ],
          Text(label, style: const TextStyle(fontSize: 13)),
        ]),
      ),
    );
  }
}

/// Yes/no confirmation. Returns true only when confirmed.
Future<bool> showMdConfirm(
  BuildContext context, {
  required String title,
  required String message,
  String? confirmLabel,
  bool destructive = false,
  bool tryNative = true,
  String? nativeStyle,
}) async {
  if (tryNative) {
    final native = await mdNativeAlert(
      title: title,
      message: message,
      buttons: [confirmLabel ?? tr('确定'), tr('取消')],
      style: nativeStyle ?? (destructive ? 'warning' : 'info'),
      cancel: 1,
      destructive: destructive ? 0 : null,
    );
    if (native != null) return native.button == 0;
  }
  // A native form sheet would cover the Flutter dialog.
  if (!await MdSheet.closeOpen() || !context.mounted) return false;
  final ok = await showMdDialog<bool>(
    context,
    builder: (ctx) => MdDialogFrame(
      title: title,
      width: 360,
      actions: [
        MdButton(label: tr('取消'), onTap: () => Navigator.of(ctx).pop(false)),
        MdButton(
          label: confirmLabel ?? tr('确定'),
          kind: destructive ? MdButtonKind.danger : MdButtonKind.primary,
          onTap: () => Navigator.of(ctx).pop(true),
        ),
      ],
      child: Text(message,
          style: TextStyle(
              fontSize: 13, height: 1.5, color: MdColors.secondaryText(ctx))),
    ),
  );
  return ok == true;
}

/// Single text field dialog. Returns the trimmed text, or null if cancelled.
Future<String?> showMdTextInput(
  BuildContext context, {
  required String title,
  String initial = '',
  String hint = '',
  String? helper,
  String? confirmLabel,
}) async {
  // macOS: a native alert sheet with a text field.
  final native = await mdNativeAlert(
    title: title,
    message: helper ?? '',
    buttons: [confirmLabel ?? tr('保存'), tr('取消')],
    cancel: 1,
    input: (secure: false, placeholder: hint, value: initial),
  );
  if (native != null) return native.button == 0 ? native.text.trim() : null;
  // A native form sheet would cover the Flutter dialog.
  if (!await MdSheet.closeOpen() || !context.mounted) return null;
  return showMdDialog<String>(
    context,
    builder: (ctx) => _TextInputDialog(
        title, initial, hint, helper, confirmLabel ?? tr('保存')),
  );
}

class _TextInputDialog extends StatefulWidget {
  final String title, initial, hint, confirmLabel;
  final String? helper;
  const _TextInputDialog(
      this.title, this.initial, this.hint, this.helper, this.confirmLabel);

  @override
  State<_TextInputDialog> createState() => _TextInputDialogState();
}

class _TextInputDialogState extends State<_TextInputDialog> {
  late final _ctrl = TextEditingController(text: widget.initial)
    ..selection =
        TextSelection(baseOffset: 0, extentOffset: widget.initial.length);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_ctrl.text.trim());

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: MdDialogFrame(
        title: widget.title,
        width: 360,
        actions: [
          MdButton(label: tr('取消'), onTap: () => Navigator.of(context).pop()),
          MdButton(
              label: widget.confirmLabel,
              kind: MdButtonKind.primary,
              onTap: _submit),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MdTextField(
                controller: _ctrl,
                hint: widget.hint,
                autofocus: true,
                onSubmitted: (_) => _submit()),
            if (widget.helper != null) ...[
              const SizedBox(height: 8),
              Text(widget.helper!,
                  style: TextStyle(
                      fontSize: 11.5, color: MdColors.mutedText(context))),
            ],
          ],
        ),
      ),
    );
  }
}

/// Rounded text field used in dialogs.
class MdTextField extends StatelessWidget {
  final TextEditingController controller;
  final String hint;
  final bool autofocus;
  final ValueChanged<String>? onSubmitted;
  const MdTextField(
      {super.key,
      required this.controller,
      this.hint = '',
      this.autofocus = false,
      this.onSubmitted});

  @override
  Widget build(BuildContext context) {
    // UU: inputs radius 4 with a black 24/255 border (Windows QSS); focus
    // ring color-textfield-focus-border-color #7DAAF0 (macOS).
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(4),
          borderSide: BorderSide(color: c, width: w),
        );
    return TextField(
      controller: controller,
      autofocus: autofocus,
      onSubmitted: onSubmitted,
      cursorColor: MdColors.accent,
      style: TextStyle(fontSize: 14, color: MdColors.primaryText(context)),
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: TextStyle(fontSize: 14, color: MdColors.mutedText(context)),
        filled: true,
        fillColor:
            MdColors.adaptive(context, Colors.white, MdColors.darkSurface),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        enabledBorder: border(MdColors.adaptive(
            context, const Color(0x18000000), MdColors.darkOutline)),
        focusedBorder: border(MdColors.focusBorder),
      ),
    );
  }
}
