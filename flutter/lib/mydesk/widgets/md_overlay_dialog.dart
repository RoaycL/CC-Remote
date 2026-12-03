// Adapter for upstream OverlayDialogManager.show(), whose builder must return a
// CustomAlertDialog: renders MyDesk dialog chrome instead of the Material one.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show CustomAlertDialog;

import '../theme.dart';

class MdOverlayDialog extends CustomAlertDialog {
  final Widget child;
  final VoidCallback? onEscape;

  MdOverlayDialog({super.key, required this.child, this.onEscape})
      : super(content: const SizedBox.shrink());

  @override
  Widget build(BuildContext context) {
    return mdThemed(CallbackShortcuts(
      bindings: {
        if (onEscape != null)
          const SingleActivator(LogicalKeyboardKey.escape): onEscape!,
      },
      child: FocusScope(autofocus: true, child: child),
    ));
  }
}
