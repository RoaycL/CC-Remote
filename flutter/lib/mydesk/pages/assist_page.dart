// "Remote assistance": this device's ID + one-time code, and connect-to-partner.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:provider/provider.dart';

import '../connect.dart';
import '../native/md_shell.dart' show MdShell;
import '../theme.dart';
import '../settings/settings_model.dart';
import '../widgets/md_dialog.dart';
import '../widgets/popover.dart';
import '../widgets/setup_cards.dart';
import '../i18n/i18n.dart';
import '../widgets/remote_config_guard.dart';

String _methodLabel(MdVerifyMethod m) => switch (m) {
      MdVerifyMethod.temporary => tr('仅使用临时验证码'),
      MdVerifyMethod.permanent => tr('仅使用自定义验证码'),
      MdVerifyMethod.both => tr('同时使用两种验证码'),
    };

Future<void> _setMethod(BuildContext context, MdVerifyMethod picked) async {
  final s = MdSettings.instance;
  if (picked == s.verifyMethod) return;
  try {
    if (s.isLocked(kOptionVerificationMethod)) {
      await s.unlockSecurity(context);
      if (!context.mounted || s.isLocked(kOptionVerificationMethod)) return;
    }
    await s.setVerifyMethod(picked, context: context);
  } catch (e) {
    showToast(tr('修改失败：{0}', [e]));
  } finally {
    s.lock();
  }
}

void _copyShare(String id, String code) {
  Clipboard.setData(ClipboardData(text: tr('设备 ID：{0}\n验证码：{1}', [id, code])));
  showToast(tr('已复制'));
}

void _copyId(String id) {
  Clipboard.setData(ClipboardData(text: id));
  showToast(tr('已复制'));
}

void mdCopyLocalDevice({required bool withCode}) {
  final model = gFFI.serverModel;
  if (withCode) {
    _copyShare(model.serverId.text, model.serverPasswd.text);
  } else {
    _copyId(model.serverId.text);
  }
}

/// macOS native shell: the 开始协助 page (MdAssistPage in
/// custom/macos/md_shell.swift). [MdSetupState] must be attached while it
/// shows; ServerModel, MdSettings and MdServerSettings drive updates.
Map<String, Object?> mdAssistNative() {
  final model = gFFI.serverModel;
  final method = MdSettings.instance.verifyMethod;
  final showsTemp = method != MdVerifyMethod.permanent;
  final setup = MdSetupState.instance.items();
  return {
    'kind': 'assist',
    'setup': [
      for (final item in setup)
        {
          'symbol': item.symbol,
          'title': item.title,
          'body': item.description,
          'action': item.actionLabel,
        },
    ],
    if (MdShell.swiftUIPages)
      'remoteSetup': MdSetupState.instance.macChecklist(setup),
    'device': {
      'title': tr('本设备'),
      'allow': tr('允许他人远程协助'),
      'service':
          _MdAssistService.want ?? !mainGetBoolOptionSync(kOptionStopService),
      'idLabel': tr('本设备 ID'),
      'id': model.serverId.text,
      'methodLabel': tr('验证方式：'),
      'method': _methodLabel(method),
      'methods': [
        for (final (i, m) in MdVerifyMethod.values.indexed)
          {
            't': 'item',
            'id': i,
            'label': _methodLabel(m),
            'checked': m == method,
          },
      ],
      'temp': showsTemp,
      'code': showsTemp ? model.serverPasswd.text : '',
      'show': tr('显示'),
      'hide': tr('隐藏'),
      'codeSettings': tr('验证码设置'),
      'codeMenu': [
        {
          't': 'item',
          'id': 0,
          'label': tr('立即刷新'),
          'symbol': 'arrow.clockwise'
        },
      ],
      'share': tr('复制并分享'),
      'change': tr('修改'),
      'copyId': tr('复制 ID'),
      'caption': showsTemp ? tr('每次远控结束后自动刷新') : tr('使用你设置的自定义验证码连接本机'),
    },
    'partner': {
      'title': tr('远控伙伴设备'),
      'subtitle': tr('输入对方的设备 ID，连接时再输入对方的验证码'),
      'label': tr('伙伴的设备 ID'),
      'placeholder': tr('请输入设备 ID'),
      'connect': tr('连接'),
    },
  };
}

class _MdAssistService {
  /// The switch's new value while the service is being toggled.
  static bool? want;
}

/// Runs what MdAssistPage reports. [blocked] is the mdRemoteConfigGuard
/// rule, which covers the whole 本设备 card.
Future<void> mdAssistNativeEvent(
    BuildContext context,
    String? id,
    Object? value,
    Future<bool> Function() blocked,
    VoidCallback changed) async {
  final model = gFFI.serverModel;
  switch (id) {
    case 'setup':
      final items = MdSetupState.instance.items();
      final swiftChecklist = isMacOS && MdShell.swiftUIPages;
      final selected = switch (value) {
        int index when index >= 0 && index < items.length => items[index],
        String kind when swiftChecklist => items
            .where((item) => (item.nativeSetup ?? 'account') == kind)
            .firstOrNull,
        _ => null,
      };
      if (selected == null) return;
      if (swiftChecklist) {
        if (await blocked() || !context.mounted) return;
        if (!MdSetupState.instance.items().any(
            (item) => item.nativeSetup == selected.nativeSetup)) return;
      }
      selected.onAction();
      return;
    case 'connect':
      final peer = '$value'.replaceAll(' ', '');
      if (peer.isNotEmpty) await mdConnect(context, peer);
      return;
  }
  if (await blocked() || !context.mounted) return;
  switch (id) {
    case 'service':
      final on = value == true;
      _MdAssistService.want = on;
      changed();
      try {
        // Native confirmation (upstream's is a Flutter dialog with Android
        // wording); the service itself starts and stops as upstream does.
        final ok = await showMdConfirm(
          context,
          title: on ? tr('允许远程协助') : tr('关闭远程协助'),
          message: on
              ? tr('开启后，其他设备可以凭本机 ID 和验证码向本机发起远程协助。')
              : tr('关闭后，正在进行的远程连接会全部断开。'),
          confirmLabel: on ? tr('开启') : tr('关闭'),
          destructive: !on,
        );
        if (ok) await (on ? model.startService() : model.stopService());
      } finally {
        _MdAssistService.want = null;
        changed();
      }
    case 'method':
      if (value is int && value >= 0 && value < MdVerifyMethod.values.length) {
        await _setMethod(context, MdVerifyMethod.values[value]);
      }
    case 'codeMenu':
      if (value == 0) bind.mainUpdateTemporaryPassword();
    case 'share':
      _copyShare(model.serverId.text, model.serverPasswd.text);
    case 'change':
      await MdSettings.instance.changePermanentPassword(context);
    case 'copyId':
      _copyId(model.serverId.text);
  }
}

class AssistPage extends StatelessWidget {
  const AssistPage({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(40, 28, 40, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SetupCards(),
              ChangeNotifierProvider.value(
                value: gFFI.serverModel,
                child: mdRemoteConfigGuard(const _ThisDeviceCard()),
              ),
              const SizedBox(height: 18),
              const _PartnerCard(),
            ],
          ),
        ),
      ),
    );
  }
}

class _ThisDeviceCard extends StatefulWidget {
  const _ThisDeviceCard();

  @override
  State<_ThisDeviceCard> createState() => _ThisDeviceCardState();
}

class _ThisDeviceCardState extends State<_ThisDeviceCard> {
  bool _showCode = true;
  bool _serviceOn = true;

  @override
  void initState() {
    super.initState();
    _loadService();
    MdSettings.instance.load();
  }

  Future<void> _pickMethod(BuildContext anchor) async {
    final current = MdSettings.instance.verifyMethod;
    final picked = await showMdPopover<MdVerifyMethod>(
      anchor: anchor,
      alignLeft: true,
      width: 210,
      gap: 4,
      builder: (ctx) => MdMenuSurface(children: [
        for (final m in MdVerifyMethod.values)
          MdMenuItem(
            label: _methodLabel(m),
            trailing: m == current
                ? const Icon(Icons.check_rounded,
                    size: 16, color: MdColors.accent)
                : null,
            onTap: () => Navigator.of(ctx).pop(m),
          ),
      ]),
    );
    if (picked == null || !mounted) return;
    await _setMethod(context, picked);
  }

  Future<void> _openCodeMenu(BuildContext anchor) async {
    await showMdPopover<void>(
      anchor: anchor,
      width: 200,
      gap: 4,
      builder: (ctx) => MdMenuSurface(children: [
        MdMenuItem(
          icon: Icons.refresh_rounded,
          label: tr('立即刷新'),
          onTap: () {
            Navigator.of(ctx).pop();
            bind.mainUpdateTemporaryPassword();
          },
        ),
      ]),
    );
  }

  Future<void> _loadService() async {
    final v = await bind.mainGetOption(key: kOptionStopService);
    if (mounted) setState(() => _serviceOn = v != 'Y');
  }

  Future<void> _toggleService(bool on) async {
    setState(() => _serviceOn = on);
    await gFFI.serverModel.toggleService();
    await _loadService();
  }

  @override
  Widget build(BuildContext context) {
    final model = context.watch<ServerModel>();
    final id = model.serverId.text;
    final code = model.serverPasswd.text;
    return Container(
      decoration: _assistCard(),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(tr('本设备'), style: MdText.h2),
              const Spacer(),
              Text(tr('允许他人远程协助'), style: MdText.caption),
              const SizedBox(width: 8),
              Transform.scale(
                scale: 0.75,
                child: Switch(
                  value: _serviceOn,
                  thumbColor: const WidgetStatePropertyAll(Colors.white),
                  activeTrackColor: MdColors.accent,
                  onChanged: _toggleService,
                ),
              ),
            ],
          ),
          const Divider(height: 24, color: MdColors.cardBorder),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 4,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      height: _labelRowHeight,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(tr('本设备 ID'), style: MdText.caption),
                      ),
                    ),
                    const SizedBox(height: 6),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SelectableText(id, style: MdText.big),
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 6,
                child: ListenableBuilder(
                  listenable: MdSettings.instance,
                  builder: (context, _) => _codeColumn(context, id, code),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static const _labelRowHeight = 24.0;

  Widget _codeColumn(BuildContext context, String id, String code) {
    final method = MdSettings.instance.verifyMethod;
    final showsTemp = method != MdVerifyMethod.permanent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: _labelRowHeight,
          child: Row(children: [
            Text(tr('验证方式：'), style: MdText.caption),
            Builder(
              builder: (anchor) => _MethodChip(
                label: _methodLabel(method),
                onTap: () => _pickMethod(anchor),
              ),
            ),
          ]),
        ),
        const SizedBox(height: 6),
        if (showsTemp)
          Row(
            children: [
              Flexible(
                child: SizedBox(
                  width: 146,
                  height: 30,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: AlignmentDirectional.centerStart,
                    child: _MdCodeCells(code: code, show: _showCode),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _IconBtn(
                icon: _showCode
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                tooltip: _showCode ? tr('隐藏') : tr('显示'),
                onTap: () => setState(() => _showCode = !_showCode),
              ),
              Builder(
                builder: (anchor) => _IconBtn(
                  icon: Icons.settings_outlined,
                  tooltip: tr('验证码设置'),
                  onTap: () => _openCodeMenu(anchor),
                ),
              ),
              const SizedBox(width: 6),
              _SmallButton(
                label: tr('复制并分享'),
                onTap: () => _copyShare(id, code),
              ),
            ],
          )
        else
          Row(
            children: [
              const Text('••••••', style: MdText.big),
              const SizedBox(width: 10),
              _SmallButton(
                label: tr('修改'),
                onTap: () =>
                    MdSettings.instance.changePermanentPassword(context),
              ),
              const SizedBox(width: 6),
              _SmallButton(
                label: tr('复制 ID'),
                onTap: () => _copyId(id),
              ),
            ],
          ),
        const SizedBox(height: 4),
        Text(
          showsTemp ? tr('每次远控结束后自动刷新') : tr('使用你设置的自定义验证码连接本机'),
          style: MdText.caption,
        ),
      ],
    );
  }
}

/// The code in fixed, equal-width cells inside the 146pt slot: each dot sits
/// exactly where its character shows, one dot per character, and the
/// buttons after the slot never move.
class _MdCodeCells extends StatelessWidget {
  final String code;
  final bool show;
  const _MdCodeCells({required this.code, required this.show});

  static const slot = 146.0;

  @override
  Widget build(BuildContext context) {
    final chars = code.split('');
    final n = chars.isEmpty ? 6 : chars.length;
    final cell = (slot / n).clamp(0.0, 20.0);
    final size = (cell * 1.15).clamp(0.0, 24.0);
    final dot = (size * 0.34).roundToDouble();
    return SizedBox(
      width: cell * n,
      height: 30,
      child: Row(
        children: [
          for (var i = 0; i < n; i++)
            SizedBox(
              width: cell,
              child: Center(
                child: show && i < chars.length
                    ? Text(chars[i],
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.visible,
                        style: MdText.big.copyWith(
                            fontSize: size, letterSpacing: 0, height: 1.2))
                    : Container(
                        width: dot,
                        height: dot,
                        decoration: const BoxDecoration(
                            color: MdColors.textPrimary,
                            shape: BoxShape.circle),
                      ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MethodChip extends StatefulWidget {
  final String label;
  final VoidCallback onTap;
  const _MethodChip({required this.label, required this.onTap});

  @override
  State<_MethodChip> createState() => _MethodChipState();
}

class _MethodChipState extends State<_MethodChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 90),
            height: _ThisDeviceCardState._labelRowHeight,
            padding: const EdgeInsets.only(left: 6, right: 4),
            decoration: BoxDecoration(
              color: _hover ? Colors.black.mdAlpha(0.05) : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(widget.label,
                  style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: MdColors.textPrimary)),
              const Icon(Icons.expand_more_rounded,
                  size: 16, color: MdColors.textSecondary),
            ]),
          ),
        ),
      );
}

class _PartnerCard extends StatefulWidget {
  const _PartnerCard();

  @override
  State<_PartnerCard> createState() => _PartnerCardState();
}

class _PartnerCardState extends State<_PartnerCard> {
  final _ctrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _connect() {
    final id = _ctrl.text.replaceAll(' ', '');
    if (id.isEmpty) return;
    mdConnect(context, id);
  }

  @override
  Widget build(BuildContext context) {
    final can = _ctrl.text.trim().isNotEmpty;
    return Container(
      decoration: _assistCard(),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('远控伙伴设备'), style: MdText.h2),
          const SizedBox(height: 4),
          Text(tr('输入对方的设备 ID，连接时再输入对方的验证码'), style: MdText.caption),
          const Divider(height: 24, color: MdColors.cardBorder),
          Text(tr('伙伴的设备 ID'), style: MdText.caption),
          const SizedBox(height: 8),
          Row(
            children: [
              SizedBox(
                width: 220,
                height: 34,
                child: TextField(
                  controller: _ctrl,
                  onSubmitted: (_) => _connect(),
                  style: MdText.body,
                  textAlignVertical: TextAlignVertical.center,
                  decoration: InputDecoration(
                    hintText: tr('请输入设备 ID'),
                    hintStyle: MdText.itemDim.copyWith(fontSize: 13),
                    isDense: true,
                    filled: true,
                    fillColor: Colors.white,
                    // The outline fills the 34 px box, level with 连接 (it
                    // was drawn at the text's own height, ~28 px).
                    constraints: const BoxConstraints.tightFor(height: 34),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: MdColors.cardBorder)),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: MdColors.cardBorder)),
                    focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: MdColors.accent)),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(
                    minWidth: 96, minHeight: 34, maxHeight: 34),
                child: ElevatedButton(
                  onPressed: can ? _connect : null,
                  style: ElevatedButton.styleFrom(
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    backgroundColor: MdColors.accent,
                    disabledBackgroundColor: MdColors.pillGrey,
                    foregroundColor: Colors.white,
                    disabledForegroundColor: MdColors.textTertiary,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6)),
                  ),
                  child: Text(tr('连接')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _IconBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _IconBtn(
      {required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 17, color: MdColors.textSecondary),
        ),
      ),
    );
  }
}

class _SmallButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _SmallButton({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(5),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        // UU Windows #copyWidget: R4, 1 px black 15/255.
        decoration: BoxDecoration(
          color: MdColors.pillGrey,
          borderRadius: BorderRadius.circular(MdWin.on ? 4 : 5),
          border: MdWin.on ? Border.all(color: MdWin.softBorder) : null,
        ),
        child: Text(label,
            style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: MdColors.textPrimary)),
      ),
    );
  }
}

// UU Windows #localWidget / #remoteWidget (QSS 75–84): R4, 1 px black 24/255.
BoxDecoration _assistCard() => MdWin.on
    ? BoxDecoration(
        color: MdColors.cardBg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: MdWin.fieldBorder),
      )
    : mdCard();
