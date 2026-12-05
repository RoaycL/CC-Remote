// Session security popover, opened from the shield next to the device name.
// Shows how the connection is protected and the three protections a user most
// often wants at hand (privacy mode, mute, lock when the session ends).
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show isWindows;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

import '../i18n/i18n.dart';
import '../theme.dart';
import '../widgets/popover.dart';

const _ok = Color(0xff2f8a5b);
const _warn = Color(0xffc9741f);

/// Snapshot of the connection's protection, shared by the shield and the panel.
class MdSessionSecurity {
  MdSessionSecurity(String id)
      : connection = ConnectionTypeState.find(id),
        fingerprint = FingerprintState.find(id).value;

  final ConnectionType connection;
  final String fingerprint;

  bool get valid => connection.isValid();
  String get _stream => connection.stream_type.value;
  bool get lan => _stream == 'LAN' || _stream == 'LAN (unverified)';
  bool get lanUnverified => _stream == 'LAN (unverified)';
  bool get encrypted => connection.secure.value == ConnectionType.strSecure;
  bool get direct => connection.direct.value == ConnectionType.strDirect;
  bool get trusted => encrypted && !lanUnverified;

  String get transport => lan
      ? tr('局域网直连')
      : direct
          ? tr('直连')
          : tr('中继');

  String get summary => lanUnverified
      ? tr('对方身份未经核实')
      : encrypted
          ? tr('加密连接')
          : tr('未加密连接');
}

Future<void> showMdSecurityPanel(BuildContext anchor, FFI ffi) =>
    showMdPopover<void>(
      anchor: anchor,
      alignLeft: true,
      width: 300,
      gap: 6,
      builder: (_) => _SecurityPanel(ffi: ffi),
    );

class _SecurityPanel extends StatefulWidget {
  const _SecurityPanel({required this.ffi});

  final FFI ffi;

  @override
  State<_SecurityPanel> createState() => _SecurityPanelState();
}

class _SecurityPanelState extends State<_SecurityPanel> {
  List<TToggleMenu> _toggles = const [];
  bool _loaded = false;

  FFI get ffi => widget.ffi;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    if (ffi.closed) return;
    final toggles = await toolbarDisplayToggle(context, ffi.id, ffi);
    if (!mounted) return;
    setState(() {
      _toggles = toggles;
      _loaded = true;
    });
  }

  TToggleMenu? _toggle(String action) =>
      _toggles.where((menu) => menu.actionId == action).firstOrNull;

  Future<void> _set(ValueChanged<bool?>? onChanged, bool value) async {
    onChanged?.call(value);
    // The toolbar callbacks update session options asynchronously.
    await Future.delayed(const Duration(milliseconds: 150));
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    return MdGlass(
      glass: mdGlassPlatform,
      radius: mdGlassPlatform ? 14 : 8,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      child: Obx(() {
        final security = MdSessionSecurity(ffi.id);
        final privacy = PrivacyModeState.find(ffi.id);
        final pi = ffi.ffiModel.pi;
        final privacyMenus = privacy.value.isEmpty &&
                (!pi.features.privacyMode || !ffi.ffiModel.keyboard)
            ? <TToggleMenu>[]
            : toolbarPrivacyMode(privacy, context, ffi.id, ffi);
        final privacyOn = privacy.value.isNotEmpty;
        final mute = _toggle(kShortcutActionToggleMute);
        final lockAfter = _toggle(kShortcutActionToggleLockAfterSessionEnd);
        final attention = !security.trusted ||
            (!privacyOn && lockAfter?.value != true);

        return DefaultTextStyle(
          style: const TextStyle(fontSize: 13, color: MdColors.textPrimary),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(tr('安全状态'),
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.w600)),
                  const Spacer(),
                  _Badge(attention: attention),
                ],
              ),
              const SizedBox(height: 8),
              _Row(
                icon: security.trusted
                    ? Icons.lock_outline
                    : Icons.lock_open_outlined,
                iconColor: security.trusted ? _ok : _warn,
                title: security.summary,
                subtitle: [
                  security.transport,
                  if (security.fingerprint.isNotEmpty)
                    tr('指纹 {0}', [security.fingerprint]),
                ].join(' · '),
              ),
              if (privacyMenus.isNotEmpty)
                _Row(
                  icon: Icons.visibility_off_outlined,
                  title: tr('隐私模式'),
                  subtitle: privacyOn
                      ? tr('已开启，被控端屏幕不显示操作')
                      : tr('未开启，被控端旁人可见'),
                  trailing: _MdSwitch(
                    value: privacyOn,
                    onChanged: (on) {
                      final menu = on
                          ? privacyMenus.first
                          : privacyMenus.firstWhere((m) => m.value,
                              orElse: () => privacyMenus.first);
                      _set(menu.onChanged, on);
                    },
                  ),
                ),
              if (mute != null)
                _Row(
                  icon: mute.value
                      ? Icons.volume_off_outlined
                      : Icons.volume_up_outlined,
                  title: tr('静音'),
                  subtitle: mute.value ? tr('不播放被控端声音') : tr('播放被控端声音'),
                  trailing: _MdSwitch(
                    value: mute.value,
                    onChanged: mute.onChanged == null
                        ? null
                        : (on) => _set(mute.onChanged, on),
                  ),
                ),
              if (lockAfter != null)
                _Row(
                  icon: Icons.lock_clock_outlined,
                  title: tr('结束后锁屏'),
                  subtitle: lockAfter.value
                      ? tr('断开后自动锁定被控端')
                      : tr('未开启'),
                  trailing: _MdSwitch(
                    value: lockAfter.value,
                    onChanged: lockAfter.onChanged == null
                        ? null
                        : (on) => _set(lockAfter.onChanged, on),
                  ),
                ),
              if (!_loaded)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Center(
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    ),
                  ),
                ),
            ],
          ),
        );
      }),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.attention});

  final bool attention;

  @override
  Widget build(BuildContext context) {
    final color = attention ? _warn : _ok;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.mdAlpha(0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            attention ? Icons.gpp_maybe_outlined : Icons.verified_user_outlined,
            size: 13,
            color: color,
          ),
          const SizedBox(width: 3),
          Text(
            attention ? tr('需关注') : tr('已保护'),
            style: TextStyle(fontSize: 12, color: color, height: 1.2),
          ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.iconColor,
    this.trailing,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color? iconColor;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          // UU: 24 px panel icons on Windows, 20 pt on macOS.
          Icon(icon,
              size: isWindows ? 24 : 20,
              color: iconColor ?? MdColors.textSecondary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 13)),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 11.5, color: MdColors.textTertiary),
                ),
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
        ],
      ),
    );
  }
}

class _MdSwitch extends StatelessWidget {
  const _MdSwitch({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  // UU's switch is 38×21.
  Widget build(BuildContext context) => SizedBox(
        height: 21,
        child: FittedBox(
          child: Switch(
            value: value,
            thumbColor: const WidgetStatePropertyAll(Colors.white),
            activeTrackColor: MdColors.accent,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onChanged: onChanged,
          ),
        ),
      );
}
