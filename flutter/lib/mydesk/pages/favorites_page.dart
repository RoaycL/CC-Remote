// 「收藏设备」: UU-style list (grey rows, 连接 + ··· on the right) with an
// 「添加收藏设备」 button and dialog (ID, optional code, optional note).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../connect.dart';
import '../devices/device_actions.dart';
import '../devices.dart';
import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../native/md_shell.dart' show mdPlatformSymbol;
import '../theme.dart';
import '../widgets/md_dialog.dart';

/// Per-peer option holding the code entered when the device was added.
const mdFavCodeKey = 'mydesk-fav-code';

/// Connects with the code saved when the device was added.
Future<void> mdFavoriteConnect(BuildContext context, Peer p) async {
  final code = bind.mainGetPeerOptionSync(id: p.id, key: mdFavCodeKey);
  await mdConnect(context, p.id, password: code.isEmpty ? null : code);
}

/// Runs a row's ··· menu choice: 'rename' or 'remove'.
Future<void> mdFavoriteMenuRun(
    BuildContext context, Peer p, String choice) async {
  switch (choice) {
    case 'rename':
      final name = await showMdTextInput(
        context,
        title: tr('修改备注'),
        initial: p.alias,
        hint: tr('请输入名称'),
      );
      if (name != null) await MdDeviceActions.instance.setAlias(p, name);
    case 'remove':
      await MdDevices.instance.toggleFavorite(p.id);
      bind.mainSetPeerOptionSync(id: p.id, key: mdFavCodeKey, value: '');
  }
}

const _menuActions = ['rename', 'remove'];

/// macOS native shell: state of MdFavoritesPage (custom/macos/md_shell.swift).
Map<String, Object?> mdFavoritesNative() {
  final peers = MdDevices.instance.favorites;
  return {
    'kind': 'favorites',
    'add': tr('添加收藏设备'),
    'connect': tr('连接'),
    'menu': [
      {'t': 'item', 'id': 0, 'label': tr('修改备注')},
      {'t': 'item', 'id': 1, 'label': tr('取消收藏')},
    ],
    'rows': [
      for (final p in peers)
        {'id': p.id, 'name': mdDisplayName(p), 'symbol': mdPlatformSymbol(p)},
    ],
    'empty': {
      'title': tr('暂无收藏设备'),
      'hint': tr('点击右上角「添加收藏设备」，把常用设备放在这里'),
    },
  };
}

/// Runs what MdFavoritesPage reports clicked.
Future<void> mdFavoritesNativeEvent(BuildContext context, String? id,
    Object? value, ValueChanged<Peer> onOpen) async {
  if (id == 'add') return showMdAddFavorite(context);
  final args = value is Map ? value : const {};
  final peer = MdDevices.instance.favorites
      .where((p) => p.id == (args['peer'] ?? value))
      .firstOrNull;
  if (peer == null) return;
  switch (id) {
    case 'open':
      onOpen(peer);
    case 'connect':
      await mdFavoriteConnect(context, peer);
    case 'menu':
      final index = args['choice'];
      if (index is int && index >= 0 && index < _menuActions.length) {
        await mdFavoriteMenuRun(context, peer, _menuActions[index]);
      }
  }
}

class FavoritesPage extends StatelessWidget {
  final ValueChanged<Peer> onOpen;
  const FavoritesPage({super.key, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final devices = MdDevices.instance;
    return AnimatedBuilder(
      animation: devices,
      builder: (context, _) {
        final peers = devices.favorites;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
              MdSizes.pagePadding, 15, MdSizes.pagePadding, 28),
          child: Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: MdSizes.listMaxWidth),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: Alignment.centerRight,
                    child: _GreyButton(
                      label: tr('添加收藏设备'),
                      // UU Windows add_favorite asset: 122×32.
                      height: MdWin.on ? 32 : 24,
                      minWidth: MdWin.on ? 122 : 72,
                      onTap: () => showMdAddFavorite(context),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (peers.isEmpty)
                    const _Empty()
                  else
                    for (final p in peers)
                      _FavoriteRow(peer: p, onOpen: () => onOpen(p)),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _FavoriteRow extends StatefulWidget {
  final Peer peer;
  final VoidCallback onOpen;
  const _FavoriteRow({required this.peer, required this.onOpen});

  @override
  State<_FavoriteRow> createState() => _FavoriteRowState();
}

class _FavoriteRowState extends State<_FavoriteRow> {
  bool _hover = false;
  final _moreKey = GlobalKey();

  Future<void> _connect() => mdFavoriteConnect(context, widget.peer);

  Future<void> _more() async {
    final box = _moreKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final origin = box.localToGlobal(Offset(0, box.size.height + 4));
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
          origin.dx - 96, origin.dy, origin.dx + box.size.width, 0),
      color: Colors.white,
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      items: [
        _item('rename', tr('修改备注')),
        _item('remove', tr('取消收藏')),
      ],
    );
    if (!mounted || choice == null) return;
    await mdFavoriteMenuRun(context, widget.peer, choice);
  }

  PopupMenuItem<String> _item(String v, String label) => PopupMenuItem(
        value: v,
        height: 34,
        child: Text(label,
            style: const TextStyle(fontSize: 13, color: MdColors.textPrimary)),
      );

  @override
  Widget build(BuildContext context) {
    final p = widget.peer;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpen,
        onDoubleTap: _connect,
        child: Container(
          height: 56,
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.only(left: 15, right: 14),
          decoration: BoxDecoration(
            color: _hover ? const Color(0xFFF2F3F5) : const Color(0xFFF7F8FA),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: const Color(0xFFEBEDF0)),
          ),
          child: Row(children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: MdColors.accent,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Icon(mdPlatformIcon(p), size: 19, color: Colors.white),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                mdDisplayName(p),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontSize: 14, color: MdColors.textPrimary),
              ),
            ),
            _GreyButton(label: tr('连接'), height: 22, onTap: _connect),
            const SizedBox(width: 6),
            _MoreDots(key: _moreKey, onTap: _more),
          ]),
        ),
      ),
    );
  }
}

class _MoreDots extends StatefulWidget {
  final VoidCallback onTap;
  const _MoreDots({super.key, required this.onTap});

  @override
  State<_MoreDots> createState() => _MoreDotsState();
}

class _MoreDotsState extends State<_MoreDots> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 24,
            height: 22,
            decoration: BoxDecoration(
              color: _hover ? Colors.black.mdAlpha(0.06) : Colors.transparent,
              borderRadius: BorderRadius.circular(4),
            ),
            child: const Icon(Icons.more_horiz_rounded,
                size: 18, color: MdColors.textTertiary),
          ),
        ),
      );
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 80),
        child: Column(children: [
          const Icon(Icons.bookmark_border_rounded,
              size: 40, color: MdColors.textTertiary),
          const SizedBox(height: 12),
          Text(tr('暂无收藏设备'),
              style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: MdColors.textPrimary)),
          const SizedBox(height: 6),
          Text(tr('点击右上角「添加收藏设备」，把常用设备放在这里'),
              style: const TextStyle(
                  fontSize: 12.5, color: MdColors.textTertiary)),
        ]),
      );
}

/// UU's small grey button (fill #E9EBEE, radius 4).
class _GreyButton extends StatefulWidget {
  final String label;
  final double height;
  final double minWidth;
  final VoidCallback? onTap;
  const _GreyButton(
      {required this.label,
      required this.height,
      this.minWidth = 72,
      this.onTap});

  @override
  State<_GreyButton> createState() => _GreyButtonState();
}

class _GreyButtonState extends State<_GreyButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: widget.height,
          constraints: BoxConstraints(minWidth: widget.minWidth),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: !enabled
                ? const Color(0xFFF1F2F4)
                : _hover
                    ? const Color(0xFFDFE1E5)
                    : const Color(0xFFE9EBEE),
            borderRadius: BorderRadius.circular(4),
          ),
          // Size to the label: a centring alignment here would stretch the
          // button across the whole row.
          child: Center(
            widthFactor: 1,
            child: Text(widget.label,
                style: TextStyle(
                    fontSize: 13,
                    color: enabled
                        ? MdColors.textPrimary
                        : MdColors.actionDisabled)),
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------ add dialog

Future<void> showMdAddFavorite(BuildContext context) async {
  // macOS: a native sheet.
  String? error;
  var rev = 0;
  final native = await MdSheet.show(
    build: () => {
      'title': tr('添加收藏设备'),
      'width': 460,
      'groups': [
        {
          'rows': [
            for (final (id, label, hint, secure) in [
              ('id', tr('伙伴的设备 ID'), tr('请输入设备 ID'), false),
              ('code', tr('设备验证码（可选）'), tr('请输入设备验证码'), true),
              ('name', tr('备注名称（可选）'), tr('请输入名称'), false),
            ])
              {
                't': 'field',
                'id': id,
                'label': label,
                'placeholder': hint,
                'value': '',
                'rev': '$rev',
                'secure': secure,
              },
          ],
        },
      ],
      if (error != null) 'error': error,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {'id': 'add', 'label': tr('添加'), 'primary': true},
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      if (id != 'add') return;
      error = await _addFavorite(mdSheetField(value, 'id'),
          mdSheetField(value, 'code'), mdSheetField(value, 'name'));
      if (error == null) return sheet.close();
      sheet.refresh();
    },
  );
  if (native || !context.mounted) return;
  await showMdDialog<void>(
    context,
    builder: (_) => const _AddFavoriteDialog(),
  );
}

String _cleanFavoriteId(String text) => text.replaceAll(RegExp(r'\s'), '');

/// Adds [rawId] to the favourites; returns the error to show, or null.
Future<String?> _addFavorite(String rawId, String code, String name) async {
  final id = _cleanFavoriteId(rawId);
  if (!RegExp(r'^[A-Za-z0-9_\-@.:]{6,64}$').hasMatch(id)) {
    return tr('设备 ID 不正确');
  }
  final devices = MdDevices.instance;
  if (id == devices.selfId) return tr('这是本机，不能远程控制自己');
  // Saving any peer option creates the local record the favourites list
  // is built from, so devices never connected before still show up.
  bind.mainSetPeerOptionSync(id: id, key: mdFavCodeKey, value: code.trim());
  if (name.trim().isNotEmpty) {
    await MdDeviceActions.instance.setAliasById(id, name);
  }
  if (!devices.isFavorite(id)) await devices.toggleFavorite(id);
  return null;
}

class _AddFavoriteDialog extends StatefulWidget {
  const _AddFavoriteDialog();

  @override
  State<_AddFavoriteDialog> createState() => _AddFavoriteDialogState();
}

class _AddFavoriteDialogState extends State<_AddFavoriteDialog> {
  final _id = TextEditingController();
  final _code = TextEditingController();
  final _name = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _id.addListener(() => setState(() => _error = null));
  }

  @override
  void dispose() {
    _id.dispose();
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  String get _cleanId => _cleanFavoriteId(_id.text);

  Future<void> _add() async {
    setState(() => _busy = true);
    final error = await _addFavorite(_id.text, _code.text, _name.text);
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _busy = false;
        _error = error;
      });
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final canAdd = _cleanId.isNotEmpty && !_busy;
    return Center(
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          width: 496,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            boxShadow: [
              BoxShadow(
                  color: Colors.black.mdAlpha(0.16),
                  blurRadius: 30,
                  offset: const Offset(0, 8)),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 22, 20, 0),
                child: Text(tr('添加收藏设备'),
                    style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                        color: MdColors.textPrimary)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 34, 20, 18),
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFFF7F8FA),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: const Color(0xFFEBEDF0)),
                  ),
                  child: Column(children: [
                    _field(tr('伙伴的设备 ID'), _id, tr('请输入设备 ID'),
                        autofocus: true),
                    const _RowDivider(),
                    _field(tr('设备验证码（可选）'), _code, tr('请输入设备验证码'),
                        obscure: true),
                    const _RowDivider(),
                    // UU macOS Assist.Favorite.remarkCounter: "%d/40".
                    _field(tr('备注名称（可选）'), _name, tr('请输入名称'),
                        maxLength: 40, counter: !MdWin.on),
                  ]),
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 0, 22, 12),
                  child: Text(_error!,
                      style: const TextStyle(
                          fontSize: 12, color: Color(0xFFE63E2A))),
                ),
              const Divider(height: 1, thickness: 1, color: Color(0xFFEDEEF0)),
              SizedBox(
                height: 58,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(children: [
                    const Spacer(),
                    _GreyButton(
                        label: tr('取消'),
                        height: 24,
                        onTap: () => Navigator.of(context).pop()),
                    const SizedBox(width: 8),
                    _GreyButton(
                        label: tr('添加'),
                        height: 24,
                        onTap: canAdd ? _add : null),
                  ]),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _field(String label, TextEditingController c, String hint,
      {bool autofocus = false,
      bool obscure = false,
      int maxLength = 64,
      bool counter = false}) {
    return SizedBox(
      height: 57,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(children: [
          Expanded(
            child: Text(label,
                style:
                    const TextStyle(fontSize: 13, color: MdColors.textPrimary)),
          ),
          SizedBox(
            width: 242,
            height: 30,
            child: TextField(
              controller: c,
              autofocus: autofocus,
              obscureText: obscure,
              onSubmitted: (_) {
                if (_cleanId.isNotEmpty && !_busy) _add();
              },
              inputFormatters: [LengthLimitingTextInputFormatter(maxLength)],
              style: const TextStyle(fontSize: 13, color: MdColors.textPrimary),
              decoration: InputDecoration(
                isDense: true,
                hintText: hint,
                hintStyle:
                    const TextStyle(fontSize: 13, color: MdColors.textTertiary),
                filled: true,
                fillColor: Colors.white,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                suffixIconConstraints:
                    const BoxConstraints(minWidth: 0, minHeight: 0),
                suffixIcon: counter
                    ? Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ValueListenableBuilder<TextEditingValue>(
                          valueListenable: c,
                          builder: (_, v, __) => Text(
                              '${v.text.length}/$maxLength',
                              style: const TextStyle(
                                  fontSize: 11, color: MdColors.textTertiary)),
                        ),
                      )
                    : null,
                // UU Windows QSS 24–27: R4, 1 px black 24/255.
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(MdWin.on ? 4 : 5),
                  borderSide: BorderSide(
                      color: MdWin.on
                          ? MdWin.fieldBorder
                          : const Color(0xFFDCDFE4)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(MdWin.on ? 4 : 5),
                  borderSide:
                      const BorderSide(color: Color(0xFF6E9BF5), width: 2),
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _RowDivider extends StatelessWidget {
  const _RowDivider();

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.symmetric(horizontal: 10),
        child: Divider(height: 1, thickness: 1, color: Color(0xFFE8EAED)),
      );
}
