import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'i18n/i18n.dart';
import 'native/md_sheet.dart';
import 'widgets/md_dialog.dart';

Future<void> openMdAccountCenter({bool register = false}) async {
  try {
    final server = Uri.tryParse((await bind.mainGetApiServer()).trim());
    // Upstream returns its public server when no custom server is configured.
    if (server == null ||
        (server.scheme != 'https' && server.scheme != 'http') ||
        server.host.isEmpty ||
        server.host == 'admin.rustdesk.com') {
      showToast(tr('请先在设置中配置账号 API 服务器'));
      return;
    }
    final base = server.replace(
      userInfo: '',
      path: server.path.endsWith('/') ? server.path : '${server.path}/',
    );
    final url = base
        .resolve('_admin/')
        .replace(fragment: register ? '/register' : null);
    if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
  } catch (_) {
    // The platform error can contain the configured URL.
  }
  showToast(tr('无法打开网页账号中心'));
}

Future<String> fetchMdAccountEmail(String username) async {
  final headers = getHttpHeaders();
  final server = await bind.mainGetApiServer();
  if (server.isEmpty || headers['Authorization'] == 'Bearer ') {
    throw StateError('Account session unavailable');
  }
  final response =
      await http.get(Uri.parse('$server/api/user/info'), headers: headers);
  if (response.statusCode != 200) {
    throw StateError('HTTP ${response.statusCode}');
  }
  final body = jsonDecode(decode_http_response(response));
  if (body is! Map<String, dynamic> || body['name'] != username) {
    throw const FormatException('Invalid account profile');
  }
  if (headers['Authorization'] != getHttpHeaders()['Authorization']) {
    throw StateError('Account session changed');
  }
  return (body['email'] as String?)?.trim() ?? '';
}

/// Sign-out with a native confirmation on macOS (upstream's
/// logOutConfirmDialog is a Flutter dialog).
Future<void> mdConfirmLogOut(BuildContext context) async {
  final ok = await showMdConfirm(context,
      title: translate('logout_tip'), message: '', confirmLabel: tr('退出登录'));
  if (ok) await mdLogOut();
}

/// Logs out; on macOS a native 「正在退出登录…」 sheet replaces the Flutter
/// Waiting dialog while the request runs.
Future<void> mdLogOut({String? apiServer}) async {
  if (!MdSheet.available) {
    return gFFI.userModel.logOut(apiServer: apiServer);
  }
  // Never replace a form the user is working in (e.g. in Settings).
  if (MdSheet.busy) {
    return gFFI.userModel.logOut(apiServer: apiServer, showWaiting: false);
  }
  MdSheet? sheet;
  final showing = MdSheet.show(
    build: () => {
      'title': tr('正在退出登录…'),
      'busy': true,
      'width': 320,
      'buttons': const <Object>[],
    },
    onEvent: (_, __, ___) {},
    onCreate: (s) => sheet = s,
  );
  try {
    await gFFI.userModel.logOut(apiServer: apiServer, showWaiting: false);
  } finally {
    // The sheet has no buttons: make sure it goes (sheetClose can race the
    // sheetShow it follows).
    for (var i = 0; i < 5 && sheet != null && !sheet!.closed; i++) {
      if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 200));
      await sheet!.close();
    }
    unawaited(showing);
  }
}
