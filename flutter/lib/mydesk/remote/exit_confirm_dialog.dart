import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'session_state.dart';

const _skipExitConfirm = 'mydesk-skip-exit-confirm';

Future<bool> confirmMyDeskSessionExit(
    BuildContext context, DesktopTabController controller, String id) async {
  final page = controller.widget(id);
  if (page is! RemotePage) return false;
  if (bind.getLocalFlutterOption(k: _skipExitConfirm) == 'Y') return true;

  final state = page.toolbarState as MyDeskSessionState;
  state.connected.value?.inputModel.enterOrLeave(false);
  final skip = await showDialog<bool>(
    context: context,
    builder: (_) => _ExitConfirmDialog(
        deviceName: myDeskDeviceName(page.id, state.connected.value)),
  );
  if (skip == null ||
      !context.mounted ||
      !identical(controller.widget(id), page)) {
    return false;
  }
  if (skip) {
    await bind.setLocalFlutterOption(k: _skipExitConfirm, v: 'Y');
  }
  return context.mounted && identical(controller.widget(id), page);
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
      icon: const Icon(Icons.info_rounded, color: Color(0xff2877f5), size: 38),
      title: const Text('退出远程连接'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('确定要退出与「${widget.deviceName}」的远程连接吗？'),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('不再提示'),
            value: _skip,
            onChanged: (value) => setState(() => _skip = value ?? false),
          ),
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          style:
              FilledButton.styleFrom(backgroundColor: const Color(0xff2877f5)),
          onPressed: () => Navigator.pop(context, _skip),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
