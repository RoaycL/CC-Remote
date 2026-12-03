// 「检查更新」: compares the running version with the latest GitHub release
// of the MyDesk fork (not upstream RustDesk's update channel).
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import 'theme.dart';
import 'widgets/popover.dart';

const _kReleasesApi =
    'https://api.github.com/repos/RoaycL/CC-Remote/releases/latest';
const _kReleasesPage = 'https://github.com/RoaycL/CC-Remote/releases';

enum MdUpdateStatus { upToDate, available, failed }

class MdUpdateResult {
  final MdUpdateStatus status;
  final String current;
  final String? latest;
  final String url;
  const MdUpdateResult(this.status, this.current,
      {this.latest, this.url = _kReleasesPage});
}

/// Parses "1.4.2", "v1.4.2", "1.4.2-beta" into comparable ints.
List<int> _parse(String v) {
  final core =
      v.trim().replaceFirst(RegExp(r'^[vV]'), '').split(RegExp(r'[-+]')).first;
  return core.split('.').map((p) => int.tryParse(p) ?? 0).toList();
}

/// > 0 when [a] is newer than [b].
int mdCompareVersions(String a, String b) {
  final x = _parse(a), y = _parse(b);
  for (var i = 0; i < 3; i++) {
    final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
    if (d != 0) return d;
  }
  return 0;
}

Future<MdUpdateResult> mdCheckUpdate() async {
  final current = await bind.mainGetVersion();
  try {
    final res = await http.get(Uri.parse(_kReleasesApi), headers: {
      'Accept': 'application/vnd.github+json',
      'User-Agent': 'MyDesk',
    }).timeout(const Duration(seconds: 10));
    // No release published yet → nothing newer than this build.
    if (res.statusCode == 404) {
      return MdUpdateResult(MdUpdateStatus.upToDate, current);
    }
    if (res.statusCode != 200) {
      return MdUpdateResult(MdUpdateStatus.failed, current);
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final tag = (body['tag_name'] as String?) ?? '';
    final url = (body['html_url'] as String?) ?? _kReleasesPage;
    if (tag.isEmpty) return MdUpdateResult(MdUpdateStatus.failed, current);
    final newer = mdCompareVersions(tag, current) > 0;
    return MdUpdateResult(
        newer ? MdUpdateStatus.available : MdUpdateStatus.upToDate, current,
        latest: tag.replaceFirst(RegExp(r'^[vV]'), ''), url: url);
  } catch (_) {
    return MdUpdateResult(MdUpdateStatus.failed, current);
  }
}

Future<void> showMdCheckUpdate(BuildContext context) {
  final future = mdCheckUpdate();
  return showDialog<void>(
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
            width: 280,
            child: FutureBuilder<MdUpdateResult>(
              future: future,
              builder: (ctx, snap) => AnimatedSize(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                child: snap.hasData
                    ? _UpdateResultView(result: snap.data!)
                    : const _UpdateChecking(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _UpdateChecking extends StatelessWidget {
  const _UpdateChecking();

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.symmetric(vertical: 14),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
                strokeWidth: 2.2, color: MdColors.accent),
          ),
          SizedBox(height: 14),
          Text('正在检查更新…',
              style: TextStyle(fontSize: 13, color: MdColors.textSecondary)),
        ]),
      );
}

class _UpdateResultView extends StatelessWidget {
  final MdUpdateResult result;
  const _UpdateResultView({required this.result});

  @override
  Widget build(BuildContext context) {
    final r = result;
    final (IconData icon, Color color, String title, String desc) =
        switch (r.status) {
      MdUpdateStatus.upToDate => (
          Icons.check_circle_rounded,
          const Color(0xFF34C759),
          '已是最新版本',
          '当前版本 ${r.current}',
        ),
      MdUpdateStatus.available => (
          Icons.arrow_circle_up_rounded,
          MdColors.accent,
          '发现新版本 ${r.latest}',
          '当前版本 ${r.current}，前往下载页获取安装包。',
        ),
      MdUpdateStatus.failed => (
          Icons.error_outline_rounded,
          const Color(0xFFFF9500),
          '检查更新失败',
          '请检查网络连接后重试。',
        ),
    };
    final close = Navigator.of(context).pop;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, size: 44, color: color),
      const SizedBox(height: 12),
      Text(title,
          style: const TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
              color: MdColors.textPrimary)),
      const SizedBox(height: 6),
      Text(desc,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 12, color: MdColors.textSecondary)),
      const SizedBox(height: 20),
      if (r.status == MdUpdateStatus.available)
        Row(children: [
          Expanded(child: _DialogButton(label: '稍后', onTap: close)),
          const SizedBox(width: 10),
          Expanded(
            child: _DialogButton(
              label: '前往下载',
              primary: true,
              onTap: () {
                close();
                unawaited(launchUrl(Uri.parse(r.url),
                    mode: LaunchMode.externalApplication));
              },
            ),
          ),
        ])
      else
        SizedBox(
          width: double.infinity,
          child: _DialogButton(label: '好的', primary: true, onTap: close),
        ),
    ]);
  }
}

class _DialogButton extends StatelessWidget {
  final String label;
  final bool primary;
  final VoidCallback onTap;
  const _DialogButton(
      {required this.label, required this.onTap, this.primary = false});

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 30,
        child: TextButton(
          style: TextButton.styleFrom(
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
