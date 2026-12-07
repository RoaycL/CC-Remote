// "Relay required" prompt and the self-hosted relay deployment guide.
// The public server only provides ID/rendezvous; when hole punching fails the
// user has to run their own relay (hbbr). Detection lives in relay/ (T46).
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import '../windows_ui_font.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';

import '../i18n/i18n.dart';
import '../native/md_native.dart' show mdNativeAlert;
import '../native/md_sheet.dart';
import '../pages/server_settings_page.dart';
import '../settings/settings_native.dart' show MdNativeSettings;
import '../settings/settings_page.dart';
import '../theme.dart';
import 'md_dialog.dart';
import 'md_overlay_dialog.dart';
import '../account/md_login_sheet.dart';

const _kComposeSnippet = '''services:
  hbbr:
    image: rustdesk/rustdesk-server:1.1.16
    command: ["hbbr", "-k", "_"]
    network_mode: host
    restart: unless-stopped
    volumes:
      - ./data:/root''';

const _kStartCommand = 'docker compose up -d';

const _kKeyCommand = 'cat data/id_ed25519.pub';

/// Window method a session window sends to the main window to open the relay
/// settings there (settings must not open inside a remote-session window).
const kMdOpenRelaySettings = 'md_open_relay_settings';

/// Opens the network settings where the relay address is entered.
void openMdRelaySettings(BuildContext context) {
  if (Platform.isMacOS) {
    showMdSettings(context, tab: MdSettingsTab.network);
  } else if (MdNativeSettings.available) {
    MdNativeSettings.open(context, MdSettingsTab.network).then((ok) {
      if (!ok && context.mounted) showMdServerSettings(context);
    });
  } else {
    showMdServerSettings(context);
  }
}

/// Window method a session window sends to the main window to sign in.
const kMdOpenLogin = 'md_open_login';

/// Main-window side of [kMdOpenRelaySettings] / [kMdOpenLogin]. Returns true
/// when handled.
bool mdHandleMainWindowCall(String method) {
  if (method != kMdOpenRelaySettings && method != kMdOpenLogin) return false;
  () async {
    await windowOnTop(null);
    if (method == kMdOpenLogin) {
      await mdLogin();
      return;
    }
    final ctx = globalKey.currentContext;
    if (ctx != null && ctx.mounted) openMdRelaySettings(ctx);
  }();
  return true;
}

/// Shown when a connection needs a relay. [unreachable] means the user has
/// configured a relay but it could not be reached.
Future<void> showMdRelayRequired(BuildContext context,
    {bool unreachable = false}) async {
  // macOS: a native alert sheet (查看部署方法 is the default).
  final native = await mdNativeAlert(
    title: _relayTitle(unreachable),
    message: _relayMessage(unreachable),
    buttons: [
      tr('查看部署方法'),
      if (unreachable) tr('检查网络设置'),
      tr('取消'),
    ],
    cancel: unreachable ? 2 : 1,
  );
  if (native != null) {
    if (!context.mounted) return;
    if (native.button == 0) {
      await showMdRelayGuide(context);
    } else if (unreachable && native.button == 1) {
      openMdRelaySettings(context);
    }
    return;
  }
  if (!context.mounted) return;
  final next = await showMdDialog<String>(
    context,
    builder: (ctx) => _RelayRequiredFrame(
      unreachable: unreachable,
      onCancel: () => Navigator.of(ctx).pop(),
      onSettings: () => Navigator.of(ctx).pop('settings'),
      onGuide: () => Navigator.of(ctx).pop('guide'),
    ),
  );
  if (!context.mounted) return;
  if (next == 'guide') {
    await showMdRelayGuide(context);
  } else if (next == 'settings') {
    openMdRelaySettings(context);
  }
}

String _relayTitle(bool unreachable) =>
    unreachable ? tr('无法连接你的中继服务器') : tr('这次连接需要中继服务器');

String _relayMessage(bool unreachable) => unreachable
    ? tr('直连和打洞都没有成功，转而使用你设置的中继服务器时也连接失败。请确认中继服务器正在运行、端口已放行，并且地址填写正确。')
    : tr(
        '两台设备之间无法直接建立连接（常见于运营商网络或公司网络），需要通过中继服务器转发。{0} 不提供公共中继，你可以在自己的服务器上部署一个，只需几分钟。',
        [tr('CC远程')]);

String _guideIntro() => tr(
    '中继只在两台设备无法直连时转发画面，流量走你自己的服务器。需要一台有公网 IPv4 或 IPv6 地址的服务器（Linux，已安装 Docker）。');

/// The guide's steps: (title, description, code).
List<(String, String, String?)> _guideSteps() => [
      (
        tr('创建配置文件'),
        tr('在服务器上新建一个目录，保存为 docker-compose.yml：'),
        _kComposeSnippet
      ),
      (tr('启动中继'), tr('在该目录下运行：'), _kStartCommand),
      (tr('查看中继密钥'), tr('密钥用于阻止其他人使用你的中继，运行以下命令后复制输出内容：'), _kKeyCommand),
      (
        tr('放行端口'),
        tr('在服务器防火墙和云服务商安全组中放行 TCP 21117 端口。如果改用其他端口，端口号需不小于 1024。'),
        null
      ),
      (
        tr('填写到 {0}', [tr('CC远程')]),
        tr('打开「设置 → 网络」，填写中继地址和密钥。登录后会自动同步到你的其他设备；由你发起连接时，对方也会使用你的中继，无需在对方设备上设置。'),
        null
      ),
    ];

/// Step-by-step guide for running a relay on the user's own server.
Future<void> showMdRelayGuide(BuildContext context) async {
  // macOS: a native sheet.
  final steps = _guideSteps();
  final native = await MdSheet.show(
    build: () => {
      'title': tr('部署自己的中继服务器'),
      'width': 520,
      'maxHeight': 440,
      'message': _guideIntro(),
      'groups': [
        {
          'plain': true,
          'rows': [
            for (var i = 0; i < steps.length; i++)
              {
                't': 'step',
                'n': i + 1,
                'title': steps[i].$1,
                'desc': steps[i].$2,
                if (steps[i].$3 != null) ...{
                  'code': steps[i].$3,
                  'copy': 'copy$i',
                  'copyLabel': tr('复制'),
                },
              },
          ],
        },
      ],
      'buttons': [
        {'id': 'close', 'label': tr('关闭'), 'cancel': true},
        {'id': 'fill', 'label': tr('填写中继地址'), 'primary': true},
      ],
    },
    onEvent: (sheet, id, _) async {
      if (id == 'close') return sheet.close();
      if (id == 'fill') {
        sheet.close();
        if (context.mounted) openMdRelaySettings(context);
        return;
      }
      final i = int.tryParse(id.replaceFirst('copy', ''));
      final code = i != null && i >= 0 && i < steps.length ? steps[i].$3 : null;
      if (code != null) {
        await Clipboard.setData(ClipboardData(text: code));
        showToast(tr('已复制'));
      }
    },
  );
  if (native || !context.mounted) return;
  return showMdDialog<void>(
    context,
    builder: (ctx) => _RelayGuideFrame(
      onClose: () => Navigator.of(ctx).pop(),
      onFill: () {
        Navigator.of(ctx).pop();
        openMdRelaySettings(context);
      },
    ),
  );
}

/// Session-window variant: the connection already failed, so every exit closes
/// the session; filling in the relay opens the settings in the main window.
void showMdSessionRelayFailure(OverlayDialogManager dialogManager,
    {required bool unreachable}) {
  dialogManager.dismissAll();
  var showGuide = false;
  dialogManager.show(
    (setState, close, context) {
      void end() {
        close();
        closeConnection();
      }

      void fill() {
        rustDeskWinManager.call(WindowType.Main, kMdOpenRelaySettings, '');
        end();
      }

      return MdOverlayDialog(
        onEscape: end,
        child: showGuide
            ? _RelayGuideFrame(onClose: end, onFill: fill)
            : _RelayRequiredFrame(
                unreachable: unreachable,
                onCancel: end,
                onSettings: fill,
                onGuide: () => setState(() => showGuide = true),
              ),
      );
    },
    tag: 'md-relay-failure',
  );
}

/// Session-window dialog for the account-gated ID server: the user must sign
/// in ([unavailable] == false) or the account service could not be reached.
void showMdSessionAccountGate(
    SessionID sessionId, OverlayDialogManager dialogManager,
    {required bool unavailable}) {
  dialogManager.dismissAll();
  dialogManager.show(
    (setState, close, context) {
      void end() {
        close();
        closeConnection();
      }

      return MdOverlayDialog(
        onEscape: end,
        child: MdDialogFrame(
          width: 380,
          title: unavailable ? tr('暂时无法验证账号') : tr('登录后才能连接'),
          actions: [
            MdButton(label: tr('取消'), onTap: end),
            MdButton(
              label: unavailable ? tr('重试') : tr('去登录'),
              kind: MdButtonKind.primary,
              onTap: () {
                if (unavailable) {
                  close();
                  bind.sessionReconnect(
                      sessionId: sessionId, forceRelay: false);
                } else {
                  rustDeskWinManager.call(WindowType.Main, kMdOpenLogin, '');
                  end();
                }
              },
            ),
          ],
          child: Text(
            unavailable
                ? tr('ID 服务器无法确认你的账号状态，可能是网络波动或服务正在维护。请稍后重新连接。')
                : tr('{0} 的连接服务仅对已登录用户开放。登录后重新发起连接即可，你的画面和数据仍然在设备之间直接传输。',
                    [tr('CC远程')]),
            style: const TextStyle(
                fontSize: 13, height: 1.5, color: MdColors.textSecondary),
          ),
        ),
      );
    },
    tag: 'md-account-gate',
  );
}

class _RelayRequiredFrame extends StatelessWidget {
  final bool unreachable;
  final VoidCallback onCancel;
  final VoidCallback onSettings;
  final VoidCallback onGuide;
  const _RelayRequiredFrame({
    required this.unreachable,
    required this.onCancel,
    required this.onSettings,
    required this.onGuide,
  });

  @override
  Widget build(BuildContext context) {
    return MdDialogFrame(
      width: 400,
      title: unreachable ? tr('无法连接你的中继服务器') : tr('这次连接需要中继服务器'),
      actions: [
        MdButton(label: tr('取消'), onTap: onCancel),
        if (unreachable) MdButton(label: tr('检查网络设置'), onTap: onSettings),
        MdButton(
          label: tr('查看部署方法'),
          kind: MdButtonKind.primary,
          onTap: onGuide,
        ),
      ],
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: MdColors.accentSoft,
              borderRadius: BorderRadius.circular(9),
            ),
            child: const Icon(Icons.alt_route_rounded,
                size: 20, color: MdColors.accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              unreachable
                  ? tr(
                      '直连和打洞都没有成功，转而使用你设置的中继服务器时也连接失败。请确认中继服务器正在运行、端口已放行，并且地址填写正确。')
                  : tr(
                      '两台设备之间无法直接建立连接（常见于运营商网络或公司网络），需要通过中继服务器转发。{0} 不提供公共中继，你可以在自己的服务器上部署一个，只需几分钟。',
                      [tr('CC远程')]),
              style: const TextStyle(
                  fontSize: 13, height: 1.5, color: MdColors.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _RelayGuideFrame extends StatelessWidget {
  final VoidCallback onClose;
  final VoidCallback onFill;
  const _RelayGuideFrame({required this.onClose, required this.onFill});

  @override
  Widget build(BuildContext context) {
    return MdDialogFrame(
      width: 500,
      title: tr('部署自己的中继服务器'),
      actions: [
        MdButton(label: tr('关闭'), onTap: onClose),
        MdButton(
          label: tr('填写中继地址'),
          kind: MdButtonKind.primary,
          onTap: onFill,
        ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 480),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                tr('中继只在两台设备无法直连时转发画面，流量走你自己的服务器。需要一台有公网 IPv4 或 IPv6 地址的服务器（Linux，已安装 Docker）。'),
                style: const TextStyle(
                    fontSize: 13, height: 1.5, color: MdColors.textSecondary),
              ),
              const SizedBox(height: 16),
              _Step(
                index: 1,
                title: tr('创建配置文件'),
                desc: tr('在服务器上新建一个目录，保存为 docker-compose.yml：'),
                code: _kComposeSnippet,
              ),
              _Step(
                index: 2,
                title: tr('启动中继'),
                desc: tr('在该目录下运行：'),
                code: _kStartCommand,
              ),
              _Step(
                index: 3,
                title: tr('查看中继密钥'),
                desc: tr('密钥用于阻止其他人使用你的中继，运行以下命令后复制输出内容：'),
                code: _kKeyCommand,
              ),
              _Step(
                index: 4,
                title: tr('放行端口'),
                desc: tr(
                    '在服务器防火墙和云服务商安全组中放行 TCP 21117 端口。如果改用其他端口，端口号需不小于 1024。'),
              ),
              _Step(
                index: 5,
                title: tr('填写到 {0}', [tr('CC远程')]),
                desc: tr(
                    '打开「设置 → 网络」，填写中继地址和密钥。登录后会自动同步到你的其他设备；由你发起连接时，对方也会使用你的中继，无需在对方设备上设置。'),
                last: true,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  final int index;
  final String title;
  final String desc;
  final String? code;
  final bool last;
  const _Step({
    required this.index,
    required this.title,
    required this.desc,
    this.code,
    this.last = false,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            decoration: const BoxDecoration(
              color: MdColors.accent,
              shape: BoxShape.circle,
            ),
            child: Text('$index',
                style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 2),
                Text(title,
                    style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: MdColors.textPrimary)),
                const SizedBox(height: 4),
                Text(desc,
                    style: const TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: MdColors.textSecondary)),
                if (code != null) ...[
                  const SizedBox(height: 8),
                  _CodeBlock(code!),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CodeBlock extends StatelessWidget {
  final String code;
  const _CodeBlock(this.code);

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFF4F5F7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: MdColors.cardBorder),
      ),
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 44, 10),
            child: SelectableText(
              code,
              style: TextStyle(
                fontFamily: mdWindowsUiFontFamily ?? 'Menlo',
                fontFamilyFallback: ['Consolas', 'monospace'],
                fontSize: 12,
                height: 1.5,
                color: MdColors.textPrimary,
              ),
            ),
          ),
          Positioned(
            top: 4,
            right: 4,
            child: IconButton(
              tooltip: tr('复制'),
              iconSize: 15,
              splashRadius: 14,
              color: MdColors.textMuted,
              icon: const Icon(Icons.copy_rounded),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: code));
                showToast(tr('已复制'));
              },
            ),
          ),
        ],
      ),
    );
  }
}
