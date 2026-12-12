// 端对端加密保险箱: the account's secrets, sealed on the device before they
// sync (custom/vault.rs, custom/vault_client.rs). This file is only the UI:
// every call goes to Rust through bind.mainMdVault, which never hands an
// item's plaintext back here.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;

import '../i18n/i18n.dart';
import '../native/md_native.dart';
import '../native/md_sheet.dart';
import '../settings/settings_native.dart' show MdNativeSettings;
import '../theme.dart';
import '../widgets/md_dialog.dart';

enum MdVaultState { unknown, signedOut, none, locked, unlocked, joining }

class MdVaultRequest {
  final String id, deviceName, code;
  const MdVaultRequest(this.id, this.deviceName, this.code);
}

class MdVault extends ChangeNotifier {
  MdVault._();
  static final instance = MdVault._();

  static const minPassphrase = 8;

  MdVaultState state = MdVaultState.unknown;
  String joinCode = '';
  List<MdVaultRequest> requests = const [];

  /// Item names (only while unlocked here).
  List<String> items = const [];
  bool busy = false;
  Timer? _poll;

  /// {ok: value} -> value; {error: code} -> throws the code.
  static Future<Object?> _call(String method,
      [Map<String, Object?>? args]) async {
    final raw = await bind.mainMdVault(
        method: method, args: args == null ? '' : jsonEncode(args));
    final reply = jsonDecode(raw);
    if (reply is Map && reply.containsKey('ok')) return reply['ok'];
    throw (reply is Map ? reply['error'] : null)?.toString() ?? 'error';
  }

  void _set(MdVaultState next, {String code = ''}) {
    if (state == next && joinCode == code) return;
    state = next;
    joinCode = code;
    notifyListeners();
  }

  /// Rereads the vault (startup, settings opened, a 'vault' account event).
  Future<void> refresh() async {
    try {
      final status = await _call('status');
      final value = status is Map ? status['state'] : null;
      _set(
          switch (value) {
            'none' => MdVaultState.none,
            'locked' => MdVaultState.locked,
            'unlocked' => MdVaultState.unlocked,
            'joining' => MdVaultState.joining,
            _ => MdVaultState.unknown,
          },
          code: status is Map ? '${status['code'] ?? ''}' : '');
      final names = [
        if (status is Map && status['items'] is List)
          for (final name in status['items'] as List) '$name',
      ];
      if (names.join(',') != items.join(',')) {
        items = names;
        notifyListeners();
      }
      if (state == MdVaultState.unlocked) {
        await _loadRequests();
      } else if (requests.isNotEmpty) {
        requests = const [];
        notifyListeners();
      }
    } catch (error) {
      if (error == 'signed_out') {
        _set(MdVaultState.signedOut);
      } else {
        debugPrint('vault status: $error');
      }
    }
  }

  Future<void> _loadRequests() async {
    final rows = await _call('pending');
    final next = [
      if (rows is List)
        for (final row in rows)
          if (row is Map)
            MdVaultRequest(
                '${row['id']}', '${row['device_name']}', '${row['code']}'),
    ];
    if (next.map((r) => r.id).join(',') !=
        requests.map((r) => r.id).join(',')) {
      requests = next;
      notifyListeners();
    }
  }

  Future<T?> _busy<T>(BuildContext context, Future<T> Function() run,
      {bool settingsWindow = false}) async {
    if (busy) return null;
    busy = true;
    notifyListeners();
    try {
      return await run();
    } catch (error) {
      if (context.mounted) {
        await _explain(context, '$error', settingsWindow: settingsWindow);
      }
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static Future<void> _explain(BuildContext context, String error,
      {bool settingsWindow = false}) {
    final text = switch (error) {
      'wrong_passphrase' => tr('保险箱口令不正确。'),
      'passphrase_too_short' => tr('口令至少需要 {0} 个字符。', [minPassphrase]),
      'signed_out' => tr('请先登录账号。'),
      'network' => tr('无法连接服务器，请检查网络后重试。'),
      'conflict' => tr('保险箱刚在另一台设备上被修改，请重试。'),
      'rate_limited' => tr('操作太频繁，请稍后再试。'),
      'join_failed' => tr('校验失败，未能取得保险箱密钥。请重新发起。'),
      'not_found' => tr('这个请求已过期或已被处理。'),
      _ => tr('操作失败（{0}）', [error]),
    };
    if (settingsWindow) {
      return mdNativeCall<void>('alert', {
        'parent': 'settings',
        'title': tr('保险箱'),
        'message': text,
        'buttons': [tr('确定'), tr('取消')],
        'cancel': 1,
      });
    }
    return showMdConfirm(context, title: tr('保险箱'), message: text);
  }

  // ---- Actions ----

  Future<void> create(BuildContext context) async {
    final passphrase = await _newPassphrase(context, tr('创建保险箱'),
        tr('保险箱口令只保存在你的设备上，服务器无法读取。忘记口令将无法找回保险箱里的内容，只能清空重建。'));
    if (passphrase == null || !context.mounted) return;
    await _busy(context, () => _call('create', {'passphrase': passphrase}));
    await refresh();
  }

  Future<void> unlock(BuildContext context,
      {Future<void> Function(String)? onAlternative}) async {
    final native = await _nativeUnlock(onAlternative != null);
    if (!context.mounted) return;
    if (native != null && (native.action == 'join' || native.action == 'forgot')) {
      await onAlternative?.call(native.action);
      return;
    }
    final passphrase = native == null
        ? await mdPassphrase(context,
            title: tr('解锁保险箱'), message: tr('输入保险箱口令。'), confirm: tr('解锁'))
        : native.passphrase;
    if (!Platform.isMacOS && native?.passphrase != null) {
      await mdNativeCall('mainWindowFront');
    }
    if (passphrase == null || passphrase.isEmpty || !context.mounted) return;
    await _busy(context, () => _call('unlock', {'passphrase': passphrase}),
        settingsWindow: Platform.isMacOS && native != null);
    await refresh();
  }

  static Future<({String action, String? passphrase})?> _nativeUnlock(
      bool alternatives) async {
    if (!MdNativeSettings.isOpen) return null;
    final macSettings = Platform.isMacOS;
    ({String action, String? passphrase}) result = (action: 'cancel', passphrase: null);
    final shown = await MdSheet.show(
      settingsWindow: macSettings,
      waitForEventOnClose: true,
      build: () => {
        'vaultUnlock': true,
        if (!macSettings) 'parent': 'settings',
        'title': tr('解锁保险箱'),
        'message': tr('输入保险箱口令。口令在本机校验，服务器无法读取。'),
        'width': 400,
        'groups': [
          {
            'rows': [
              {
                't': 'field',
                'id': 'passphrase',
                'secure': true,
                'placeholder': tr('输入保险箱口令。'),
              },
            ],
          },
        ],
        'buttons': [
          if (alternatives) ...[
            {'id': 'join', 'label': tr('从其他设备取得'), 'leading': true},
            {'id': 'forgot', 'label': tr('忘记口令'), 'leading': true},
          ],
          {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
          {'id': 'unlock', 'label': tr('解锁'), 'primary': true},
        ],
      },
      onEvent: (sheet, id, value) async {
        final unlock = id == 'unlock';
        if (!unlock && id != 'cancel' &&
            !(alternatives && (id == 'join' || id == 'forgot'))) return;
        final passphrase = unlock ? mdSheetField(value, 'passphrase') : null;
        if (passphrase == '') return;
        await sheet.close();
        if (sheet.closed) result = (action: id, passphrase: passphrase);
      },
    );
    // A failed Settings presentation is a cancellation. The fallback prompt
    // uses the main window.
    return shown || macSettings ? result : null;
  }

  Future<void> lock() async {
    try {
      await _call('lock');
    } catch (_) {}
    await refresh();
  }

  Future<void> changePassphrase(BuildContext context) async {
    final passphrase = await _newPassphrase(
        context, tr('修改保险箱口令'), tr('其他已解锁的设备不受影响；新设备需要用新口令解锁。'));
    if (passphrase == null || !context.mounted) return;
    final ok = await _busy(
        context, () => _call('change_passphrase', {'passphrase': passphrase}));
    if (ok != null && context.mounted) {
      await showMdConfirm(context, title: tr('保险箱'), message: tr('口令已修改。'));
    }
  }

  Future<void> reset(BuildContext context) async {
    final ok = await showMdConfirm(context,
        title: tr('清空保险箱'),
        message: tr('保险箱里的所有内容将被永久删除，所有设备都需要重新创建或加入。此操作无法撤销。'),
        confirmLabel: tr('清空'),
        destructive: true);
    if (!ok || !context.mounted) return;
    await _busy(context, () => _call('reset'));
    await refresh();
  }

  /// This device asks an unlocked device of the account for the key.
  Future<void> join(BuildContext context) async {
    final started = await _busy(context, () => _call('join_start'));
    if (started is! Map || !context.mounted) return;
    joinCode = '${started['code']}';
    state = MdVaultState.joining;
    notifyListeners();
    await _showJoin(context);
  }

  Future<void> _showJoin(BuildContext context) async {
    final done = Completer<bool>();
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
      try {
        final reply = await _call('join_poll');
        final value = reply is Map ? reply['state'] : null;
        if (value == 'unlocked' || value == 'expired') {
          _poll?.cancel();
          if (!done.isCompleted) done.complete(value == 'unlocked');
        }
      } catch (error) {
        if (error == 'join_failed') {
          _poll?.cancel();
          if (!done.isCompleted) done.complete(false);
        }
      }
    });
    final native = await _joinNative(done);
    final ok = native != null ? native.ok : await _joinFlutter(context, done);
    _poll?.cancel();
    if (ok == null) {
      try {
        await _call('join_cancel');
      } catch (_) {}
    } else if (!ok && context.mounted) {
      await _explain(context, 'not_found');
    }
    await refresh();
  }

  /// macOS: the code in a native sheet. Null when no sheet could be shown;
  /// otherwise ok is true / false from the poll, null when cancelled.
  Future<({bool? ok})?> _joinNative(Completer<bool> done) async {
    if (!Platform.isMacOS || !MdSheet.available) return null;
    MdSheet? open;
    bool? result;
    unawaited(done.future.then((ok) {
      result = ok;
      open?.close();
    }));
    final shown = await MdSheet.show(
      onCreate: (sheet) => open = sheet,
      build: () => {
        if (MdNativeSettings.isOpen) 'parent': 'settings',
        'title': tr('从其他设备取得保险箱'),
        'width': 380,
        'message': tr('在已解锁保险箱的设备上打开「设置 › 安全」，核对下面的校验码一致后点「允许」。10 分钟内有效。'),
        'groups': [
          {
            'plain': true,
            'rows': [
              {'t': 'code', 'code': _spaced(joinCode)},
            ],
          },
        ],
        'buttons': [
          {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        ],
      },
      onEvent: (sheet, id, value) async {
        if (id == 'cancel') await sheet.close();
      },
    );
    if (!shown) return null;
    return (ok: result);
  }

  Future<bool?> _joinFlutter(BuildContext context, Completer<bool> done) async {
    if (!await MdSheet.closeOpen() || !context.mounted) return null;
    final dialog =
        showMdDialog<bool>(context, barrierDismissible: false, builder: (ctx) {
      done.future.then((ok) {
        if (ctx.mounted) Navigator.of(ctx).pop(ok);
      });
      return MdDialogFrame(
        title: tr('从其他设备取得保险箱'),
        width: 380,
        actions: [
          MdButton(label: tr('取消'), onTap: () => Navigator.of(ctx).pop(null)),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(tr('在已解锁保险箱的设备上打开「设置 › 安全」，核对下面的校验码一致后点「允许」。10 分钟内有效。'),
                style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: MdColors.secondaryText(ctx))),
            const SizedBox(height: 16),
            Center(
              child: SelectableText(_spaced(joinCode),
                  style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 2,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: MdColors.primaryText(ctx))),
            ),
          ],
        ),
      );
    });
    return dialog;
  }

  /// Approve only after the user saw the same code on both screens.
  Future<void> review(BuildContext context, MdVaultRequest request) async {
    final ok = await showMdConfirm(context,
        title: tr('允许「{0}」使用保险箱？', [request.deviceName]),
        message: tr('请确认对方屏幕上显示的校验码是 {0}。不一致或不是你本人发起的，请点「取消」拒绝。',
            [_spaced(request.code)]),
        confirmLabel: tr('允许'));
    if (!context.mounted) return;
    await _busy(
        context, () => _call(ok ? 'approve' : 'deny', {'id': request.id}));
    await refresh();
  }

  static String _spaced(String code) =>
      code.length == 6 ? '${code.substring(0, 3)} ${code.substring(3)}' : code;

  /// Asks for a new passphrase twice; null when cancelled.
  static Future<String?> _newPassphrase(
      BuildContext context, String title, String message) async {
    while (context.mounted) {
      final first = await mdPassphrase(context,
          title: title,
          message: message,
          placeholder: tr('至少 {0} 个字符', [minPassphrase]),
          confirm: tr('下一步'));
      if (first == null || !context.mounted) return null;
      if (first.characters.length < minPassphrase) {
        await _explain(context, 'passphrase_too_short');
        continue;
      }
      final second = await mdPassphrase(context,
          title: title, message: tr('再输入一次口令。'), confirm: tr('确定'));
      if (second == null || !context.mounted) return null;
      if (second == first) return first;
      await showMdConfirm(context, title: title, message: tr('两次输入的口令不一致。'));
    }
    return null;
  }
}

/// A secure text prompt: a native sheet on macOS, a dialog elsewhere.
Future<String?> mdPassphrase(BuildContext context,
    {required String title,
    String message = '',
    String placeholder = '',
    required String confirm}) async {
  final native = await mdNativeAlert(
    title: title,
    message: message,
    buttons: [confirm, tr('取消')],
    cancel: 1,
    input: (secure: true, placeholder: placeholder, value: ''),
  );
  if (native != null) return native.button == 0 ? native.text : null;
  if (!await MdSheet.closeOpen() || !context.mounted) return null;
  return showMdDialog<String>(context,
      builder: (ctx) =>
          _PassphraseDialog(title, message, placeholder, confirm));
}

class _PassphraseDialog extends StatefulWidget {
  final String title, message, placeholder, confirm;
  const _PassphraseDialog(
      this.title, this.message, this.placeholder, this.confirm);

  @override
  State<_PassphraseDialog> createState() => _PassphraseDialogState();
}

class _PassphraseDialogState extends State<_PassphraseDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.clear();
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_ctrl.text);

  @override
  Widget build(BuildContext context) {
    OutlineInputBorder border(Color c) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(4),
        borderSide: BorderSide(color: c));
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: MdDialogFrame(
        title: widget.title,
        width: 380,
        actions: [
          MdButton(label: tr('取消'), onTap: () => Navigator.of(context).pop()),
          MdButton(
              label: widget.confirm,
              kind: MdButtonKind.primary,
              onTap: _submit),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.message.isNotEmpty) ...[
              Text(widget.message,
                  style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: MdColors.secondaryText(context))),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: _ctrl,
              autofocus: true,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              onSubmitted: (_) => _submit(),
              cursorColor: MdColors.accent,
              style:
                  TextStyle(fontSize: 14, color: MdColors.primaryText(context)),
              decoration: InputDecoration(
                isDense: true,
                hintText: widget.placeholder,
                hintStyle:
                    TextStyle(fontSize: 14, color: MdColors.mutedText(context)),
                filled: true,
                fillColor: MdColors.adaptive(
                    context, Colors.white, MdColors.darkSurface),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                enabledBorder: border(MdColors.adaptive(
                    context, const Color(0x18000000), MdColors.darkOutline)),
                focusedBorder: border(MdColors.focusBorder),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
