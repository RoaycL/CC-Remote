// 昵称 / 头像 UI: the account avatar (top bar, 个人中心), the nickname dialog and
// the change-avatar flow. Logic and network calls live in profile.dart.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show gFFI, showToast;
import 'package:get/get.dart';

import '../account.dart' show openMdAccountCenter;
import '../i18n/i18n.dart';
import '../native/md_native.dart';
import '../native/md_sheet.dart';
import '../theme.dart';
import '../widgets/md_dialog.dart';
import 'profile.dart';

const int kMdNicknameMax = 24;

String mdAvatarInitial(String s) {
  final t = s.trim();
  return t.isEmpty ? '?' : t.characters.first.toUpperCase();
}

/// Round account avatar: the uploaded picture, else the first letter of the
/// nickname on the brand gradient. With [onTap] it shows a hover overlay.
class MdAccountAvatar extends StatefulWidget {
  const MdAccountAvatar(
      {super.key, this.size = 22, this.onTap, this.busy = false});
  final double size;
  final VoidCallback? onTap;
  final bool busy;

  @override
  State<MdAccountAvatar> createState() => _MdAccountAvatarState();
}

class _MdAccountAvatarState extends State<MdAccountAvatar> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    return Obx(() {
      final user = gFFI.userModel;
      final image = mdAvatarImage(user.avatar.value);
      final letter = mdAvatarInitial(user.displayNameOrUserName);
      Widget face = Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: image != null
              ? null
              : const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [MdColors.bannerEnd, MdColors.bannerStart],
                ),
          image: image == null
              ? null
              : DecorationImage(image: image, fit: BoxFit.cover),
          border: image == null
              ? null
              : Border.all(color: Colors.black.mdAlpha(0.06), width: 0.5),
        ),
        child: image != null
            ? null
            : Text(letter,
                style: TextStyle(
                    fontSize: size * 0.42,
                    height: 1.05,
                    fontWeight: FontWeight.w600,
                    color: Colors.white)),
      );
      if (widget.onTap == null) return face;
      final showOverlay = _hover || widget.busy;
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.busy ? null : widget.onTap,
          child: Stack(children: [
            face,
            Positioned.fill(
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 120),
                opacity: showOverlay ? 1 : 0,
                child: Container(
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.black.mdAlpha(0.42),
                  ),
                  child: widget.busy
                      ? SizedBox(
                          width: size * 0.32,
                          height: size * 0.32,
                          child: const CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.photo_camera_outlined,
                                size: size * 0.3, color: Colors.white),
                            if (size >= 48)
                              Text(tr('更换'),
                                  style: const TextStyle(
                                      fontSize: 10.5,
                                      color: Colors.white,
                                      fontWeight: FontWeight.w500)),
                          ],
                        ),
                ),
              ),
            ),
          ]),
        ),
      );
    });
  }
}

String mdProfileErrorText(Object e) {
  final kind = e is MdProfileError ? e.kind : null;
  return switch (kind) {
    MdProfileErrorKind.tooLarge => tr('图片太大，请换一张小一点的图片'),
    MdProfileErrorKind.invalid => tr('无法识别这张图片，请换一张 PNG 或 JPG'),
    MdProfileErrorKind.unauthorized => tr('登录已失效，请重新登录'),
    _ => tr('网络异常，请稍后重试'),
  };
}

Future<bool?> _profileActionSheet({
  required String title,
  String? message,
  required String confirmLabel,
}) async {
  var confirmed = false;
  final shown = await MdSheet.show(
    replaceExisting: false,
    build: () => {
      'title': title,
      if (message != null) 'message': message,
      'width': 360,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {'id': 'confirm', 'label': confirmLabel, 'primary': true},
      ],
    },
    onEvent: (sheet, id, _) async {
      if (id != 'confirm' && id != 'cancel') return;
      confirmed = id == 'confirm';
      await sheet.close();
    },
  );
  if (shown) return confirmed;
  await MdSheet.waitUntilIdle();
  return null;
}

Future<void> showMdPasswordChange(BuildContext context) async {
  final confirmed = await _profileActionSheet(
    title: tr('修改密码'),
    message: tr('请在网页账号中心修改密码。'),
    confirmLabel: tr('打开浏览器'),
  );
  if (confirmed != false && context.mounted) await openMdAccountCenter();
}

/// 修改昵称 dialog. Returns true when saved.
Future<bool> showMdNicknameDialog(BuildContext context) async {
  final user = gFFI.userModel;
  final username = user.userName.value;
  final current = user.displayName.value.trim();
  final initial = current == username ? '' : current;
  var busy = false, done = false;
  String? error;
  final native = await MdSheet.show(
    replaceExisting: false,
    waitForEventOnClose: true,
    build: () => {
      'title': tr('修改昵称'),
      'width': 400,
      'message': tr('昵称会显示在你的设备和网页版里，登录仍使用用户名 {0}。', [username]),
      'groups': [
        {
          'footer': tr('留空则显示用户名'),
          'rows': [
            {
              't': 'field',
              'id': 'name',
              'label': '',
              'placeholder': username,
              'value': initial,
              'rev': '0',
            },
          ],
        },
      ],
      if (error != null) 'error': error,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {
          'id': 'save',
          'label': busy ? tr('正在保存…') : tr('保存'),
          'primary': true,
          'enabled': !busy,
        },
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      if (id != 'save') return;
      final text = mdSheetField(value, 'name').trim();
      if (text == initial) return sheet.close();
      if (text.characters.length > kMdNicknameMax) {
        error = tr('昵称最多 {0} 个字', [kMdNicknameMax]);
        return sheet.refresh();
      }
      busy = true;
      error = null;
      sheet.refresh();
      try {
        await MdProfile.setNickname(text);
        done = true;
        await sheet.close();
        showToast(text.isEmpty ? tr('已恢复为用户名') : tr('昵称已更新'));
      } catch (e) {
        busy = false;
        error = e is MdProfileError && e.kind == MdProfileErrorKind.invalid
            ? tr('昵称不能包含换行或特殊控制字符')
            : mdProfileErrorText(e);
        sheet.refresh();
      }
    },
  );
  if (native) return done;
  await MdSheet.waitUntilIdle();
  if (!context.mounted) return false;
  final saved = await showMdDialog<bool>(
    context,
    builder: (_) => const _NicknameDialog(),
  );
  return saved == true;
}

class _NicknameDialog extends StatefulWidget {
  const _NicknameDialog();

  @override
  State<_NicknameDialog> createState() => _NicknameDialogState();
}

class _NicknameDialogState extends State<_NicknameDialog> {
  late final TextEditingController _ctrl;
  late final String _username;
  late final String _initialText;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final user = gFFI.userModel;
    _username = user.userName.value;
    final current = user.displayName.value.trim();
    _initialText = current == _username ? '' : current;
    _ctrl = TextEditingController(text: _initialText)
      ..selection =
          TextSelection(baseOffset: 0, extentOffset: _initialText.length)
      ..addListener(() => setState(() => _error = null));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  int get _length => _ctrl.text.trim().characters.length;
  bool get _changed => _ctrl.text.trim() != _initialText;
  bool get _valid => _length <= kMdNicknameMax;

  Future<void> _save() async {
    if (_busy || !_changed || !_valid) return;
    setState(() => _busy = true);
    try {
      await MdProfile.setNickname(_ctrl.text.trim());
      if (!mounted) return;
      Navigator.of(context).pop(true);
      showToast(_ctrl.text.trim().isEmpty ? tr('已恢复为用户名') : tr('昵称已更新'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e is MdProfileError && e.kind == MdProfileErrorKind.invalid
            ? tr('昵称不能包含换行或特殊控制字符')
            : mdProfileErrorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final over = !_valid;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: MdDialogFrame(
        title: tr('修改昵称'),
        actions: [
          MdButton(label: tr('取消'), onTap: () => Navigator.of(context).pop()),
          MdButton(
            label: _busy ? tr('正在保存…') : tr('保存'),
            kind: MdButtonKind.primary,
            onTap: _busy || !_changed || over ? null : _save,
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(tr('昵称会显示在你的设备和网页版里，登录仍使用用户名 {0}。', [_username]),
                style: const TextStyle(
                    fontSize: 12.5,
                    height: 1.5,
                    color: MdColors.textSecondary)),
            const SizedBox(height: 12),
            MdTextField(
              controller: _ctrl,
              hint: _username,
              autofocus: true,
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 7),
            Row(children: [
              Expanded(
                child: Text(
                  _error ??
                      (over
                          ? tr('昵称最多 {0} 个字', [kMdNicknameMax])
                          : tr('留空则显示用户名')),
                  style: TextStyle(
                      fontSize: 11.5,
                      color: _error != null || over
                          ? const Color(0xFFE63E2A)
                          : MdColors.textTertiary),
                ),
              ),
              Text('$_length/$kMdNicknameMax',
                  style: TextStyle(
                      fontSize: 11.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: over
                          ? const Color(0xFFE63E2A)
                          : MdColors.textTertiary)),
            ]),
          ],
        ),
      ),
    );
  }
}

/// Avatar menu anchored at [anchor]: 更换头像… / 移除头像.
/// [onBusy] reports upload progress to the caller's avatar.
Future<void> mdChangeAvatar(
  BuildContext context, {
  required BuildContext anchor,
  required ValueChanged<bool> onBusy,
}) async {
  final hasAvatar = gFFI.userModel.avatar.value.isNotEmpty;
  final box = anchor.findRenderObject() as RenderBox?;
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  String? action = 'pick';
  var native = false;
  if (hasAvatar) {
    // macOS: an NSMenu under the avatar.
    final r = await mdNativePopUpMenu(
        anchor,
        [
          MdNativeMenuItem('pick', tr('更换头像…'), symbol: 'photo'),
          MdNativeMenuItem('remove', tr('移除头像'),
              symbol: 'trash', destructive: true),
        ],
        alignLeft: true);
    native = r.available;
    if (native) action = r.value;
  }
  if (!native && hasAvatar && box != null && overlay != null) {
    final topLeft =
        box.localToGlobal(Offset(0, box.size.height + 6), ancestor: overlay);
    action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
          topLeft & const Size(1, 1), Offset.zero & overlay.size),
      color: MdColors.contentBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: MdColors.cardBorder),
      ),
      items: [
        PopupMenuItem(
            value: 'pick',
            height: 34,
            child: Text(tr('更换头像…'), style: MdText.body)),
        PopupMenuItem(
            value: 'remove',
            height: 34,
            child: Text(tr('移除头像'),
                style: MdText.body.copyWith(color: const Color(0xFFE63E2A)))),
      ],
    );
  }
  if (action == null || !context.mounted) return;
  await mdAvatarAction(context, action, onBusy);
}

/// Runs an avatar menu choice: 'pick' (更换头像…) or 'remove' (移除头像).
Future<void> mdAvatarAction(
    BuildContext context, String action, ValueChanged<bool> onBusy) async {
  if (!context.mounted) return;
  final remove = action == 'remove';
  final title = tr(remove ? '移除头像' : '更换头像');
  final message = remove ? tr('移除后将显示昵称的首字。') : '';
  final confirmed = await _profileActionSheet(
    title: title,
    message: remove ? message : null,
    confirmLabel: tr(remove ? '确定' : '选择图片'),
  );
  if (confirmed == false || !context.mounted) return;
  if (remove) {
    if (confirmed == null &&
        !await showMdConfirm(context,
            title: title, message: message, tryNative: false)) {
      return;
    }
    onBusy(true);
    try {
      await MdProfile.removeAvatar();
      showToast(tr('已移除头像'));
    } catch (e) {
      showToast(mdProfileErrorText(e));
    } finally {
      onBusy(false);
    }
    return;
  }
  Uint8List? bytes;
  try {
    bytes = await mdPickAvatarFile();
  } catch (e) {
    showToast(mdProfileErrorText(e));
    return;
  }
  if (bytes == null || !context.mounted) return;
  onBusy(true);
  try {
    await MdProfile.setAvatar(bytes);
    showToast(tr('头像已更新'));
  } catch (e) {
    showToast(mdProfileErrorText(e));
  } finally {
    onBusy(false);
  }
}
