import '../security/app_lock.dart';
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../widgets/open_icon.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../server_config.dart';
import '../theme.dart';
import '../windows_ui_font.dart';
import '../widgets/relay_guide.dart';
import '../update.dart';
import '../updater/preview.dart';
import '../widgets/popover.dart';
import '../widgets/tool_target.dart';
import '../brand.dart';
import '../i18n/i18n.dart';
import '../native/md_native.dart' show mdNativeCall;
import '../widgets/remote_config_guard.dart';
import '../account/md_login_sheet.dart';

void showMdServerSettings(BuildContext context) {
  Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(
      builder: (_) => mdRemoteConfigGuard(const MdServerSettingsPage())));
}

class MdSettingsMenu extends StatelessWidget {
  final VoidCallback onSettings;
  const MdSettingsMenu({super.key, required this.onSettings});

  @override
  Widget build(BuildContext context) {
    return Builder(builder: (anchor) {
      return _MenuIconButton(
        onTap: () => showMdPopover<void>(
          anchor: anchor,
          width: 180,
          builder: (ctx) {
            void run(VoidCallback f) {
              Navigator.of(ctx).pop();
              f();
            }

            return MdMenuSurface(children: [
              MdMenuItem(
                icon: Icons.settings_outlined,
                label: tr('设置'),
                onTap: () => run(onSettings),
              ),
              MdMenuItem(
                icon: Icons.dns_outlined,
                label: tr('服务器设置'),
                onTap: () => run(() => openMdRelaySettings(context)),
              ),
              if (MdAppLock.instance.available)
                MdMenuItem(
                  icon: Icons.lock_outline_rounded,
                  label: tr('安全锁定'),
                  onTap: () => run(MdAppLock.instance.lock),
                ),
              const MdMenuDivider(),
              MdMenuItem(
                icon: Icons.system_update_alt_rounded,
                label: tr('检查更新'),
                trailing: const MdUpdateDot(),
                onTap: () => run(() => showMdCheckUpdate(context)),
              ),
              if (Platform.isWindows || Platform.isMacOS)
                MdMenuItem(
                  icon: Icons.science_outlined,
                  label: tr('检查预览版更新'),
                  onTap: () => run(() => showMdCheckPreview(context)),
                ),
              MdMenuItem(
                icon: Icons.info_outline_rounded,
                label: tr('关于'),
                onTap: () => run(() => showMdAbout(context)),
              ),
            ]);
          },
        ),
      );
    });
  }
}

/// The ≡ menu as native NSMenu nodes (macOS Liquid Glass capsule); ids go
/// back to [mdSettingsMenuRun]. Same entries as [MdSettingsMenu].
List<Map<String, Object>> mdSettingsMenuNative() => [
      {'t': 'item', 'id': 1, 'label': tr('设置'), 'symbol': 'gearshape'},
      {'t': 'item', 'id': 2, 'label': tr('服务器设置'), 'symbol': 'server.rack'},
      if (MdAppLock.instance.available)
        {'t': 'item', 'id': 3, 'label': tr('安全锁定'), 'symbol': 'lock'},
      {'t': 'sep'},
      {
        't': 'item',
        'id': 4,
        'label': tr('检查更新'),
        'symbol': 'arrow.down.circle',
        if (mdUpdatePending) 'hint': tr('新版本'),
      },
      {
        't': 'item',
        'id': 6,
        'label': tr('检查预览版更新'),
        'symbol': 'arrow.down.circle',
      },
      {
        't': 'item',
        'id': 5,
        'label': tr('关于'),
        'symbol': 'info.circle',
      },
    ];

void mdSettingsMenuRun(BuildContext context, int id, VoidCallback onSettings) {
  switch (id) {
    case 1:
      onSettings();
    case 2:
      openMdRelaySettings(context);
    case 3:
      MdAppLock.instance.lock();
    case 4:
      showMdCheckUpdate(context);
    case 6:
      showMdCheckPreview(context);
    case 5:
      showMdAbout(context);
  }
}

class _MenuIconButton extends StatefulWidget {
  final VoidCallback onTap;
  const _MenuIconButton({required this.onTap});

  @override
  State<_MenuIconButton> createState() => _MenuIconButtonState();
}

class _MenuIconButtonState extends State<_MenuIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Tooltip(
          message: tr('菜单'),
          waitDuration: const Duration(milliseconds: 600),
          child: MdToolTarget(
            hover: _hover,
            child: Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                MdOpenIcon(Icons.menu_rounded,
                    size: 18,
                    strokeWidth: Platform.isWindows ? 1.5 : null,
                    color: Platform.isWindows
                        ? MdColors.textPrimary
                        : MdColors.textSecondary),
                // Windows: outside the glyph's top-right corner, not on the top bar.
                Positioned(
                    top: Platform.isWindows ? -1 : 3,
                    right: Platform.isWindows ? -4 : 3,
                    child: const MdUpdateDot()),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Small 「关于」 card.
Future<void> showMdAbout(BuildContext context) async {
  final version = await bind.mainGetVersion();
  // macOS: the standard About panel.
  if (Platform.isMacOS &&
      await mdNativeCall<bool>('aboutPanel', {
            'name': mdAppName,
            'version': version,
            'credits': tr('基于 RustDesk 开源项目（AGPL-3.0）'),
          }) ==
          true) {
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierColor: Colors.black.mdAlpha(0.18),
    builder: (ctx) => Center(
      child: Material(
        type: MaterialType.transparency,
        child: MdGlass(
          glass: Platform.isMacOS,
          radius: 16,
          padding: const EdgeInsets.fromLTRB(28, 26, 28, 20),
          child: SizedBox(
            width: 260,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Image.asset('assets/icon.png',
                    width: 64,
                    height: 64,
                    errorBuilder: (_, __, ___) => const Icon(
                        Icons.desktop_mac_outlined,
                        size: 56,
                        color: MdColors.accent)),
              ),
              const SizedBox(height: 12),
              Text(mdAppName,
                  style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: MdColors.textPrimary)),
              const SizedBox(height: 4),
              Text(tr('版本 {0}', [version]),
                  style: const TextStyle(
                      fontSize: 12, color: MdColors.textSecondary)),
              const SizedBox(height: 10),
              Text(tr('基于 RustDesk 开源项目（AGPL-3.0）'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 11.5, color: MdColors.textMuted)),
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                height: 30,
                child: TextButton(
                  style: TextButton.styleFrom(
                    backgroundColor: MdColors.accent,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(7)),
                  ),
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(tr('好的'), style: TextStyle(fontSize: 13)),
                ),
              ),
            ]),
          ),
        ),
      ),
    ),
  );
}

class MdServerSetupGate extends StatelessWidget {
  const MdServerSetupGate({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final settings = MdServerSettings.instance;
    return AnimatedBuilder(
      animation: settings,
      child: child,
      builder: (context, child) {
        if (settings.canUseIdServer) return child!;
        if (settings.local == null && settings.busy) {
          return const Center(child: CircularProgressIndicator());
        }
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Container(
              decoration: mdCard(),
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(tr('尚未配置服务器 · 登录账号自动同步 / 手动设置'), style: MdText.h2),
                  const SizedBox(height: 12),
                  TextButtonTheme(
                    data: TextButtonThemeData(
                      style: TextButton.styleFrom(
                        foregroundColor: MdColors.accent,
                        disabledForegroundColor: MdColors.actionDisabled,
                      ),
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      children: [
                        if (!settings.loggedIn)
                          TextButton(
                            onPressed: settings.busy ? null : () => mdLogin(),
                            child: Text(tr('登录账号')),
                          ),
                        TextButton(
                          onPressed: () => showMdServerSettings(context),
                          child: Text(tr('手动设置')),
                        ),
                        TextButton(
                          onPressed: settings.busy
                              ? null
                              : () => settings.setPublicServer(true),
                          child: Text(bind.mainGetCommonSync(
                                      key: 'md-public-server-default') ==
                                  'Y'
                              ? tr('使用内置服务器')
                              : tr('使用公共服务器')),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class MdServerSettingsPage extends StatefulWidget {
  const MdServerSettingsPage({super.key});

  @override
  State<MdServerSettingsPage> createState() => _MdServerSettingsPageState();
}

class _MdServerSettingsPageState extends State<MdServerSettingsPage> {
  final _settings = MdServerSettings.instance;
  final _account = TextEditingController();
  final _id = TextEditingController();
  final _relay = TextEditingController();
  final _relayKey = TextEditingController();
  final _key = TextEditingController();
  MdServerConfig? _shown;
  bool _showKey = false;

  @override
  void initState() {
    super.initState();
    _settings.addListener(_update);
    _update();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_settings.reload());
    });
  }

  @override
  void dispose() {
    _settings.removeListener(_update);
    _account.dispose();
    _id.dispose();
    _relay.dispose();
    _relayKey.dispose();
    _key.dispose();
    super.dispose();
  }

  void _update() {
    final local = _settings.local;
    if (local != null &&
        (_shown == null ||
            !local.matches(_shown!) ||
            local.apiServer != _shown!.apiServer)) {
      _fill(local);
    }
    setState(() {});
  }

  void _fill(MdServerConfig config) {
    _shown = config;
    _account.text = mdApiServerFieldText(config.apiServer);
    _id.text = config.idServer;
    _relay.text = config.relayServer;
    _relayKey.text = config.relayKey ?? '';
    _key.text = config.key;
  }

  MdServerConfig _draft() => MdServerConfig(
        apiServer: mdApiServerFromField(_account.text),
        idServer: _id.text,
        relayServer: _relay.text,
        relayKey: _relayKey.text,
        key: _key.text,
      );

  Future<void> _sync() async {
    await _settings.sync();
    final current = _settings.local;
    if (mounted && current != null && _settings.syncedAt != null) {
      setState(() => _fill(current));
    }
  }

  String _status(BuildContext context) {
    if (!_settings.loggedIn) return tr('未登录');
    final time = _settings.syncedAt;
    if (time == null) return tr('仅本机');
    final formats = MaterialLocalizations.of(context);
    return tr('已同步 · {0} {1}', [
      formats.formatCompactDate(time),
      formats.formatTimeOfDay(TimeOfDay.fromDateTime(time))
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = !_settings.busy && _settings.local != null;
    final light = mdWindowsUiTheme(ThemeData.light());
    return Theme(
      data: light.copyWith(
        colorScheme: light.colorScheme.copyWith(primary: MdColors.accent),
      ),
      child: Scaffold(
        backgroundColor: MdColors.contentBg,
        appBar: AppBar(
          backgroundColor: MdColors.contentBg,
          foregroundColor: MdColors.textPrimary,
          elevation: 0,
          title: Text(tr('服务器设置'), style: MdText.h2),
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: MdSizes.contentMaxWidth,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _field(tr('中继地址'), _relay, enabled,
                      hint: tr('host 或 host:21117')),
                  _field(tr('中继密钥'), _relayKey, enabled,
                      hint: tr('中继服务器的公钥，可留空'), secret: true),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(children: [
                      Expanded(
                        child: Text(
                          tr('中继设置会自动同步到你登录的其他设备。由你发起连接时，对方也会使用你的中继。'),
                          style: MdText.caption,
                        ),
                      ),
                      TextButton(
                        onPressed: () => showMdRelayGuide(context),
                        child: Text(tr('如何部署')),
                      ),
                    ]),
                  ),
                  _field(tr('ID 服务器'), _id, enabled,
                      hint: _settings.usePublicServer
                          ? tr('留空使用内置服务器')
                          : tr('host 或 host:21116')),
                  _field('Key', _key, enabled, secret: true),
                  _field(tr('账号服务器'), _account, enabled,
                      hint: tr('留空使用内置服务器')),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton(
                        onPressed:
                            enabled ? () => _settings.save(_draft()) : null,
                        child: Text(tr('保存')),
                      ),
                      OutlinedButton(
                        onPressed: enabled && _settings.loggedIn ? _sync : null,
                        child: Text(tr('从账号同步')),
                      ),
                      OutlinedButton(
                        onPressed:
                            enabled ? () => _settings.test(_draft()) : null,
                        child: Text(tr('测试连接')),
                      ),
                      if (_settings.usePublicServer)
                        TextButton(
                          onPressed: enabled
                              ? () => _settings.setPublicServer(false)
                              : null,
                          child: Text(tr('停用内置服务器')),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(_status(context), style: MdText.caption),
                  if (_settings.busy) ...[
                    const SizedBox(height: 8),
                    const LinearProgressIndicator(),
                  ],
                  if (_settings.message case final message?)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(message, style: MdText.body),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _field(
    String label,
    TextEditingController controller,
    bool enabled, {
    String? hint,
    bool secret = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: controller,
        enabled: enabled,
        obscureText: secret && !_showKey,
        autocorrect: false,
        enableSuggestions: false,
        style: MdText.body,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          isDense: true,
          border: const OutlineInputBorder(),
          suffixIcon: secret
              ? IconButton(
                  tooltip: _showKey ? tr('隐藏 Key') : tr('显示 Key'),
                  icon: Icon(
                    _showKey ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: enabled
                      ? () => setState(() => _showKey = !_showKey)
                      : null,
                )
              : null,
        ),
      ),
    );
  }
}
