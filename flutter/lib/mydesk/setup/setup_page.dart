// Windows setup window (CC-Remote-<ver>-setup.exe → `--install`).
// Single page in the UU style: brand banner, one big install button,
// optional custom location, progress, done. Install work is in setup_backend.dart.
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import '../theme.dart';
import '../i18n/i18n.dart';
import 'setup_backend.dart';

const Size kMdSetupWindowSize = Size(640, 440);
const _kLicenseUrl = 'https://github.com/RoaycL/CC-Remote/blob/HEAD/LICENCE';
const _kDanger = Color(0xFFE5484D);

enum _Phase { welcome, working, done, failed }

class MdSetupPage extends StatefulWidget {
  const MdSetupPage({super.key, this.debugInfo, this.debugProgress});

  /// Previews/tests only: fixed setup info and an initial progress state.
  @visibleForTesting
  final MdSetupInfo? debugInfo;
  @visibleForTesting
  final MdSetupProgress? debugProgress;

  @override
  State<MdSetupPage> createState() => _MdSetupPageState();
}

class _MdSetupPageState extends State<MdSetupPage> {
  late final MdSetupInfo _info = widget.debugInfo ?? MdSetupInfo.read();
  late final TextEditingController _path = TextEditingController(
      text: _info.installedPath.isNotEmpty
          ? _info.installedPath
          : _info.defaultPath);
  _Phase _phase = _Phase.welcome;
  bool _custom = false;
  bool _agreed = true;
  bool _desktop = true;
  bool _startMenu = true;
  MdSetupProgress _progress = const MdSetupProgress(MdSetupState.idle, 0, '');
  String? _notice; // shown under the button on the welcome page
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    final p = widget.debugProgress;
    if (p != null) {
      _progress = p;
      _phase = switch (p.state) {
        MdSetupState.done => _Phase.done,
        MdSetupState.failed => _Phase.failed,
        MdSetupState.elevating || MdSetupState.running => _Phase.working,
        _ => _Phase.welcome,
      };
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _path.dispose();
    super.dispose();
  }

  String get _actionLabel {
    if (!_info.isInstalled) return tr('立即安装');
    return _info.installedVersion == _info.version ? tr('重新安装') : tr('立即升级');
  }

  Future<void> _start() async {
    if (!_agreed || _phase == _Phase.working) return;
    final path = _path.text.trim();
    if (path.isEmpty) {
      setState(() => _notice = tr('请选择安装位置'));
      return;
    }
    setState(() {
      _phase = _Phase.working;
      _notice = null;
      _progress = const MdSetupProgress(MdSetupState.elevating, 0, '');
    });
    final err = await mdSetupStart(path,
        desktopShortcut: _desktop, startMenu: _startMenu);
    if (!mounted) return;
    if (err.isNotEmpty) {
      setState(() {
        _phase = _Phase.failed;
        _progress = MdSetupProgress(MdSetupState.failed, 0, err);
      });
      return;
    }
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  void _tick() {
    final p = MdSetupProgress.read();
    if (!mounted) return;
    switch (p.state) {
      case MdSetupState.done:
        _poll?.cancel();
        setState(() {
          _progress = p;
          _phase = _Phase.done;
        });
      case MdSetupState.failed:
        _poll?.cancel();
        setState(() {
          _progress = p;
          _phase = _Phase.failed;
        });
      case MdSetupState.cancelled:
        _poll?.cancel();
        setState(() {
          _phase = _Phase.welcome;
          _notice = tr('需要管理员授权才能继续安装');
        });
      default:
        // Never let the bar go backwards between polls.
        if (p.percent >= _progress.percent || p.state != _progress.state) {
          setState(() => _progress = MdSetupProgress(p.state,
              p.percent < _progress.percent ? _progress.percent : p.percent, ''));
        }
    }
  }

  Future<void> _browse() async {
    final dir = await FilePicker.platform.getDirectoryPath(
        initialDirectory: File(_path.text).parent.path);
    if (dir == null || !mounted) return;
    final name = _info.defaultPath.split(RegExp(r'[\\/]')).last;
    final sep = Platform.isWindows ? '\\' : '/';
    setState(() => _path.text = dir.endsWith(name)
        ? dir
        : '${dir.endsWith(sep) ? dir.substring(0, dir.length - 1) : dir}$sep$name');
  }

  Future<void> _launch() async {
    await mdSetupLaunch();
    _close();
  }

  void _close() {
    windowManager.setPreventClose(false);
    windowManager.close();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white,
      child: DefaultTextStyle.merge(
        style: const TextStyle(
            fontSize: 13, color: MdColors.textPrimary, height: 1.4),
        child: Column(children: [
          _Banner(
            subtitle: switch (_phase) {
              _Phase.done => tr('安装完成，随时随地连接你的设备'),
              _ when _info.isInstalled =>
                tr('已安装 {0}，将更新到 {1}', [_info.installedVersion, _info.version]),
              _ => tr('安全、流畅的远程控制'),
            },
            version: _info.version,
            onMinimize: () => windowManager.minimize(),
            onClose: _phase == _Phase.working ? null : _close,
          ),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              child: KeyedSubtree(
                key: ValueKey(_phase),
                child: switch (_phase) {
                  _Phase.welcome => _welcome(),
                  _Phase.working => _working(),
                  _Phase.done => _done(),
                  _Phase.failed => _failed(),
                },
              ),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _welcome() {
    final canStart = _agreed && _info.msiFound;
    return Padding(
      padding: const EdgeInsets.fromLTRB(40, 0, 40, 18),
      child: Column(children: [
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          alignment: Alignment.topCenter,
          child: _custom
              ? _CustomPanel(
                  path: _path,
                  onBrowse: _browse,
                  desktop: _desktop,
                  startMenu: _startMenu,
                  onDesktop: (v) => setState(() => _desktop = v),
                  onStartMenu: (v) => setState(() => _startMenu = v),
                )
              : const SizedBox(width: double.infinity),
        ),
        const Spacer(flex: 3),
        _BigButton(label: _actionLabel, onTap: canStart ? _start : null),
        SizedBox(
          height: 26,
          child: Center(
            child: Text(
              !_info.msiFound ? tr('安装包不完整，请重新下载安装程序') : (_notice ?? ''),
              style: const TextStyle(fontSize: 12, color: _kDanger),
            ),
          ),
        ),
        const Spacer(flex: 2),
        Row(children: [
          _Check(
            value: _agreed,
            onChanged: (v) => setState(() => _agreed = v),
            child: Text.rich(TextSpan(children: [
              TextSpan(text: tr('我已阅读并同意')),
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: _Link(tr('《用户许可协议》'),
                    onTap: () => launchUrl(Uri.parse(_kLicenseUrl))),
              ),
            ])),
          ),
          const Spacer(),
          _Link(_custom ? tr('收起选项') : tr('自定义安装'),
              trailing: _custom
                  ? Icons.keyboard_arrow_up_rounded
                  : Icons.keyboard_arrow_down_rounded,
              onTap: () => setState(() => _custom = !_custom)),
        ]),
      ]),
    );
  }

  Widget _working() {
    final elevating = _progress.state == MdSetupState.elevating;
    final pct = (_progress.percent * 100).round();
    return Padding(
      padding: const EdgeInsets.fromLTRB(48, 44, 48, 18),
      child: Column(children: [
        Row(children: [
          Text(elevating ? tr('正在等待管理员授权…') : tr('正在安装…'),
              style: const TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w600)),
          const Spacer(),
          if (!elevating)
            Text('$pct%',
                style: const TextStyle(
                    fontSize: 13,
                    color: MdColors.textSecondary,
                    fontFeatures: [FontFeature.tabularFigures()])),
        ]),
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            minHeight: 8,
            value: elevating ? null : _progress.percent,
            backgroundColor: const Color(0xFFEDF1F7),
            valueColor: const AlwaysStoppedAnimation(MdColors.accent),
          ),
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            elevating ? tr('请在弹出的窗口中点击「是」') : tr('安装位置：{0}', [_path.text]),
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, color: MdColors.textTertiary),
          ),
        ),
        const Spacer(),
        Text(tr('安装过程中请勿关闭此窗口'),
            style: TextStyle(fontSize: 12, color: MdColors.textTertiary)),
      ]),
    );
  }

  Widget _done() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(40, 26, 40, 30),
      child: Column(children: [
        Container(
          width: 52,
          height: 52,
          decoration: const BoxDecoration(
              shape: BoxShape.circle, color: Color(0xFFE7F7EE)),
          child: const Icon(Icons.check_rounded,
              size: 30, color: Color(0xFF22A06B)),
        ),
        const SizedBox(height: 12),
        Text(_info.isInstalled ? tr('更新完成') : tr('安装完成'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const Spacer(),
        _BigButton(label: tr('立即体验'), onTap: _launch),
      ]),
    );
  }

  Widget _failed() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(40, 26, 40, 30),
      child: Column(children: [
        Container(
          width: 52,
          height: 52,
          decoration: const BoxDecoration(
              shape: BoxShape.circle, color: Color(0xFFFDECEC)),
          child: const Icon(Icons.priority_high_rounded,
              size: 28, color: _kDanger),
        ),
        const SizedBox(height: 12),
        Text(tr('安装没有完成'),
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        Text(
          _failureText(_progress.error),
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12.5, color: MdColors.textSecondary),
        ),
        if (_progress.error.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(tr('错误代码：{0}', [_progress.error.split(' ').first]),
              style: const TextStyle(
                  fontSize: 11, color: MdColors.textTertiary)),
        ],
        const Spacer(),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          _GhostButton(label: tr('退出'), onTap: _close),
          const SizedBox(width: 12),
          SizedBox(width: 200, child: _BigButton(label: tr('重试'), onTap: _start)),
        ]),
      ]),
    );
  }
}

/// Plain-language reason for a setup failure (MSI return code or start error).
String _failureText(String error) {
  final code = error.split(' ').first;
  return switch (code) {
    '1618' => tr('另一个程序正在安装，请等它完成后重试'),
    '1619' || '1620' || 'msi_missing' || 'worker_missing' || 'payload_unavailable' =>
      tr('安装包不完整，请重新下载安装程序'),
    '5' || '740' => tr('没有获得管理员权限，请重试并在弹窗中点击「是」'),
    '1638' => tr('电脑上已安装其他版本的 CC远程，请先在「设置 › 应用」中卸载后重试'),
    'invalid_path' => tr('安装位置无效，请换一个文件夹'),
    'installation_disabled' => tr('此电脑的管理员禁止了安装'),
    'install_in_progress' => tr('安装已在进行中'),
    '1603' => tr('安装失败，请关闭正在运行的 CC远程 后重试'),
    _ => tr('安装没有完成，请关闭正在运行的 CC远程 后重试'),
  };
}

// ── pieces ──────────────────────────────────────────────────────────────

class _Banner extends StatelessWidget {
  const _Banner({
    required this.subtitle,
    required this.version,
    required this.onMinimize,
    required this.onClose,
  });
  final String subtitle;
  final String version;
  final VoidCallback onMinimize;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 200,
      child: Stack(children: [
        const Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [MdColors.bannerStart, MdColors.bannerEnd],
              ),
            ),
          ),
        ),
        // soft decorative rings
        Positioned(
            right: -60, top: -80, child: _Ring(size: 260, alpha: 0.10)),
        Positioned(
            left: -40, bottom: -90, child: _Ring(size: 200, alpha: 0.07)),
        const Positioned.fill(child: DragToMoveArea(child: SizedBox.expand())),
        Positioned.fill(
          child: IgnorePointer(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(height: 8),
                Container(
                  width: 64,
                  height: 64,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: [
                      BoxShadow(
                          color: Colors.black.mdAlpha(0.12),
                          blurRadius: 16,
                          offset: const Offset(0, 6)),
                    ],
                  ),
                  child: Image.asset('assets/icon.png'),
                ),
                const SizedBox(height: 14),
                const Text('CC远程',
                    style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                        letterSpacing: 1)),
                const SizedBox(height: 4),
                Text(subtitle,
                    style: TextStyle(
                        fontSize: 12.5, color: Colors.white.mdAlpha(0.85))),
              ],
            ),
          ),
        ),
        Positioned(
          left: 14,
          top: 10,
          child: IgnorePointer(
            child: Text(version.isEmpty ? '' : 'v$version',
                style: TextStyle(
                    fontSize: 11, color: Colors.white.mdAlpha(0.7))),
          ),
        ),
        Positioned(
          right: 0,
          top: 0,
          child: Row(children: [
            _CaptionButton(glyph: '', onTap: onMinimize),
            _CaptionButton(glyph: '', onTap: onClose, close: true),
          ]),
        ),
      ]),
    );
  }
}

class _Ring extends StatelessWidget {
  const _Ring({required this.size, required this.alpha});
  final double size;
  final double alpha;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white.mdAlpha(alpha), width: 28),
          ),
        ),
      );
}

/// Windows-native caption glyph (Segoe Fluent Icons / MDL2) on the banner.
class _CaptionButton extends StatefulWidget {
  const _CaptionButton({required this.glyph, this.onTap, this.close = false});
  final String glyph;
  final VoidCallback? onTap;
  final bool close;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final bg = !_hover || !enabled
        ? Colors.transparent
        : widget.close
            ? const Color(0xFFC42B1C)
            : Colors.white.mdAlpha(0.16);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: 46,
          height: 32,
          color: bg,
          alignment: Alignment.center,
          child: Text(widget.glyph,
              style: TextStyle(
                  fontFamily: 'Segoe Fluent Icons',
                  fontFamilyFallback: const ['Segoe MDL2 Assets'],
                  fontSize: 10,
                  color: Colors.white.mdAlpha(enabled ? 1 : 0.4))),
        ),
      ),
    );
  }
}

class _BigButton extends StatefulWidget {
  const _BigButton({required this.label, this.onTap});
  final String label;
  final VoidCallback? onTap;

  @override
  State<_BigButton> createState() => _BigButtonState();
}

class _BigButtonState extends State<_BigButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final color = !enabled
        ? MdColors.accent.mdAlpha(0.4)
        : _down
            ? const Color(0xFF1F67D8)
            : _hover
                ? const Color(0xFF4A8EFF)
                : MdColors.accent;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _down = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _down = true),
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          width: 260,
          height: 44,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(22),
            boxShadow: enabled
                ? [
                    BoxShadow(
                        color: MdColors.accent.mdAlpha(0.28),
                        blurRadius: 14,
                        offset: const Offset(0, 5)),
                  ]
                : null,
          ),
          child: Text(widget.label,
              style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                  letterSpacing: 2)),
        ),
      ),
    );
  }
}

class _GhostButton extends StatelessWidget {
  const _GhostButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 44,
        width: 110,
        child: TextButton(
          onPressed: onTap,
          style: TextButton.styleFrom(
            foregroundColor: MdColors.textSecondary,
            backgroundColor: const Color(0xFFF2F4F7),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22)),
          ),
          child: Text(label, style: const TextStyle(fontSize: 14)),
        ),
      );
}

class _Link extends StatefulWidget {
  const _Link(this.label, {required this.onTap, this.trailing});
  final String label;
  final VoidCallback onTap;
  final IconData? trailing;

  @override
  State<_Link> createState() => _LinkState();
}

class _LinkState extends State<_Link> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final color = _hover ? const Color(0xFF1F67D8) : MdColors.accent;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(widget.label, style: TextStyle(fontSize: 12, color: color)),
          if (widget.trailing != null)
            Icon(widget.trailing, size: 16, color: color),
        ]),
      ),
    );
  }
}

class _Check extends StatelessWidget {
  const _Check(
      {required this.value, required this.onChanged, required this.child});
  final bool value;
  final ValueChanged<bool> onChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(!value),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            width: 15,
            height: 15,
            decoration: BoxDecoration(
              color: value ? MdColors.accent : Colors.white,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                  color: value ? MdColors.accent : Colors.black.mdAlpha(0.28),
                  width: 1.2),
            ),
            child: value
                ? const Icon(Icons.check_rounded, size: 12, color: Colors.white)
                : null,
          ),
          const SizedBox(width: 7),
          DefaultTextStyle.merge(
              style: const TextStyle(
                  fontSize: 12, color: MdColors.textSecondary),
              child: child),
        ]),
      ),
    );
  }
}

class _CustomPanel extends StatelessWidget {
  const _CustomPanel({
    required this.path,
    required this.onBrowse,
    required this.desktop,
    required this.startMenu,
    required this.onDesktop,
    required this.onStartMenu,
  });
  final TextEditingController path;
  final VoidCallback onBrowse;
  final bool desktop;
  final bool startMenu;
  final ValueChanged<bool> onDesktop;
  final ValueChanged<bool> onStartMenu;

  @override
  Widget build(BuildContext context) {
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c, width: w));
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(tr('安装位置'),
            style: TextStyle(fontSize: 12, color: MdColors.textSecondary)),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: SizedBox(
              height: 34,
              child: TextField(
                controller: path,
                style: const TextStyle(fontSize: 13),
                cursorColor: MdColors.accent,
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 9),
                  enabledBorder: border(Colors.black.mdAlpha(0.12)),
                  focusedBorder: border(MdColors.accent, 1.5),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 34,
            child: TextButton(
              onPressed: onBrowse,
              style: TextButton.styleFrom(
                foregroundColor: MdColors.textPrimary,
                backgroundColor: const Color(0xFFF2F4F7),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              child: Text(tr('浏览…'), style: TextStyle(fontSize: 13)),
            ),
          ),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          _Check(
              value: desktop,
              onChanged: onDesktop,
              child: Text(tr('创建桌面快捷方式'))),
          const SizedBox(width: 20),
          _Check(
              value: startMenu,
              onChanged: onStartMenu,
              child: Text(tr('添加到开始菜单'))),
        ]),
      ]),
    );
  }
}
