// Restyles the upstream RustDesk dialogs (CustomAlertDialog / dialogButton,
// used by the password, 2FA, error and confirm popups) with the shared MyDesk
// dialog chrome, so every popup looks like the rest of the app.
// Wired in by custom/apply.py; upstream logic and content stay untouched.
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../theme.dart';
import 'md_dialog.dart';
import 'popover.dart';

const _kDanger = Color(0xFFFF3B30);

/// Desktop replacement for the Material AlertDialog inside CustomAlertDialog.
class MdLegacyDialog extends StatelessWidget {
  const MdLegacyDialog({
    super.key,
    this.title,
    required this.content,
    this.actions,
    this.contentBoxConstraints = const BoxConstraints(maxWidth: 500),
  });

  final Widget? title;
  final Widget content;
  final List<Widget>? actions;
  final BoxConstraints contentBoxConstraints;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context).size;
    final maxContent = contentBoxConstraints.maxWidth.isFinite
        ? contentBoxConstraints.maxWidth
        : 500.0;
    final maxW = (maxContent + 44).clamp(340.0, media.width - 48);
    final acts = actions ?? const <Widget>[];
    return Theme(
      data: mdLegacyDialogTheme(Theme.of(context)),
      child: Center(
        child: Material(
          type: MaterialType.transparency,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: 340,
              maxWidth: maxW,
              maxHeight: media.height - 80,
            ),
            child: MdGlass(
              glass: Platform.isMacOS,
              radius: Platform.isMacOS ? 16 : 10,
              padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
              child: IntrinsicWidth(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (title != null) ...[
                      DefaultTextStyle.merge(
                        style: const TextStyle(
                            fontSize: 16,
                            height: 1.3,
                            fontWeight: FontWeight.w700,
                            color: MdColors.textPrimary),
                        child: IconTheme.merge(
                          data: const IconThemeData(
                              size: 18, color: MdColors.accent),
                          child: title!,
                        ),
                      ),
                      const SizedBox(height: 14),
                    ],
                    Flexible(
                      child: SingleChildScrollView(
                        child: DefaultTextStyle.merge(
                          style: const TextStyle(
                              fontSize: 13.5,
                              height: 1.5,
                              color: MdColors.textSecondary),
                          child: ConstrainedBox(
                            constraints: contentBoxConstraints,
                            child: content,
                          ),
                        ),
                      ),
                    ),
                    if (acts.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                        children: acts,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Desktop replacement for upstream dialogButton(): the shared pill buttons.
/// Icons are dropped on purpose (MyDesk dialogs use text-only buttons).
Widget mdLegacyButton(String label, VoidCallback? onPressed, bool isOutline,
    ButtonStyle? buttonStyle) {
  var kind = isOutline ? MdButtonKind.normal : MdButtonKind.primary;
  final bg = buttonStyle?.backgroundColor?.resolve(<WidgetState>{});
  if (!isOutline && bg != null && _isRed(bg)) kind = MdButtonKind.danger;
  return MdButton(label: label, onTap: onPressed, kind: kind);
}

bool _isRed(Color c) {
  final hsv = HSVColor.fromColor(c);
  return (hsv.hue < 20 || hsv.hue > 340) &&
      hsv.saturation > 0.45 &&
      hsv.value > 0.5;
}

OutlineInputBorder _border(Color c, [double w = 1]) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(color: c, width: w),
    );

/// Theme for the content of restyled upstream dialogs: flat fields with the
/// label as placeholder, accent checkboxes/radios, compact list tiles.
ThemeData mdLegacyDialogTheme(ThemeData base) {
  WidgetStateProperty<Color?> selected(Color on, Color? off) =>
      WidgetStateProperty.resolveWith((s) {
        if (s.contains(WidgetState.disabled)) return on.mdAlpha(0.35);
        return s.contains(WidgetState.selected) ? on : off;
      });
  final buttonShape =
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(7));
  return base.copyWith(
    colorScheme: base.colorScheme.copyWith(
      primary: MdColors.accent,
      secondary: MdColors.accent,
      error: _kDanger,
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: MdColors.accent,
      selectionColor: MdColors.accent.mdAlpha(0.22),
      selectionHandleColor: MdColors.accent,
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      floatingLabelBehavior: FloatingLabelBehavior.never,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      labelStyle: const TextStyle(fontSize: 13.5, color: MdColors.textTertiary),
      hintStyle: const TextStyle(fontSize: 13.5, color: MdColors.textTertiary),
      helperStyle: const TextStyle(
          fontSize: 11.5, height: 1.45, color: MdColors.textTertiary),
      errorStyle: const TextStyle(fontSize: 11.5, color: _kDanger),
      prefixIconColor: MdColors.textTertiary,
      suffixIconColor: MdColors.textTertiary,
      prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
      suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
      border: _border(Colors.black.mdAlpha(0.12)),
      enabledBorder: _border(Colors.black.mdAlpha(0.12)),
      focusedBorder: _border(MdColors.accent, 1.5),
      errorBorder: _border(_kDanger),
      focusedErrorBorder: _border(_kDanger, 1.5),
      disabledBorder: _border(Colors.black.mdAlpha(0.06)),
    ),
    checkboxTheme: CheckboxThemeData(
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      side: BorderSide(color: Colors.black.mdAlpha(0.28), width: 1.2),
      fillColor: selected(MdColors.accent, Colors.transparent),
      checkColor: const WidgetStatePropertyAll(Colors.white),
    ),
    radioTheme: RadioThemeData(
      visualDensity: VisualDensity.compact,
      fillColor: selected(MdColors.accent, Colors.black.mdAlpha(0.35)),
    ),
    switchTheme: SwitchThemeData(
      trackColor: selected(MdColors.accent, Colors.black.mdAlpha(0.12)),
      thumbColor: const WidgetStatePropertyAll(Colors.white),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    listTileTheme: const ListTileThemeData(
      dense: true,
      visualDensity: VisualDensity.compact,
      horizontalTitleGap: 6,
      minLeadingWidth: 0,
      titleTextStyle: TextStyle(fontSize: 13, color: MdColors.textPrimary),
      subtitleTextStyle:
          TextStyle(fontSize: 12, color: MdColors.textTertiary),
    ),
    dividerTheme: DividerThemeData(
        color: Colors.black.mdAlpha(0.08), thickness: 1, space: 16),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: MdColors.accent,
        textStyle: const TextStyle(fontSize: 13),
        shape: buttonShape,
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        elevation: 0,
        backgroundColor: MdColors.accent,
        foregroundColor: Colors.white,
        minimumSize: const Size(0, 30),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        textStyle: const TextStyle(fontSize: 13),
        shape: buttonShape,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: MdColors.textPrimary,
        backgroundColor: Colors.black.mdAlpha(0.06),
        side: BorderSide.none,
        minimumSize: const Size(0, 30),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        textStyle: const TextStyle(fontSize: 13),
        shape: buttonShape,
      ),
    ),
  );
}
