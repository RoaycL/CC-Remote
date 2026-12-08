import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../common.dart' show showToast, translate;
import '../../models/platform_model.dart';
import '../brand.dart';
import '../i18n/i18n.dart';

/// 截图: the remote screen's picture is saved to the desktop (or Downloads)
/// right away, with a toast instead of the upstream save/copy dialog.
/// Returns false where the upstream dialog should handle it (mobile).
bool mdHandleScreenshot(Map<String, dynamic> evt, UuidValue sessionId) {
  if (!(Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
    return false;
  }
  final error = evt['msg'] as String? ?? '';
  if (error.isNotEmpty) {
    showToast(tr('截图失败：{0}', [translate(error)]));
    return true;
  }
  () async {
    final dir = await _folder();
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}.${two(now.minute)}.${two(now.second)}';
    var path = '${dir.path}${Platform.pathSeparator}'
        '${tr('{0}截图', [mdAppName])} $stamp.png';
    for (var i = 2; File(path).existsSync(); i++) {
      path = '${dir.path}${Platform.pathSeparator}'
          '${tr('{0}截图', [mdAppName])} $stamp ($i).png';
    }
    final res =
        await bind.sessionHandleScreenshot(sessionId: sessionId, action: '0:$path');
    if (res.isNotEmpty) {
      showToast(tr('截图失败：{0}', [translate(res)]));
    } else {
      showToast(tr(dir.path.endsWith('Desktop') ? '截图已保存到桌面' : '截图已保存到「下载」文件夹'));
    }
  }();
  return true;
}

Future<Directory> _folder() async {
  final home = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  if (home != null) {
    // OneDrive moves the Windows desktop when it backs it up.
    for (final candidate in [
      if (Platform.isWindows) '$home\\OneDrive\\Desktop',
      '$home${Platform.pathSeparator}Desktop',
    ]) {
      final dir = Directory(candidate);
      if (dir.existsSync()) return dir;
    }
  }
  return await getDownloadsDirectory() ?? Directory.systemTemp;
}
