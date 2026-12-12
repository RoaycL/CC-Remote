// Update UI: check → in-place download → 「更新并重启」 with changelog.
// All logic lives in updater/update_model.dart (MdUpdateModel); this file is
// presentation only.
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'windows_ui_font.dart';
import 'package:url_launcher/url_launcher.dart';

import 'brand.dart';
import 'native/md_sheet.dart';
import 'native/md_native.dart' show mdNativeAlert, mdNativeAlertsAvailable;
import 'theme.dart';
import 'settings/settings_model.dart';
import 'updater/preview.dart';
import 'updater/update_model.dart';
import 'i18n/i18n.dart';

const _kReleasesPage = 'https://github.com/RoaycL/CC-Remote/releases';
const _kGreen = Color(0xFF33DD36); // UU Functional_Online
const _kOrange = Color(0xFFF57C2C); // UU Functional_Ready

bool _dialogOpen = false;

/// Menu entry 「检查更新」: runs a visible check and shows the dialog.
Future<void> showMdCheckUpdate(BuildContext context) async {
  final m = MdUpdateModel.instance;
  if ((Platform.isWindows || Platform.isMacOS) &&
      MdSettings.instance.checkPreview &&
      m.phase != MdUpdatePhase.downloading &&
      m.phase != MdUpdatePhase.installing) {
    if (_dialogOpen) return;
    _dialogOpen = true;
    try {
      if (await offerPreview(context, m)) return;
    } finally {
      _dialogOpen = false;
    }
    if (context.mounted) return showMdUpdateDialog(context);
    return;
  }
  // UU macOS: the check runs quietly; 「已是最新版本」 is a small alert
  // (HomeUpdate.Manual.Latest) and a new version opens the update dialog.
  if ((Platform.isMacOS || Platform.isWindows) &&
      mdNativeAlertsAvailable &&
      !mdUpdatePending &&
      m.phase != MdUpdatePhase.installing) {
    if (_dialogOpen) return;
    _dialogOpen = true;
    try {
      await m.check();
    } finally {
      _dialogOpen = false;
    }
    if (!context.mounted) return;
    if (m.phase == MdUpdatePhase.upToDate) {
      await mdNativeAlert(
        title: tr('检查更新'),
        message: tr('当前已是最新版本'),
        buttons: [tr('知道了')],
        style: 'notice',
      );
      return;
    }
    return showMdUpdateDialog(context);
  }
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
  // Never replace a form the user is working in (the automatic 「新版本已
  // 准备好」 prompt); the menu's red dot still points at the update.
  if (MdSheet.available && MdSheet.busy) return;
  _dialogOpen = true;
  try {
    // macOS: every state is a native sheet; the new-version one uses UU's
    // own layout (MdUpdateSheetView: art, changelog, 118×36 buttons).
    if (await _showNative()) return;
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.mdAlpha(0.22),
      barrierDismissible:
          MdUpdateModel.instance.phase != MdUpdatePhase.installing,
      builder: (_) => const _UpdateDialog(),
    );
  } finally {
    _dialogOpen = false;
  }
}

// ------------------------------------------------------------------ native
//
// The generic native sheet can still render release notes and download text.

String _plain(String s) => s
    .replaceAll('**', '')
    .replaceAll('`', '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

List<Map<String, Object?>> _notesRows(String? notes) {
  final rows = <Map<String, Object?>>[];
  String? title;
  final lines = <String>[];
  void flush() {
    if (title == null && lines.isEmpty) return;
    rows.add({
      'title': title ?? tr('更新内容'),
      if (lines.isNotEmpty) 'desc': lines.join('\n'),
    });
    title = null;
    lines.clear();
  }

  for (final raw in (notes ?? '').split('\n')) {
    final line = raw.trimRight();
    if (line.trim().isEmpty) continue;
    final h = RegExp(r'^#{1,6}\s+(.*)$').firstMatch(line.trim());
    if (h != null) {
      flush();
      title = _plain(h.group(1)!);
      continue;
    }
    final b = RegExp(r'^(\s*)[-*•]\s+(.*)$').firstMatch(line);
    lines.add(b != null
        ? '${'  ' * (b.group(1)!.length ~/ 2)}· ${_plain(b.group(2)!)}'
        : _plain(line));
  }
  flush();
  if (rows.isEmpty) {
    rows.add({'title': tr('更新内容'), 'desc': tr('本次更新包含问题修复和体验改进。')});
  }
  return rows;
}

Map<String, Object?> _nativeState(MdUpdateModel m) {
  final version = 'V${m.latestVersion ?? ''}';
  Map<String, Object?> button(String id, String label,
          {bool primary = false, bool cancel = false}) =>
      {'id': id, 'label': label, 'primary': primary, 'cancel': cancel};
  Map<String, Object?> status(Map<String, Object?> state) => {
        ...state,
        if (Platform.isWindows)
          'update': {
            'title': state['title'],
            'subtitle': state['message'],
            if (state['busy'] == true) 'spinner': true,
          },
      };
  switch (m.phase) {
    case MdUpdatePhase.idle:
    case MdUpdatePhase.checking:
      return status({
        'title': tr('正在检查更新…'),
        'busy': true,
        'width': 380,
        'message': '$mdAppName ${m.currentVersion}',
        'buttons': [button('close', tr('关闭'), cancel: true)],
      });
    case MdUpdatePhase.upToDate:
      return status({
        'title': tr('已是最新版本'),
        'width': 380,
        'message': '$mdAppName ${m.currentVersion}',
        'buttons': [button('close', tr('好的'), primary: true)],
      });
    case MdUpdatePhase.failed:
      return status({
        'title': tr('更新失败'),
        'width': 380,
        'message': m.error ?? tr('请检查网络连接后重试。'),
        'buttons': [
          button('close', tr('关闭'), cancel: true),
          if (m.offerManualDownload) button('page', tr('前往下载')),
          button('retry', tr('重试'), primary: true),
        ],
      });
    case MdUpdatePhase.available:
    case MdUpdatePhase.downloading:
    case MdUpdatePhase.ready:
    case MdUpdatePhase.installing:
      final ready =
          m.phase == MdUpdatePhase.ready || m.phase == MdUpdatePhase.installing;
      if (Platform.isMacOS || Platform.isWindows) {
        return _uuState(m, ready, version, button);
      }
      final total = m.totalBytes;
      final done = m.downloadedBytes;
      final pct = m.progress;
      final message = [
        ready
            ? tr('{0} 已下载完成，重启即可完成更新', [version])
            : tr('请更新到新版本 {0}', [version]),
        if (m.phase == MdUpdatePhase.downloading)
          [
            total != null && done != null
                ? tr('正在下载 {0} / {1}', [_mb(done), _mb(total)])
                : tr('正在下载…'),
            if (pct != null) '${(pct * 100).clamp(0, 100).floor()}%',
          ].join('  '),
        if (m.phase == MdUpdatePhase.installing) tr('正在安装更新，完成后会自动重启…'),
      ].join('\n');
      final String? warning = m.phase == MdUpdatePhase.ready
          ? [
              if (m.error != null) m.error!,
              if (m.hasActiveSessions) tr('当前有远程会话，更新时连接会短暂中断'),
            ].join('\n')
          : null;
      return {
        'title': ready ? tr('新版本已准备好！') : tr('有新版本发布！'),
        'busy': m.phase == MdUpdatePhase.downloading ||
            m.phase == MdUpdatePhase.installing,
        'width': 460,
        'maxHeight': 260,
        'message': message,
        if (Platform.isWindows)
          'update': _uuState(m, ready, version, button)['update'],
        'groups': [
          {'rows': _notesRows(m.notes)},
        ],
        if (warning != null && warning.isNotEmpty) 'error': warning,
        'buttons': switch (m.phase) {
          MdUpdatePhase.available => [
              button('close', tr('稍后再说'), cancel: true),
              m.canInstallInPlace
                  ? button('download', tr('立即更新'), primary: true)
                  : button('page', tr('前往下载'), primary: true),
            ],
          MdUpdatePhase.downloading => [
              {'id': 'cancelDownload', 'label': tr('取消下载'), 'leading': true},
              button('close', tr('后台下载'), primary: true, cancel: true),
            ],
          MdUpdatePhase.ready => [
              button('close', tr('稍后再说'), cancel: true),
              // Only a click on the warned sheet consents to dropping the
              // sessions; otherwise the model re-checks and warns first.
              button(
                  m.hasActiveSessions ? 'installWarned' : 'install', tr('重启更新'),
                  primary: true),
            ],
          _ => const <Map<String, Object?>>[],
        },
      };
  }
}

/// Release notes as lines for MdUpdateSheetView: k = h (heading), b (bullet,
/// i = indent level), p (paragraph) or gap; **bold** / `code` stay inline.
List<Map<String, Object?>> _notesLines(String? notes) {
  final lines = <Map<String, Object?>>[];
  for (final raw in (notes ?? '').trim().split('\n')) {
    final line = raw.trimRight();
    if (line.trim().isEmpty) {
      if (lines.isNotEmpty && lines.last['k'] != 'gap') lines.add({'k': 'gap'});
      continue;
    }
    final h = RegExp(r'^#{1,6}\s+(.*)$').firstMatch(line.trim());
    if (h != null) {
      lines.add({'k': 'h', 't': h.group(1)!});
      continue;
    }
    final b = RegExp(r'^(\s*)[-*•]\s+(.*)$').firstMatch(line);
    if (b != null) {
      lines.add({'k': 'b', 't': b.group(2)!, 'i': b.group(1)!.length ~/ 2});
      continue;
    }
    lines.add({'k': 'p', 't': line.trim()});
  }
  if (lines.isNotEmpty && lines.last['k'] == 'gap') lines.removeLast();
  if (lines.isEmpty) lines.add({'k': 'p', 't': tr('本次更新包含问题修复和体验改进。')});
  return lines;
}

/// macOS new-version sheet in UU's layout (see md_shell.swift MdFormSheet).
Map<String, Object?> _uuState(
    MdUpdateModel m,
    bool ready,
    String version,
    Map<String, Object?> Function(String, String, {bool primary, bool cancel})
        button) {
  final downloading = m.phase == MdUpdatePhase.downloading;
  final total = m.totalBytes;
  final done = m.downloadedBytes;
  String? note;
  String? tone;
  var spinner = false;
  if (m.phase == MdUpdatePhase.installing) {
    note = tr('正在安装更新，完成后会自动重启…');
    spinner = true;
  } else if (m.phase == MdUpdatePhase.ready ||
      (downloading && m.hasActiveSessions)) {
    final parts = [
      if (m.error != null) m.error!,
      if (m.hasActiveSessions) tr('当前有远程会话，更新时连接会短暂中断'),
    ];
    if (parts.isNotEmpty) {
      note = parts.join('  ');
      tone = 'warn';
    }
  }
  return {
    'update': {
      'title': ready ? tr('新版本已准备好！') : tr('有新版本发布！'),
      'subtitle': ready
          ? tr('{0} 已下载完成，重启即可完成更新', [version])
          : tr('请更新到新版本 {0}', [version]),
      'versionPath': '${m.currentVersion} → ${m.latestVersion ?? ''}',
      'notesTitle': tr('更新内容'),
      'notes': [
        for (final line in _notesLines(m.notes))
          if (Platform.isWindows && line['t'] is String)
            {...line, 't': _plain(line['t'] as String)}
          else
            line,
      ],
      if (downloading) ...{
        'progress': m.progress,
        'progressText': total != null && done != null
            ? tr('正在下载 {0} / {1}', [_mb(done), _mb(total)])
            : tr('正在下载…'),
      },
      if (note != null) 'note': note,
      if (tone != null) 'noteTone': tone,
      if (spinner) 'spinner': true,
    },
    'buttons': switch (m.phase) {
      MdUpdatePhase.available => [
          button('close', tr('稍后再说'), cancel: true),
          m.canInstallInPlace
              ? button('download', tr('立即更新'), primary: true)
              : button('page', tr('前往下载'), primary: true),
        ],
      MdUpdatePhase.downloading => [
          button('cancelDownload', tr('取消下载')),
          button('close', tr('后台下载'), primary: true, cancel: true),
        ],
      MdUpdatePhase.ready => [
          button('close', tr('稍后再说'), cancel: true),
          button(m.hasActiveSessions ? 'installWarned' : 'install', tr('重启更新'),
              primary: true),
        ],
      _ => const <Map<String, Object?>>[],
    },
  };
}

/// True when the native sheet was shown (and has closed).
Future<bool> _showNative() async {
  if (!MdSheet.available) return false;
  final m = MdUpdateModel.instance;
  return MdSheet.show(
    listen: [m],
    build: () => _nativeState(m),
    onEvent: (sheet, id, value) async {
      switch (id) {
        case 'close':
          if (m.phase == MdUpdatePhase.installing) return;
          return sheet.close();
        case 'retry':
          unawaited(m.latestVersion == null ? m.check() : m.download());
        case 'download':
          unawaited(m.download());
        case 'cancelDownload':
          m.cancelDownload();
        case 'page':
          await sheet.close();
          unawaited(launchUrl(Uri.parse(_kReleasesPage),
              mode: LaunchMode.externalApplication));
        case 'install':
        case 'installWarned':
          unawaited(m.installAndRestart(
              confirmActiveSessions: id == 'installWarned'));
      }
    },
  );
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
                    color: Color(0xFFE63E2A), shape: BoxShape.circle),
              )
            : const SizedBox.shrink(),
      );
}

// ------------------------------------------------------------------ dialog
//
// Matches UU's update dialog: 640 wide, white card (radius 14) whose top fades
// from pale blue to lavender, rocket + title at the top left, release notes in
// a grey panel, then a divider and small grey buttons at the bottom right.

final double _kDialogWidth = _win ? 682.0 : 640.0;
final double _kDialogHeight = _win ? 522.0 : 480.0;
const _kSide = 40.0;
const _kText = MdColors.textPrimary;
const _kNote = Color(0xFF4E5969);

/// Other platforms retain the legacy dialog: square-ish card with a border,
/// big centred buttons and a one-step 「下载并重启更新」.
final bool _win = !Platform.isMacOS && !Platform.isWindows;

class _UpdateDialog extends StatelessWidget {
  const _UpdateDialog();

  @override
  Widget build(BuildContext context) {
    final m = MdUpdateModel.instance;
    return Center(
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          width: _kDialogWidth,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: Colors.white,
            // UU Windows dialogs: radius 7, 1 px rgba(117,117,117,.45) border.
            borderRadius: BorderRadius.circular(_win ? 7 : 14),
            border: _win ? Border.all(color: const Color(0x73757575)) : null,
            boxShadow: [
              BoxShadow(
                color: Colors.black.mdAlpha(0.18),
                blurRadius: 32,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: Stack(
            children: [
              const Positioned.fill(child: _HeaderWash()),
              AnimatedBuilder(
                animation: m,
                builder: (context, _) => AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: _body(context, m),
                ),
              ),
            ],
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
        return _Frame(
          art: const _RocketArt(),
          title: tr('正在检查更新…'),
          subtitle: '$mdAppName ${m.currentVersion}',
          footer: const [
            Padding(padding: EdgeInsets.only(right: 4), child: _Spinner()),
          ],
        );
      case MdUpdatePhase.upToDate:
        return _Frame(
          art: const _StatusArt(
              icon: Icons.check_circle_rounded, color: _kGreen),
          title: tr('已是最新版本'),
          subtitle: '$mdAppName ${m.currentVersion}',
          footer: [_Btn(label: tr('好的'), primary: true, onTap: close)],
        );
      case MdUpdatePhase.failed:
        return _Frame(
          art: const _StatusArt(icon: Icons.error_rounded, color: _kOrange),
          title: tr('更新失败'),
          subtitle: m.error ?? tr('请检查网络连接后重试。'),
          footer: [
            _Btn(label: tr('关闭'), onTap: close),
            if (m.offerManualDownload)
              _Btn(
                  label: tr('前往下载'),
                  onTap: () {
                    close();
                    unawaited(launchUrl(Uri.parse(_kReleasesPage),
                        mode: LaunchMode.externalApplication));
                  }),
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
        // Both platforms: once 立即更新 is pressed the dialog becomes the
        // updater view (progress bar, then install and restart).
        if (Platform.isWindows ||
            (!_win &&
                m.phase != MdUpdatePhase.downloading &&
                m.phase != MdUpdatePhase.installing)) {
          return _NewVersion(m: m, onClose: close);
        }
        return m.phase == MdUpdatePhase.downloading ||
                m.phase == MdUpdatePhase.installing
            ? _WinUpdating(m: m, onClose: close)
            : _WinNewVersion(m: m, onClose: close);
    }
  }
}

/// Pale blue → lavender wash behind the header, fading to white.
class _HeaderWash extends StatelessWidget {
  const _HeaderWash();

  @override
  Widget build(BuildContext context) => const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0, 0.36],
            colors: [Color(0x00FFFFFF), Colors.white],
          ),
        ),
        position: DecorationPosition.foreground,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: [Color(0xFFDDEFFF), Color(0xFFEEF3FF), Color(0xFFEEE6FF)],
            ),
          ),
        ),
      );
}

/// Header (art + title + subtitle), optional middle, divider, footer buttons.
class _Frame extends StatelessWidget {
  final Widget art;
  final String title;
  final String subtitle;
  final Widget? middle;
  final Widget? footerNote;
  final List<Widget> footer;
  final bool fixedHeight;
  const _Frame({
    required this.art,
    required this.title,
    required this.subtitle,
    this.middle,
    this.footerNote,
    this.footer = const [],
    this.fixedHeight = false,
  });

  @override
  Widget build(BuildContext context) {
    final column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(48, 44, _kSide, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(width: 80, height: 100, child: Center(child: art)),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: TextStyle(
                            fontSize: _win ? 20 : 18,
                            height: 1.3,
                            fontWeight:
                                _win ? FontWeight.w500 : FontWeight.w600,
                            color: _kText)),
                    const SizedBox(height: 7),
                    Text(subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 13.5, height: 1.35, color: _kNote)),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (middle != null)
          fixedHeight
              ? Expanded(
                  child: Padding(
                    padding:
                        EdgeInsets.fromLTRB(_kSide, 20, _kSide, _win ? 48 : 36),
                    child: middle,
                  ),
                )
              : Padding(
                  padding:
                      EdgeInsets.fromLTRB(_kSide, 20, _kSide, _win ? 48 : 36),
                  child: middle,
                )
        else
          const SizedBox(height: 32),
        if (_win)
          Padding(
            padding: const EdgeInsets.only(bottom: 44),
            child: Column(children: [
              if (footerNote != null)
                Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: footerNote!),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < footer.length; i++) ...[
                    if (i > 0) const SizedBox(width: 24),
                    footer[i],
                  ],
                ],
              ),
            ]),
          )
        else ...[
          const Divider(height: 1, thickness: 1, color: Color(0xFFEDEEF0)),
          SizedBox(
            height: 64,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  if (footerNote != null)
                    Expanded(child: footerNote!)
                  else
                    const Spacer(),
                  for (var i = 0; i < footer.length; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    footer[i],
                  ],
                ],
              ),
            ),
          ),
        ],
      ],
    );
    return fixedHeight
        ? SizedBox(height: _kDialogHeight, child: column)
        : column;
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
    final version = 'V${m.latestVersion ?? ''}';
    return _Frame(
      art: const _RocketArt(),
      title: ready ? tr('新版本已准备好！') : tr('有新版本发布！'),
      subtitle: ready
          ? tr('{0} 已下载完成，重启即可完成更新', [version])
          : tr('请更新到新版本 {0}', [version]),
      fixedHeight: true,
      middle: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: _Changelog(notes: m.notes)),
          if (m.phase == MdUpdatePhase.downloading) _progress(),
        ],
      ),
      footerNote: _footerNote(),
      footer: _actions(),
    );
  }

  Widget _progress() {
    final total = m.totalBytes;
    final done = m.downloadedBytes;
    final label = total != null && done != null
        ? tr('正在下载 {0} / {1}', [_mb(done), _mb(total)])
        : tr('正在下载…');
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Row(children: [
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: m.progress,
              minHeight: 5,
              color: MdColors.accent,
              backgroundColor: const Color(0xFFEDEEF0),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Text(label,
            style: const TextStyle(
                fontSize: 12,
                color: _kNote,
                fontFeatures: [FontFeature.tabularFigures()])),
      ]),
    );
  }

  Widget? _footerNote() {
    String? text;
    Color color = _kNote;
    var spinner = false;
    switch (m.phase) {
      case MdUpdatePhase.ready:
        if (m.hasActiveSessions) {
          text = tr('当前有远程会话，更新时连接会短暂中断');
          color = _kOrange;
        }
      case MdUpdatePhase.installing:
        text = tr('正在安装更新，完成后会自动重启…');
        spinner = true;
      default:
        break;
    }
    if (text == null) return null;
    return Row(children: [
      if (spinner) ...[
        const SizedBox(
          width: 13,
          height: 13,
          child: CircularProgressIndicator(
              strokeWidth: 1.8, color: MdColors.accent),
        ),
        const SizedBox(width: 8),
      ],
      Flexible(
        child: Text(text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: color)),
      ),
    ]);
  }

  List<Widget> _actions() {
    switch (m.phase) {
      case MdUpdatePhase.available:
        if (!m.canInstallInPlace) {
          return [
            _Btn(label: tr('稍后再说'), onTap: onClose),
            _Btn(
              label: tr('前往下载'),
              onTap: () {
                onClose();
                unawaited(launchUrl(Uri.parse(_kReleasesPage),
                    mode: LaunchMode.externalApplication));
              },
            ),
          ];
        }
        return [
          _Btn(label: tr('稍后再说'), onTap: onClose),
          _Btn(
              label: tr('立即更新'),
              onTap: () => unawaited(Platform.isWindows
                  ? m.download()
                  : _downloadAndInstall(m))),
        ];
      case MdUpdatePhase.downloading:
        return [
          _Btn(label: tr('取消下载'), onTap: m.cancelDownload),
          _Btn(label: tr('后台下载'), onTap: onClose),
        ];
      case MdUpdatePhase.ready:
        return [
          _Btn(label: tr('稍后再说'), onTap: onClose),
          _Btn(
              label: tr('重启更新'),
              onTap: () => unawaited(m.installAndRestart(
                  confirmActiveSessions: m.hasActiveSessions))),
        ];
      default:
        return const [];
    }
  }
}

// ------------------------------------------------------------ art

/// Blue rocket with a soft flame, drawn in code (no bitmap asset).
class _RocketArt extends StatelessWidget {
  const _RocketArt();

  @override
  Widget build(BuildContext context) =>
      const CustomPaint(size: Size(80, 100), painter: _RocketPainter());
}

class _RocketPainter extends CustomPainter {
  const _RocketPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    // Flame: a fading glow under the rocket.
    final flame = Rect.fromCenter(
        center: Offset(cx, size.height * 0.80), width: 18, height: 34);
    canvas.drawOval(
      flame,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xCC8FC3FF), Color(0x00FFFFFF)],
        ).createShader(flame),
    );

    // Fins.
    final finPaint = Paint()..color = const Color(0xFF3A7BFC);
    for (final s in [-1.0, 1.0]) {
      final fin = Path()
        ..moveTo(cx + s * 8, size.height * 0.42)
        ..quadraticBezierTo(
            cx + s * 22, size.height * 0.52, cx + s * 20, size.height * 0.70)
        ..lineTo(cx + s * 9, size.height * 0.62)
        ..close();
      canvas.drawPath(fin, finPaint);
    }

    // Body.
    final body = Path()
      ..moveTo(cx, size.height * 0.04)
      ..cubicTo(cx + 17, size.height * 0.16, cx + 15, size.height * 0.48,
          cx + 10, size.height * 0.66)
      ..lineTo(cx - 10, size.height * 0.66)
      ..cubicTo(cx - 15, size.height * 0.48, cx - 17, size.height * 0.16, cx,
          size.height * 0.04)
      ..close();
    final bodyRect = body.getBounds();
    canvas.drawPath(
      body,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [Color(0xFF7DB8FF), Color(0xFF3B86F7), Color(0xFF2367E6)],
          stops: [0, 0.45, 1],
        ).createShader(bodyRect),
    );

    // Centre fin / nozzle stripe.
    canvas.drawRRect(
      RRect.fromRectAndRadius(
          Rect.fromCenter(
              center: Offset(cx, size.height * 0.64), width: 3.2, height: 16),
          const Radius.circular(2)),
      Paint()..color = const Color(0xFF1F5FD6),
    );

    // Window.
    final window = Offset(cx, size.height * 0.30);
    canvas.drawCircle(window, 6.6, Paint()..color = Colors.white);
    canvas.drawCircle(window, 4.0, Paint()..color = const Color(0xFF3A7BFC));
    canvas.drawCircle(
        window.translate(-1.2, -1.2), 1.2, Paint()..color = Colors.white70);

    // Sparkles.
    final spark = Paint()..color = const Color(0xFF9CC7FF);
    _star(canvas, Offset(cx - 25, size.height * 0.36), 3.2, spark);
    _star(canvas, Offset(cx + 25, size.height * 0.27), 2.6, spark);
  }

  void _star(Canvas canvas, Offset c, double r, Paint p) {
    final path = Path()
      ..moveTo(c.dx, c.dy - r)
      ..quadraticBezierTo(c.dx, c.dy, c.dx + r, c.dy)
      ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy + r)
      ..quadraticBezierTo(c.dx, c.dy, c.dx - r, c.dy)
      ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy - r)
      ..close();
    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _StatusArt extends StatelessWidget {
  final IconData icon;
  final Color color;
  const _StatusArt({required this.icon, required this.color});

  @override
  Widget build(BuildContext context) => Container(
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: color.mdAlpha(0.12),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, size: 34, color: color),
      );
}

// ------------------------------------------------------------ changelog

/// Release notes in UU's grey panel. Supports what our CHANGELOG uses:
/// `#` headings, `-`/`*` bullets (shown as "- " like UU), `**bold**`, `code`.
class _Changelog extends StatelessWidget {
  final String? notes;
  const _Changelog({this.notes});

  static final _body = TextStyle(
      fontSize: 13,
      height: 1.65,
      color: _win ? const Color(0xFF9AA0AA) : _kNote);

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
        children.add(_rich(h.group(1)!,
            _body.copyWith(fontWeight: FontWeight.w600, color: _kText)));
        continue;
      }
      final b = RegExp(r'^(\s*)[-*•]\s+(.*)$').firstMatch(line);
      if (b != null) {
        children.add(Padding(
          padding: EdgeInsets.only(left: (b.group(1)!.length ~/ 2) * 14.0),
          child: _rich('- ${b.group(2)!}', _body),
        ));
        continue;
      }
      children.add(_rich(line.trim(), _body));
    }
    if (children.isEmpty) {
      children.add(Text(tr('本次更新包含问题修复和体验改进。'), style: _body));
    }
    return Container(
      decoration: BoxDecoration(
        // UU macOS color-home-update-confirm-log-bg: #C1CEE8 at 10%.
        color: _win ? const Color(0xFFF4F6FB) : const Color(0x1AC1CEE8),
        borderRadius: BorderRadius.circular(8),
      ),
      child: SingleChildScrollView(
        padding: _win
            ? const EdgeInsets.fromLTRB(10, 8, 10, 8)
            : const EdgeInsets.fromLTRB(22, 16, 22, 16),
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
              style: const TextStyle(fontWeight: FontWeight.w600))
          : TextSpan(
              text: mm.group(2),
              style: TextStyle(
                  fontFamily: mdWindowsUiFontFamily ?? 'monospace',
                  backgroundColor: Colors.black.mdAlpha(0.05))));
      i = mm.end;
    }
    if (i < text.length) spans.add(TextSpan(text: text.substring(i)));
    return Text.rich(TextSpan(style: base, children: spans));
  }
}

// ------------------------------------------------------------ pieces

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) => const SizedBox(
        width: 18,
        height: 18,
        child:
            CircularProgressIndicator(strokeWidth: 2, color: MdColors.accent),
      );
}

/// Footer button. macOS: UU's small grey button (72×24, radius 4), all equal.
/// Windows/Linux: UU's 200×40 buttons, blue filled for [primary], light blue
/// otherwise.
class _Btn extends StatefulWidget {
  final String label;
  final bool primary;
  final VoidCallback? onTap;
  const _Btn({required this.label, this.onTap, this.primary = false});

  @override
  State<_Btn> createState() => _BtnState();
}

class _BtnState extends State<_Btn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final Color bg;
    final Color fg;
    // UU palette: Brand1 #3A7BFC, darkBrand #275BD6 (hover), disableBrand
    // #8CB8FF; secondary lightBrand #DEEAFF / hoverBrand #B5D3FF (Windows),
    // Black 6% / 10% (macOS).
    if (widget.primary) {
      bg = !enabled
          ? const Color(0xFF8CB8FF)
          : _hover
              ? const Color(0xFF275BD6)
              : const Color(0xFF3A7BFC);
      fg = Colors.white;
    } else if (!_win) {
      bg =
          _hover && enabled ? const Color(0x1A000000) : const Color(0x0F000000);
      fg = enabled ? _kText : MdColors.textTertiary;
    } else {
      bg =
          _hover && enabled ? const Color(0xFFB5D3FF) : const Color(0xFFDEEAFF);
      fg = enabled ? const Color(0xFF3A7BFC) : const Color(0xFF8CB8FF);
    }
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          // UU macOS update alert buttons are 118×36.
          width: _win ? 200 : null,
          height: _win ? 40 : 36,
          constraints: _win ? null : const BoxConstraints(minWidth: 118),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, color: fg)),
        ),
      ),
    );
  }
}

/// Download, then install straight away unless someone is connected — in
/// that case stop at 「ready」 so the user sees the warning first.
Future<void> _downloadAndInstall(MdUpdateModel m) async {
  await m.download();
  if (m.phase == MdUpdatePhase.ready && !m.hasActiveSessions) {
    await m.installAndRestart();
  }
}

/// Windows/Linux new-version dialog: one-step 「下载并重启更新」.
class _WinNewVersion extends StatelessWidget {
  final MdUpdateModel m;
  final VoidCallback onClose;
  const _WinNewVersion({required this.m, required this.onClose});

  @override
  Widget build(BuildContext context) {
    final ready =
        m.phase == MdUpdatePhase.ready || m.phase == MdUpdatePhase.installing;
    return _Frame(
      art: const _RocketArt(),
      title: ready ? tr('新版本已准备好') : tr('有新的版本发布'),
      subtitle: tr('请更新到新版本 {0}', [m.latestVersion ?? '']),
      fixedHeight: true,
      middle: _Changelog(notes: m.notes),
      footerNote: m.phase == MdUpdatePhase.ready && m.hasActiveSessions
          ? Text(tr('当前有远程会话，更新时连接会短暂中断'),
              style: const TextStyle(fontSize: 12, color: _kOrange))
          : null,
      footer: _actions(),
    );
  }

  List<Widget> _actions() {
    switch (m.phase) {
      case MdUpdatePhase.available:
        if (!m.canInstallInPlace) {
          return [
            _Btn(
              label: tr('前往下载'),
              primary: true,
              onTap: () {
                onClose();
                unawaited(launchUrl(Uri.parse(_kReleasesPage),
                    mode: LaunchMode.externalApplication));
              },
            ),
            _Btn(label: tr('稍后再说'), onTap: onClose),
          ];
        }
        return [
          _Btn(
              label: tr('下载并重启更新'),
              primary: true,
              onTap: () => unawaited(_downloadAndInstall(m))),
          _Btn(label: tr('稍后再说'), onTap: onClose),
        ];
      case MdUpdatePhase.downloading:
        return [
          _WinProgress(m: m),
          _Btn(label: tr('后台下载'), onTap: onClose),
        ];
      case MdUpdatePhase.ready:
        return [
          _Btn(
              label: tr('立即重启更新'),
              primary: true,
              onTap: () => unawaited(m.installAndRestart(
                  confirmActiveSessions: m.hasActiveSessions))),
          _Btn(label: tr('稍后再说'), onTap: onClose),
        ];
      case MdUpdatePhase.installing:
        return [
          _Btn(label: tr('正在安装…'), primary: true),
          _Btn(label: tr('稍后再说')),
        ];
      default:
        return const [];
    }
  }
}

/// Takes the primary button's 200×40 slot while downloading.
class _WinProgress extends StatelessWidget {
  final MdUpdateModel m;
  const _WinProgress({required this.m});

  @override
  Widget build(BuildContext context) {
    final p = m.progress;
    return SizedBox(
      width: 200,
      height: 40,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: p,
              minHeight: 6,
              color: const Color(0xFF3A7BFC),
              backgroundColor: const Color(0xFFE2ECFF),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            p == null
                ? tr('正在下载…')
                : tr('正在下载 {0}%', [(p * 100).clamp(0, 100).round()]),
            textAlign: TextAlign.center,
            style: const TextStyle(
                fontSize: 12,
                color: _kNote,
                fontFeatures: [FontFeature.tabularFigures()]),
          ),
        ],
      ),
    );
  }
}

/// Windows/Linux: once 「下载并重启更新」 is pressed the dialog turns into UU's
/// updater view — logo, 「正在更新到新版本」, a thin progress bar with status
/// and percentage, and the release notes underneath.
class _WinUpdating extends StatelessWidget {
  final MdUpdateModel m;
  final VoidCallback onClose;
  const _WinUpdating({required this.m, required this.onClose});

  @override
  Widget build(BuildContext context) {
    final installing = m.phase == MdUpdatePhase.installing;
    final p = installing ? 1.0 : m.progress;
    final status = installing
        ? tr('正在安装 {0} ...', [mdAppName])
        : tr('正在下载 {0} ...', [mdAppName]);
    return SizedBox(
      height: _kDialogHeight,
      child: Stack(
        children: [
          Positioned(
            top: 10,
            right: 12,
            child: Row(children: [
              if (_win) ...[
                _WinChrome(
                    icon: Icons.remove_rounded,
                    tooltip: tr('后台下载'),
                    onTap: installing ? null : onClose),
                const SizedBox(width: 4),
              ],
              _WinChrome(
                  icon: Icons.close_rounded,
                  tooltip: tr('后台下载'),
                  onTap: installing ? null : onClose),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(_kSide, 0, _kSide, 40),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 92),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(9),
                      child:
                          Image.asset('assets/icon.png', width: 42, height: 42),
                    ),
                    const SizedBox(width: 10),
                    Text(mdAppName,
                        style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w700,
                            color: _kText)),
                  ],
                ),
                const SizedBox(height: 56),
                Text(
                  tr('正在更新到新版本 {0}', [m.latestVersion ?? '']),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 14, color: _kNote),
                ),
                const SizedBox(height: 50),
                LinearProgressIndicator(
                  value: p,
                  minHeight: 4,
                  color: const Color(0xFF3A7BFC),
                  backgroundColor: const Color(0xFFD9DBDF),
                ),
                const SizedBox(height: 14),
                Row(children: [
                  Expanded(
                    child: Text(status,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13, color: _kNote)),
                  ),
                  if (p != null)
                    Text('${(p * 100).clamp(0, 100).round()}%',
                        style: const TextStyle(
                            fontSize: 13,
                            color: _kNote,
                            fontFeatures: [FontFeature.tabularFigures()])),
                ]),
                const SizedBox(height: 14),
                Expanded(child: _Changelog(notes: m.notes)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WinChrome extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  const _WinChrome({required this.icon, required this.tooltip, this.onTap});

  @override
  State<_WinChrome> createState() => _WinChromeState();
}

class _WinChromeState extends State<_WinChrome> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: _hover && enabled
                  ? Colors.black.mdAlpha(0.06)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Icon(widget.icon,
                size: 18,
                color: enabled
                    ? const Color(0xFF8A9099)
                    : const Color(0xFFC9CDD3)),
          ),
        ),
      ),
    );
  }
}

String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
