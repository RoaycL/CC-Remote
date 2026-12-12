import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show showToast;
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../i18n/i18n.dart';
import '../widgets/md_dialog.dart';

const _repo = 'RoaycL/CC-Remote';
bool _checking = false;

List<int> _version(String value) {
  final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?$').firstMatch(value);
  if (match == null) throw const FormatException('Invalid version');
  return [for (var i = 1; i <= 4; i++) int.parse(match[i] ?? '0')];
}

bool _newer(List<int> a, List<int> b) {
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return false;
}

({String version, Uri page})? latestPreview(List releases, String current,
    {required bool macOS}) {
  final suffix = macOS ? 'aarch64.dmg' : 'x86_64-windows-setup.exe';
  final filename = RegExp(
      r'^CC-Remote-(\d+\.\d+\.\d+)-(\d+)-' + RegExp.escape(suffix) + r'$');
  final tags = RegExp(r'^preview-(?:native-core|mydesk)-\d+$');
  var best = _version(current);
  ({String version, Uri page})? result;
  for (final release in releases.whereType<Map>()) {
    final tag = release['tag_name'];
    final assets = release['assets'];
    if (release['prerelease'] != true ||
        release['draft'] != false ||
        tag is! String ||
        !tags.hasMatch(tag) ||
        assets is! List) continue;
    for (final asset in assets.whereType<Map>()) {
      final name = asset['name'];
      if (name is! String || asset['state'] != 'uploaded') continue;
      final match = filename.firstMatch(name);
      if (match == null) continue;
      final version = '${match[1]}+${match[2]}';
      final candidate = _version(version);
      if (!_newer(candidate, best)) continue;
      best = candidate;
      result = (
        version: version,
        page: Uri.https('github.com', '/$_repo/releases/tag/$tag')
      );
    }
  }
  return result;
}

// Previews are opt-in and never enter the privileged stable installer.
Future<void> showMdCheckPreview(BuildContext context) async {
  if (_checking || !(Platform.isWindows || Platform.isMacOS)) return;
  _checking = true;
  final client = http.Client();
  try {
    showToast(tr('正在检查更新…'));
    final current = await bind.mainGetVersion();
    final response = await client.get(
      Uri.https(
          'api.github.com', '/repos/$_repo/releases', {'per_page': '100'}),
      headers: {'User-Agent': 'CC-Remote'},
    ).timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) throw StateError('Preview check failed');
    final preview = latestPreview(
        jsonDecode(utf8.decode(response.bodyBytes)) as List, current,
        macOS: Platform.isMacOS);
    if (!context.mounted) return;
    if (preview == null) {
      showToast(tr('没有适用于当前系统的更新预览版'));
      return;
    }
    if (await showMdConfirm(context,
        title: tr('检查预览版更新'),
        message: tr(
            '当前版本 {0}，可用预览版 {1}。预览版可能不稳定，需手动下载安装。', [current, preview.version]),
        confirmLabel: tr('前往下载'))) {
      if (!await launchUrl(preview.page,
          mode: LaunchMode.externalApplication)) {
        showToast(tr('无法打开下载页面'));
      }
    }
  } catch (_) {
    if (context.mounted) showToast(tr('无法检查更新，请稍后重试。'));
  } finally {
    client.close();
    _checking = false;
  }
}
