import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';

import '../account.dart';
import '../theme.dart';
import '../brand.dart';
import '../i18n/i18n.dart';

class MdLoginDialog extends CustomAlertDialog {
  MdLoginDialog({
    super.key,
    required Widget content,
    required VoidCallback onCancel,
    super.onSubmit,
  }) : super(
          onCancel: onCancel,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              content,
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => openMdAccountCenter(register: true),
                  child: Text(tr('没有账号？注册')),
                ),
              ),
            ],
          ),
          contentBoxConstraints: const BoxConstraints(maxWidth: 344),
          titlePadding: const EdgeInsets.fromLTRB(24, 16, 16, 0),
          title: Row(
            children: [
              Expanded(
                child: Text(tr('登录 {0} 账号', [mdAppName]), style: MdText.h2),
              ),
              IconButton(
                tooltip: translate('Close'),
                onPressed: onCancel,
                color: MdColors.textSecondary,
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
        );

  @override
  Widget build(BuildContext context) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(MdSizes.radius),
      borderSide: const BorderSide(color: MdColors.cardBorder),
    );
    const colors = ColorScheme.light(
      primary: MdColors.accent,
      surface: MdColors.contentBg,
      onSurface: MdColors.textPrimary,
    );
    final theme = MyTheme.lightTheme;
    return Theme(
      data: theme.copyWith(
        colorScheme: colors,
        dividerColor: MdColors.divider,
        dialogTheme: theme.dialogTheme.copyWith(
          backgroundColor: MdColors.contentBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: MdColors.cardBorder),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: MdColors.cardBg,
          labelStyle: MdText.body.copyWith(color: MdColors.textSecondary),
          hintStyle: MdText.caption,
          prefixIconColor: MdColors.textMuted,
          border: border,
          enabledBorder: border,
          focusedBorder: border.copyWith(
            borderSide: const BorderSide(color: MdColors.accent),
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: MdColors.accent,
            foregroundColor: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(MdSizes.radius),
            ),
          ),
        ),
      ),
      child: super.build(context),
    );
  }
}
