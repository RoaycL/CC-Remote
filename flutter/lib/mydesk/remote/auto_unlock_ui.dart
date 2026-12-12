// Auto-unlock UI: the lock-screen password dialog, the in-session prompts
// (对方已锁屏 / 自动解锁失败) and the shared "锁屏密码" editor.
// The logic lives in auto_unlock.dart; this file is presentation only.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show showToast;
import 'package:flutter_hbb/models/model.dart' show FFI;

import '../i18n/i18n.dart';
import '../native/md_macos_session_dialog.dart';
import '../native/md_native.dart';
import '../native/md_windows_session_cards.dart';
import '../theme.dart';
import '../widgets/md_dialog.dart';
import '../security/touch_id.dart';
import 'auto_unlock.dart';
import 'security_panel.dart' show MdSessionSecurity;

/// Result of [showMdOsPasswordDialog]: a new password, or a request to forget
/// the saved one.
sealed class MdOsPasswordAction {
  const MdOsPasswordAction();
}

class MdOsPasswordSave extends MdOsPasswordAction {
  const MdOsPasswordSave(this.password);
  final String password;
}

class MdOsPasswordClear extends MdOsPasswordAction {
  const MdOsPasswordClear();
}

/// Whether lock-screen passwords make sense for a peer reporting [platform].
bool mdOsPasswordSupported(String platform) {
  final p = platform.trim().toLowerCase();
  return p == 'windows' ||
      const {'mac', 'macos', 'mac os', 'mac os x', 'darwin', 'osx'}.contains(p);
}

Future<MdOsPasswordAction?> showMdOsPasswordDialog(
  BuildContext context, {
  required String title,
  required String message,
  String? confirmLabel,
  String? cancelLabel,
  bool canClear = false,
  String? error,
  Object? owner,
}) async {
  // Native alert sheet with a secure field when supported by the window's host.
  if (mdNativeAlertsAvailable) {
    var hint = error;
    while (true) {
      final reply = await mdNativeAlert(
        title: title,
        message: [
          if (hint != null) hint,
          message,
          tr('密码加密保存在本机，只在连接时加密发给对方用于解锁，不会上传到服务器。'),
        ].join('\n\n'),
        buttons: [
          confirmLabel ?? tr('保存'),
          cancelLabel ?? tr('取消'),
          if (canClear) tr('清除已保存的密码'),
        ],
        style: hint == null ? 'info' : 'warning',
        cancel: 1,
        input: (secure: true, placeholder: tr('对方电脑的锁屏密码'), value: ''),
        owner: owner,
      );
      if (reply == null) break; // native unavailable: Flutter fallback
      switch (reply.button) {
        case 0:
          // Lock-screen passwords may legitimately start or end with spaces.
          if (reply.text.isNotEmpty) return MdOsPasswordSave(reply.text);
          hint = tr('请输入锁屏密码');
          continue;
        case 2:
          return const MdOsPasswordClear();
        default:
          return null;
      }
    }
    if (!context.mounted) return null;
  }
  return showMdDialog<MdOsPasswordAction>(
    context,
    builder: (_) => _OsPasswordDialog(
      title: title,
      message: message,
      confirmLabel: confirmLabel ?? tr('保存'),
      cancelLabel: cancelLabel ?? tr('取消'),
      canClear: canClear,
      error: error,
    ),
  );
}

class _OsPasswordDialog extends StatefulWidget {
  const _OsPasswordDialog({
    required this.title,
    required this.message,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.canClear,
    this.error,
  });

  final String title, message, confirmLabel, cancelLabel;
  final bool canClear;
  final String? error;

  @override
  State<_OsPasswordDialog> createState() => _OsPasswordDialogState();
}

class _OsPasswordDialogState extends State<_OsPasswordDialog> {
  final _ctrl = TextEditingController();
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ctrl.clear();
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    // Lock-screen passwords may legitimately start or end with spaces.
    if (_ctrl.text.isEmpty) return;
    Navigator.of(context).pop(MdOsPasswordSave(_ctrl.text));
  }

  OutlineInputBorder _border(Color c, [double w = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c, width: w),
      );

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: MdDialogFrame(
        title: widget.title,
        width: 380,
        leadingAction: widget.canClear
            ? MdButton(
                label: tr('清除已保存的密码'),
                onTap: () =>
                    Navigator.of(context).pop(const MdOsPasswordClear()),
              )
            : null,
        actions: [
          MdButton(
            label: widget.cancelLabel,
            onTap: () => Navigator.of(context).pop(),
          ),
          MdButton(
            label: widget.confirmLabel,
            kind: MdButtonKind.primary,
            onTap: _ctrl.text.isEmpty ? null : _submit,
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.message,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: MdColors.secondaryText(context),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _ctrl,
              autofocus: true,
              obscureText: _obscure,
              enableSuggestions: false,
              autocorrect: false,
              onSubmitted: (_) => _submit(),
              cursorColor: MdColors.accent,
              style: TextStyle(
                fontSize: 13.5,
                color: MdColors.primaryText(context),
              ),
              decoration: InputDecoration(
                isDense: true,
                hintText: tr('对方电脑的锁屏密码'),
                hintStyle: TextStyle(
                  fontSize: 13.5,
                  color: MdColors.mutedText(context),
                ),
                filled: true,
                fillColor: MdColors.adaptive(
                    context, Colors.white, MdColors.darkSurface),
                contentPadding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
                enabledBorder: _border(
                  widget.error != null
                      ? MdColors.adaptive(
                          context, MdColors.danger, MdColors.darkDanger)
                      : MdColors.adaptive(context, Colors.black.mdAlpha(0.12),
                          MdColors.darkOutline),
                ),
                focusedBorder: _border(
                    MdColors.adaptive(
                        context, MdColors.accent, MdColors.focusBorder),
                    1.5),
                suffixIconConstraints: const BoxConstraints(
                  minWidth: 36,
                  minHeight: 32,
                ),
                suffixIcon: IconButton(
                  tooltip: _obscure ? tr('显示密码') : tr('隐藏密码'),
                  splashRadius: 16,
                  iconSize: 17,
                  color: MdColors.mutedText(context),
                  icon: Icon(
                    _obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    widget.error != null
                        ? Icons.error_outline_rounded
                        : Icons.lock_outline_rounded,
                    size: 13,
                    color: widget.error != null
                        ? MdColors.adaptive(
                            context, MdColors.danger, MdColors.darkDanger)
                        : MdColors.mutedText(context),
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    widget.error ?? tr('密码加密保存在本机，只在连接时加密发给对方用于解锁，不会上传到服务器。'),
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      color: widget.error != null
                          ? MdColors.adaptive(
                              context, MdColors.danger, MdColors.darkDanger)
                          : MdColors.mutedText(context),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 锁屏密码 editor for a device (device menu, session menu).
/// Returns true when something changed.
Future<bool> mdEditOsPassword(
  BuildContext context,
  String peerId,
  String name,
) async {
  final saved = mdHasSavedOsPassword(peerId);
  final action = await showMdOsPasswordDialog(
    context,
    title: tr('锁屏密码'),
    message: saved
        ? tr('已保存「{0}」的锁屏密码。连接时如果对方处于锁屏状态，会自动解锁并进入桌面。输入新密码可替换。', [name])
        : tr('保存「{0}」的锁屏密码后，连接时如果对方处于锁屏状态，会自动解锁并进入桌面。', [name]),
    canClear: saved,
  );
  if (action == null) return false;
  try {
    switch (action) {
      case MdOsPasswordSave(:final password):
        await mdSetOsPassword(peerId, password);
        showToast(tr('已保存锁屏密码'));
      case MdOsPasswordClear():
        await mdSetOsPassword(peerId, '');
        showToast(tr('已清除锁屏密码'));
    }
    return true;
  } catch (_) {
    showToast(tr('保存失败，请重试'));
    return false;
  }
}

/// Unlock now from the session menu: uses the saved password, or asks first.
Future<void> mdUnlockSession(BuildContext context, FFI ffi, String name) async {
  final unlock = ffi.autoUnlock;
  if (unlock == null) return;
  if (!unlock.hasSavedPassword) {
    await _askAndUnlock(
      context,
      ffi,
      unlock,
      title: tr('解锁「{0}」', [name]),
      message: tr('输入对方电脑的锁屏密码，保存后会自动解锁并进入桌面，之后连接这台设备都会自动解锁。'),
    );
    return;
  }
  final owner = _macUnlockOwner(ffi);
  final generation = mdNativeDismissCount(ffi.dialogManager);
  if (!_canUseUnlock(context, ffi, unlock, owner)) return;
  if (!await mdTouchIdAllowsUnlock()) return;
  if (!_canUseUnlock(context, ffi, unlock, owner) ||
      (owner != null && mdNativeDismissCount(ffi.dialogManager) != generation)) {
    return;
  }
  await unlock.unlockNow();
}

/// UU 使用触控 ID 解锁电脑: with 触控 ID protection on, a saved lock-screen
/// password is only sent after Touch ID (or the Mac's password).
Future<bool> mdTouchIdAllowsUnlock({bool requireVerification = false}) async {
  if (!requireVerification && !mdTouchIdProtect()) return true;
  switch (await mdTouchIdVerify(tr('使用触控 ID 解锁电脑'))) {
    case 'ok':
      return true;
    case 'unavailable':
      showToast(tr('无法验证触控 ID，请在设置中关闭触控 ID 保护后重试'));
      return false;
    default:
      return false;
  }
}

Future<void> _askAndUnlock(
  BuildContext? context,
  FFI ffi,
  MdAutoUnlock unlock, {
  required String title,
  required String message,
  String? error,
  String? cancelLabel,
  bool offerTouchId = false,
}) async {
  final owner = _macUnlockOwner(ffi);
  final manager = ffi.dialogManager;
  final generation = mdNativeDismissCount(manager);
  final windows = mdWindowsSessionCardsEnabled;
  bool canOfferTouchId() =>
      owner?.live == true &&
      !manager.hasOverlays &&
      mdNativeDismissCount(manager) == generation &&
      ffi.ffiModel.keyboard &&
      !ffi.ffiModel.viewOnly &&
      unlock.state == MdAutoUnlockState.locked &&
      mdAutoUnlockEnabled() &&
      mdTouchIdProtect();

  bool current() {
    if (offerTouchId) return owner?.selected == true && canOfferTouchId();
    if (context == null || !_canUseUnlock(context, ffi, unlock, owner)) {
      return false;
    }
    return (!windows ||
            (context.mounted &&
                mdWindowsRemoteSessionCurrent(ffi) &&
                MdSessionSecurity(ffi.id).trusted &&
                ffi.ffiModel.keyboard &&
                !ffi.ffiModel.viewOnly &&
                (unlock.state == MdAutoUnlockState.locked ||
                    unlock.state == MdAutoUnlockState.needsPassword ||
                    unlock.state == MdAutoUnlockState.failed))) &&
        ((owner == null && !windows) ||
            mdNativeDismissCount(manager) == generation);
  }

  bool requestCurrent() => offerTouchId ? canOfferTouchId() : current();
  if (!requestCurrent()) return;

  MdAlertReply? reply;
  if (windows || owner != null) {
    VoidCallback? dismiss;
    void changed() {
      if (!requestCurrent()) dismiss?.call();
    }

    unlock.addListener(changed);
    if (offerTouchId) ffi.ffiModel.addListener(changed);
    try {
      reply = windows ? await mdWindowsSessionCard(
        ffi,
        title: title,
        message: message,
        buttons: [tr('保存并解锁'), tr('取消')],
        cancel: 1,
        passwordPlaceholder: tr('对方电脑的锁屏密码'),
        style: 'session-lock-screen',
        details: {
          'privacy': tr('密码加密保存在本机，只在连接时加密发给对方用于解锁，不会上传到服务器。'),
          if (error != null) 'error': error,
        },
        onDismissHandle: (handle) => dismiss = handle,
      ) : await owner!.show(
        layout: 'locked',
        title: title,
        message: message,
        buttons: [tr('保存并解锁'), cancelLabel ?? tr('取消')],
        cancel: 1,
        passwordPlaceholder: tr('对方电脑的锁屏密码'),
        note: tr('密码加密保存在本机，只在连接时加密发给对方用于解锁，不会上传到服务器。'),
        error: error,
        touchId: offerTouchId ? tr('使用触控 ID 解锁电脑') : null,
        onDismissHandle: (handle) => dismiss = handle,
      );
    } finally {
      if (offerTouchId) ffi.ffiModel.removeListener(changed);
      unlock.removeListener(changed);
    }
    if (!current()) return;
  }
  if (offerTouchId && reply?.button == 2) {
    if (await mdTouchIdAllowsUnlock(requireVerification: true) && current()) {
      await unlock.unlockNow();
    }
    return;
  }
  final MdOsPasswordAction? action;
  if (reply == null) {
    if (offerTouchId || context == null) return;
    action = await showMdOsPasswordDialog(
      context,
      title: title,
      message: message,
      confirmLabel: tr('保存并解锁'),
      cancelLabel: cancelLabel,
      error: error,
      owner: windows ? manager : owner?.ffi.dialogManager,
    );
  } else {
    action = reply.button == 0 && reply.text.isNotEmpty
        ? MdOsPasswordSave(reply.text)
        : null;
  }
  if (!current()) return;
  if (action is! MdOsPasswordSave) return;
  try {
    await unlock.savePassword(action.password);
  } catch (_) {
    showToast(tr('保存失败，请重试'));
    return;
  }
  if (current()) await unlock.unlockNow();
}

MdMacSessionOwner? _macUnlockOwner(FFI ffi) => mdMacSessionCardsEnabled
    ? MdMacSessionOwner.find(ffi.sessionId, ffi.dialogManager)
    : null;

bool _canUseUnlock(BuildContext context, FFI ffi, MdAutoUnlock unlock,
    MdMacSessionOwner? owner) {
  if (!mdMacSessionCardsEnabled) return true;
  return context.mounted &&
      owner?.selected == true &&
      ffi.ffiModel.keyboard &&
      !ffi.ffiModel.viewOnly &&
      switch (unlock.state) {
        MdAutoUnlockState.locked ||
        MdAutoUnlockState.needsPassword ||
        MdAutoUnlockState.failed =>
          true,
        _ => false,
      };
}

/// Watches one session's [MdAutoUnlock] and shows the prompts. Several
/// widgets of the same session window may register; the most recent mounted
/// one provides the dialog context, and only one watcher exists per session.
class MdAutoUnlockWatcher {
  MdAutoUnlockWatcher._(this._ffi, this._unlock, this._name) {
    if (mdMacSessionCardsEnabled) {
      _ffi.imageModel.addCallbackOnFirstImage((_) {
        if (!_ffi.closed &&
            mdMacSessionCardsEnabled &&
            _unlock.state == MdAutoUnlockState.locked) {
          _onChange();
        }
      });
    } else if (!mdWindowsRemoteSessionCurrent(_ffi)) {
      _last = _unlock.state;
    }
    _unlock.addListener(_onChange);
  }

  static final _watchers = Expando<MdAutoUnlockWatcher>();

  /// Registers [context] for [ffi]'s session. Call the returned function when
  /// the widget goes away. Returns null when the session has no auto-unlock.
  static VoidCallback? attach(
    BuildContext context,
    FFI ffi,
    String Function() name,
  ) {
    final unlock = ffi.autoUnlock;
    if (unlock == null) return null;
    final w = _watchers[unlock] ??= MdAutoUnlockWatcher._(ffi, unlock, name);
    w._contexts.add(context);
    if (w._contexts.length == 1) w._onChange();
    return () => w._contexts.remove(context);
  }

  final FFI _ffi;
  final MdAutoUnlock _unlock;
  final String Function() _name;
  final List<BuildContext> _contexts = [];
  MdAutoUnlockState? _last;
  bool _asked = false;
  bool _dialogOpen = false;

  BuildContext? get _context {
    for (final c in _contexts.reversed) {
      if (c.mounted) return c;
    }
    return null;
  }

  void _onChange() {
    final MdAutoUnlockState next;
    try {
      next = _unlock.state;
    } catch (_) {
      return; // disposed
    }
    final prev = _last;
    if (prev == next && _contexts.length != 1) return;
    // First-image cleanup dismisses owner alerts before running the callback.
    if (next == MdAutoUnlockState.locked &&
        mdMacSessionCardsEnabled &&
        _ffi.ffiModel.waitForFirstImage.value) {
      return;
    }
    _last = next;
    switch (next) {
      case MdAutoUnlockState.unlocking:
        if (prev != next) showToast(tr('正在自动解锁…'));
      case MdAutoUnlockState.unlocked:
        if (prev == MdAutoUnlockState.unlocking) showToast(tr('已自动解锁'));
      case MdAutoUnlockState.locked:
        // Touch ID protection replaces the automatic attempt with a touch.
        if (prev != next &&
            mdTouchIdProtect() &&
            mdAutoUnlockEnabled() &&
            _unlock.hasSavedPassword) {
          if (mdMacSessionCardsEnabled) {
            unawaited(_prompt(failed: false, offerTouchId: true));
          } else {
            unawaited(_touchUnlock());
          }
        }
      case MdAutoUnlockState.failed:
        if (prev != next) _prompt(failed: true);
      case MdAutoUnlockState.needsPassword:
        // Offer once per session, and only when auto-unlock is on.
        if (!_asked && mdAutoUnlockEnabled()) _prompt(failed: false);
      default:
        break;
    }
  }

  Future<void> _touchUnlock() async {
    if (_dialogOpen) return;
    _dialogOpen = true;
    try {
      if (await mdTouchIdAllowsUnlock()) await _unlock.unlockNow();
    } finally {
      _dialogOpen = false;
    }
  }

  Future<void> _prompt({required bool failed, bool offerTouchId = false}) async {
    final context = _context;
    if (_dialogOpen) return;
    if (!offerTouchId) {
      if (context == null ||
          (mdMacSessionCardsEnabled &&
              !_canUseUnlock(context, _ffi, _unlock, _macUnlockOwner(_ffi)))) {
        return;
      }
      _asked = true;
    }
    _dialogOpen = true;
    try {
      final name = _name();
      await _askAndUnlock(
        context,
        _ffi,
        _unlock,
        title: failed ? tr('自动解锁失败') : tr('「{0}」已锁屏', [name]),
        message: failed
            ? tr('「{0}」仍处于锁屏状态，锁屏密码可能已经更改。输入新的锁屏密码，保存后会再试一次。', [name])
            : tr('输入对方电脑的锁屏密码即可自动解锁并进入桌面。保存后，之后连接这台设备都会自动解锁。'),
        error: failed ? tr('上次保存的锁屏密码没能解锁') : null,
        cancelLabel: failed ? tr('取消') : tr('稍后'),
        offerTouchId: offerTouchId,
      );
    } finally {
      _dialogOpen = false;
    }
  }
}
