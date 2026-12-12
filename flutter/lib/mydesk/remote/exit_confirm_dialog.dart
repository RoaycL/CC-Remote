import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show MyTheme;
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../native/md_macos_session_dialog.dart';
import '../native/md_native.dart';
import '../native/md_remote_panels.dart';
import '../native/md_windows_session_cards.dart';
import 'session_state.dart';
import '../i18n/i18n.dart';

const _skipExitConfirm = 'mydesk-skip-exit-confirm';

Future<bool> canCloseMyDeskSession(
    BuildContext context, DesktopTabController controller, String id) async {
  final page = controller.widget(id);
  if (!context.mounted || page is! RemotePage) return false;

  bool current() => context.mounted && identical(controller.widget(id), page);
  if (bind.getLocalFlutterOption(k: _skipExitConfirm) != 'Y' &&
      !await _confirmExit(context, page, current)) {
    return false;
  }
  if (!current()) return false;
  final cancelled = await desktopTryShowTabAuditDialogCloseCancelled(
    id: id,
    tabController: controller,
  );
  return !cancelled && current();
}

Future<bool> _confirmExit(
    BuildContext context, RemotePage page, bool Function() current) async {
  final state = page.toolbarState as MyDeskSessionState;
  final ffi = state.connected.value;
  ffi?.inputModel.enterOrLeave(false);
  final owner = MdRemotePanels.enabled ? ffi?.dialogManager : null;
  final generation = owner == null ? null : mdNativeDismissCount(owner);
  bool valid() =>
      current() && (owner == null || mdNativeDismissCount(owner) == generation);
  final deviceName = myDeskDeviceName(page.id, ffi);
  final windows = mdWindowsSessionCardsEnabled && ffi != null;
  final title = tr('退出远程连接');
  final message = tr('确定要退出与「{0}」的远程连接吗？', [deviceName]);
  final checkbox = tr('不再提示');
  final session = mdMacSessionCardsEnabled && ffi != null
      ? MdMacSessionOwner.find(ffi.sessionId, ffi.dialogManager)
      : null;
  var native = await session?.show(
    layout: 'exit',
    title: title,
    message: message,
    buttons: [
      tr(MdI18n.current == MdLang.en ? '退出远控' : '退出'),
      tr('取消'),
    ],
    cancel: 1,
    checkbox: checkbox,
  );
  if (!valid()) return false;
  native ??= windows ? await mdWindowsSessionCard(
    ffi,
    title: title,
    message: message,
    buttons: [
      tr(MdI18n.current == MdLang.en ? '退出远控' : '退出'),
      tr('取消'),
    ],
    style: 'session-exit',
    cancel: 1,
    checkbox: checkbox,
  ) : await mdNativeAlert(
    title: title,
    message: message,
    buttons: [tr('确定'), tr('取消')],
    cancel: 1,
    checkbox: checkbox,
    owner: owner,
  );
  if (!valid()) return false;
  if (native != null) {
    if (native.button != 0) return false;
    if (native.checked) {
      await bind.setLocalFlutterOption(k: _skipExitConfirm, v: 'Y');
    }
    return true;
  }
  if (!context.mounted) return false;
  final skip = await showDialog<bool>(
    context: context,
    builder: (_) => Theme(
      data: MyTheme.lightTheme,
      child: _ExitConfirmDialog(deviceName: deviceName),
    ),
  );
  if (!valid()) return false;
  if (skip == true) {
    await bind.setLocalFlutterOption(k: _skipExitConfirm, v: 'Y');
  }
  return skip != null;
}

class _ExitConfirmDialog extends StatefulWidget {
  const _ExitConfirmDialog({required this.deviceName});

  final String deviceName;

  @override
  State<_ExitConfirmDialog> createState() => _ExitConfirmDialogState();
}

class _ExitConfirmDialogState extends State<_ExitConfirmDialog> {
  bool _skip = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      icon: const Icon(Icons.info_rounded, color: Color(0xFF3A7BFC), size: 38),
      title: Text(tr('退出远程连接')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('确定要退出与「{0}」的远程连接吗？', [widget.deviceName])),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(tr('不再提示')),
            value: _skip,
            onChanged: (value) => setState(() => _skip = value ?? false),
          ),
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
        FilledButton(
          style:
              FilledButton.styleFrom(backgroundColor: const Color(0xFF3A7BFC)),
          onPressed: () => Navigator.pop(context, _skip),
          child: Text(tr('确定')),
        ),
      ],
    );
  }
}
