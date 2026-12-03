// Update UI: check → in-place download → 「更新并重启」 with changelog.
// All logic lives in updater/update_model.dart (MdUpdateModel); this file is
// presentation only.
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'brand.dart';
import 'theme.dart';
import 'updater/update_model.dart';
import 'widgets/popover.dart';
import 'i18n/i18n.dart';

const _kReleasesPage = 'https://github.com/RoaycL/CC-Remote/releases';
const _kGreen = Color(0xFF34C759);
const _kOrange = Color(0xFFFF9500);

bool _dialogOpen = false;

/// Menu entry 「检查更新」: runs a visible check and shows the dialog.
Future<void> showMdCheckUpdate(BuildContext context) {
  final m = MdUpdateModel.instance;
  if (m.phase != MdUpdatePhase.downloading &&
      m.phase != MdUpdatePhase.ready &&
      m.phase != MdUpdatePhase.installing) {
    unawaited(m.check());
  }
  return showMdUpdateDialog(context);
}

/// Shows the update dialog bound to the model's live state. Only one
/// instance is open at a time.
Future<void> showMdUpdateDialog(BuildContext context) async {
  if (_dialogOpen) return;
  _dialogOpen = true;
  try {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.mdAlpha(0.18),
      barrierDismissible:
          MdUpdateModel.instance.phase != MdUpdatePhase.installing,
      builder: (_) => const _UpdateDialog(),
    );
  } finally {
    _dialogOpen = false;
  }
}

bool get mdUpdatePending {
  final p = MdUpdateModel.instance.phase;
  return p == MdUpdatePhase.available ||
      p == MdUpdatePhase.downloading ||
      p == MdUpdatePhase.ready;
}

/// Small red dot shown on the ≡ button / 「检查更新」 row while an update waits.
class MdUpdateDot extends StatelessWidget {
  const MdUpdateDot({super.key});

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: MdUpdateModel.instance,
        builder: (_, __) => mdUpdatePending
            ? Container(
                width: 7,
                height: 7,
                decoration: const BoxDecoration(
                    color: Color(0xFFFF3B30), shape: BoxShape.circle),
              )
            : const SizedBox.shrink(),
      );
}

// ------------------------------------------------------------------ dialog

class _UpdateDialog extends StatelessWidget {
  const _UpdateDialog();

  @override
  Widget build(BuildContext context) {
    final m = MdUpdateModel.instance;
    return Center(
      child: Material(
        type: MaterialType.transparency,
        child: MdGlass(
          glass: Platform.isMacOS,
          radius: 16,
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
          child: SizedBox(
            width: 380,
            child: AnimatedBuilder(
              animation: m,
              builder: (context, _) => AnimatedSize(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: _body(context, m),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, MdUpdateModel m) {
    void close() => Navigator.of(context).maybePop();
    switch (m.phase) {
      case MdUpdatePhase.idle:
      case MdUpdatePhase.checking:
        return _Centered(leading: _Spinner(), title: tr('正在检查更新…'));
      case MdUpdatePhase.upToDate:
        return _Centered(
          leading:
              const Icon(Icons.check_circle_rounded, size: 44, color: _kGreen),
          title: tr('已是最新版本'),
          desc: '$mdAppName ${m.currentVersion}',
          actions: [_Btn(label: tr('好的'), primary: true, onTap: close)],
        );
      case MdUpdatePhase.failed:
        return _Centered(
          leading: const Icon(Icons.error_outline_rounded,
              size: 44, color: _kOrange),
          title: tr('更新失败'),
          desc: m.error ?? tr('请检查网络连接后重试。'),
          actions: [
            _Btn(label: tr('关闭'), onTap: close),
            _Btn(
                label: tr('重试'),
                primary: true,
                onTap: () => unawaited(
                    m.latestVersion == null ? m.check() : m.download())),
          ],
        );
      case MdUpdatePhase.available:
      case MdUpdatePhase.downloading:
      case MdUpdatePhase.ready:
      case MdUpdatePhase.installing:
        return _NewVersion(m: m, onClose: close);
    }
  }
}

class _NewVersion extends StatelessWidget {
  final MdUpdateModel m;
  final VoidCallback onClose;
  const _NewVersion({required this.m, required this.onClose});

  @override
  Widget build(BuildContext context) {
    final ready =
        m.phase == MdUpdatePhase.ready || m.phase == MdUpdatePhase.installing;
    final date = m.publishedAt;
    final sub = [
      tr('当前 {0}', [m.currentVersion]),
      if (date != null)
        tr('发布于 {0}-{1}-{2}', [date.year, _2(date.month), _2(date.day)]),
    ].join(' · ');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: MdColors.accent.mdAlpha(0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(Icons.arrow_circle_up_rounded,
                color: MdColors.accent, size: 24),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ready
                      ? tr('新版本 {0} 已准备好', [m.latestVersion ?? ''])
                      : tr('发现新版本 {0}', [m.latestVersion ?? '']),
                  style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: MdColors.textPrimary),
                ),
                const SizedBox(height: 2),
                Text(sub,
                    style: const TextStyle(
                        fontSize: 12, color: MdColors.textSecondary)),
              ],
            ),
          ),
        ]),
        const SizedBox(height: 14),
        Text(tr('更新日志'),
            style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: MdColors.textSecondary)),
        const SizedBox(height: 6),
        _Changelog(notes: m.notes),
        const SizedBox(height: 14),
        _status(),
        _actions(),
      ],
    );
  }

  Widget _status() {
    switch (m.phase) {
      case MdUpdatePhase.downloading:
        final total = m.totalBytes;
        final done = m.downloadedBytes;
        final label = total != null && done != null
            ? tr('正在下载 {0} / {1}', [_mb(done), _mb(total)])
            : tr('正在下载…');
        return Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: m.progress,
                minHeight: 5,
                color: MdColors.accent,
                backgroundColor: Colors.black.mdAlpha(0.07),
              ),
            ),
            const SizedBox(height: 6),
            Text(label,
                style: const TextStyle(
                    fontSize: 11.5, color: MdColors.textSecondary)),
          ]),
        );
      case MdUpdatePhase.ready:
        return _Note(
          icon: m.hasActiveSessions
              ? Icons.warning_amber_rounded
              : Icons.restart_alt_rounded,
          color: m.hasActiveSessions ? _kOrange : MdColors.accent,
          text: m.hasActiveSessions
              ? tr('当前有远程会话，更新时连接会短暂中断，完成后远程服务会自动恢复。')
              : tr('更新包已下载完成。是否立即更新？{0} 会自动重启，远程服务随之恢复。', [mdAppName]),
        );
      case MdUpdatePhase.installing:
        return _Note(
          icon: Icons.downloading_rounded,
          color: MdColors.accent,
          text: tr('正在安装更新，完成后会自动重启…'),
          spinner: true,
        );
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _actions() {
    switch (m.phase) {
      case MdUpdatePhase.available:
        if (!m.canInstallInPlace) {
          return _ActionRow([
            _Btn(label: tr('稍后'), onTap: onClose),
            _Btn(
              label: tr('前往下载'),
              primary: true,
              onTap: () {
                onClose();
                unawaited(launchUrl(Uri.parse(_kReleasesPage),
                    mode: LaunchMode.externalApplication));
              },
            ),
          ]);
        }
        return _ActionRow([
          _Btn(label: tr('稍后'), onTap: onClose),
          _Btn(
              label: tr('下载更新'),
              primary: true,
              onTap: () => unawaited(m.download())),
        ]);
      case MdUpdatePhase.downloading:
        return _ActionRow([
          _Btn(label: tr('取消下载'), onTap: m.cancelDownload),
          _Btn(label: tr('后台下载'), onTap: onClose),
        ]);
      case MdUpdatePhase.ready:
        return _ActionRow([
          _Btn(label: tr('稍后'), onTap: onClose),
          _Btn(
              label: tr('更新并重启'),
              primary: true,
              onTap: () => unawaited(m.installAndRestart(
                  confirmActiveSessions: m.hasActiveSessions))),
        ]);
      default:
        return const SizedBox.shrink();
    }
  }
}

// ------------------------------------------------------------ changelog

/// Renders release notes. Supports what our CHANGELOG uses: `#` headings,
/// `-`/`*` bullets (nested by indent), `**bold**` and `` `code` ``.
class _Changelog extends StatelessWidget {
  final String? notes;
  const _Changelog({this.notes});

  static const _body =
      TextStyle(fontSize: 12.5, height: 1.45, color: MdColors.textPrimary);

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    for (final raw in (notes ?? '').trim().split('\n')) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) {
        if (children.isNotEmpty) children.add(const SizedBox(height: 6));
        continue;
      }
      final h = RegExp(r'^#{1,6}\s+(.*)$').firstMatch(line.trim());
      if (h != null) {
        if (children.isNotEmpty) children.add(const SizedBox(height: 4));
        children.add(Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: _rich(
              h.group(1)!,
              const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: MdColors.textPrimary)),
        ));
        continue;
      }
      final b = RegExp(r'^(\s*)[-*•]\s+(.*)$').firstMatch(line);
      if (b != null) {
        children.add(Padding(
          padding: EdgeInsets.only(
              left: (b.group(1)!.length ~/ 2) * 12.0, bottom: 3),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              margin: const EdgeInsets.only(top: 7, right: 7),
              width: 4,
              height: 4,
              decoration: const BoxDecoration(
                  color: MdColors.textSecondary, shape: BoxShape.circle),
            ),
            Expanded(child: _rich(b.group(2)!, _body)),
          ]),
        ));
        continue;
      }
      children.add(Padding(
        padding: const EdgeInsets.only(bottom: 3),
        child: _rich(line.trim(), _body),
      ));
    }
    if (children.isEmpty) {
      children.add(Text(tr('本次更新包含问题修复和体验改进。'), style: _body));
    }
    return Container(
      constraints: const BoxConstraints(maxHeight: 220),
      decoration: BoxDecoration(
        color: Colors.white.mdAlpha(Platform.isMacOS ? 0.55 : 1),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.black.mdAlpha(0.07)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      ),
    );
  }

  static Widget _rich(String text, TextStyle base) {
    final spans = <TextSpan>[];
    var i = 0;
    for (final mm in RegExp(r'\*\*(.+?)\*\*|`([^`]+)`').allMatches(text)) {
      if (mm.start > i) spans.add(TextSpan(text: text.substring(i, mm.start)));
      spans.add(mm.group(1) != null
          ? TextSpan(
              text: mm.group(1),
              style: const TextStyle(fontWeight: FontWeight.w700))
          : TextSpan(
              text: mm.group(2),
              style: TextStyle(
                  fontFamily: 'monospace',
                  backgroundColor: Colors.black.mdAlpha(0.05))));
      i = mm.end;
    }
    if (i < text.length) spans.add(TextSpan(text: text.substring(i)));
    return Text.rich(TextSpan(style: base, children: spans));
  }
}

// ------------------------------------------------------------ pieces

class _Centered extends StatelessWidget {
  final Widget leading;
  final String title;
  final String? desc;
  final List<Widget> actions;
  const _Centered(
      {required this.leading,
      required this.title,
      this.desc,
      this.actions = const []});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          leading,
          const SizedBox(height: 12),
          Text(title,
              style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: MdColors.textPrimary)),
          if (desc != null) ...[
            const SizedBox(height: 6),
            Text(desc!,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    fontSize: 12, color: MdColors.textSecondary)),
          ],
          SizedBox(height: actions.isEmpty ? 10 : 20),
          if (actions.isNotEmpty) _ActionRow(actions, center: true),
        ]),
      );
}

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.all(10),
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
              strokeWidth: 2.2, color: MdColors.accent),
        ),
      );
}

class _Note extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;
  final bool spinner;
  const _Note(
      {required this.icon,
      required this.color,
      required this.text,
      this.spinner = false});

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: color.mdAlpha(0.08),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (spinner)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: SizedBox(
                width: 14,
                height: 14,
                child:
                    CircularProgressIndicator(strokeWidth: 1.8, color: color),
              ),
            )
          else
            Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text,
                style: const TextStyle(
                    fontSize: 12, height: 1.4, color: MdColors.textPrimary)),
          ),
        ]),
      );
}

class _ActionRow extends StatelessWidget {
  final List<Widget> children;
  final bool center;
  const _ActionRow(this.children, {this.center = false});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment:
            center ? MainAxisAlignment.center : MainAxisAlignment.end,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            children[i],
          ],
        ],
      );
}

class _Btn extends StatelessWidget {
  final String label;
  final bool primary;
  final VoidCallback? onTap;
  const _Btn({required this.label, this.onTap, this.primary = false});

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 30,
        child: TextButton(
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            backgroundColor:
                primary ? MdColors.accent : Colors.black.mdAlpha(0.06),
            foregroundColor: primary ? Colors.white : MdColors.textPrimary,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
          ),
          onPressed: onTap,
          child: Text(label, style: const TextStyle(fontSize: 13)),
        ),
      );
}

String _2(int n) => n.toString().padLeft(2, '0');
String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
