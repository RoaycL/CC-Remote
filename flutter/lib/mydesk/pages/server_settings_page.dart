import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';

import '../server_config.dart';
import '../theme.dart';

void showMdServerSettings(BuildContext context) {
  Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const MdServerSettingsPage()));
}

class MdSettingsMenu extends StatelessWidget {
  const MdSettingsMenu({super.key});

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<bool>(
      tooltip: '设置',
      padding: EdgeInsets.zero,
      offset: const Offset(0, 36),
      color: MdColors.contentBg,
      onSelected: (serverSettings) {
        if (serverSettings) {
          showMdServerSettings(context);
        } else {
          DesktopTabPage.onAddSetting();
        }
      },
      itemBuilder: (_) => const [
        PopupMenuItem(value: true, child: Text('服务器设置', style: MdText.body)),
        PopupMenuItem(value: false, child: Text('应用设置', style: MdText.body)),
      ],
      child: const SizedBox(
        width: 36,
        height: 28,
        child: Icon(
          Icons.menu_rounded,
          size: 18,
          color: MdColors.textSecondary,
        ),
      ),
    );
  }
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
                  const Text('尚未配置服务器 · 登录账号自动同步 / 手动设置', style: MdText.h2),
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
                            onPressed:
                                settings.busy ? null : () => loginDialog(),
                            child: const Text('登录账号'),
                          ),
                        TextButton(
                          onPressed: () => showMdServerSettings(context),
                          child: const Text('手动设置'),
                        ),
                        TextButton(
                          onPressed: settings.busy
                              ? null
                              : () => settings.setPublicServer(true),
                          child: const Text('使用公共服务器'),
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
    _account.text = config.apiServer;
    _id.text = config.idServer;
    _relay.text = config.relayServer;
    _key.text = config.key;
  }

  MdServerConfig _draft() => MdServerConfig(
        apiServer: _account.text,
        idServer: _id.text,
        relayServer: _relay.text,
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
    if (!_settings.loggedIn) return '未登录';
    final time = _settings.syncedAt;
    if (time == null) return '仅本机';
    final formats = MaterialLocalizations.of(context);
    return '已同步 · ${formats.formatCompactDate(time)} '
        '${formats.formatTimeOfDay(TimeOfDay.fromDateTime(time))}';
  }

  @override
  Widget build(BuildContext context) {
    final enabled = !_settings.busy && _settings.local != null;
    final light = ThemeData.light();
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
          title: const Text('服务器设置', style: MdText.h2),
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
                  _field('账号服务器', _account, enabled, hint: 'https://…'),
                  _field('ID 服务器', _id, enabled, hint: 'hbbs 主机名或 IP'),
                  _field('中继服务器', _relay, enabled, hint: 'hbbr 主机名或 IP'),
                  _field('Key', _key, enabled, secret: true),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton(
                        onPressed:
                            enabled ? () => _settings.save(_draft()) : null,
                        child: const Text('保存'),
                      ),
                      OutlinedButton(
                        onPressed: enabled && _settings.loggedIn ? _sync : null,
                        child: const Text('从账号同步'),
                      ),
                      OutlinedButton(
                        onPressed:
                            enabled ? () => _settings.test(_draft()) : null,
                        child: const Text('测试连接'),
                      ),
                      if (_settings.usePublicServer)
                        TextButton(
                          onPressed: enabled
                              ? () => _settings.setPublicServer(false)
                              : null,
                          child: const Text('停用公共服务器'),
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
                  tooltip: _showKey ? '隐藏 Key' : '显示 Key',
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
