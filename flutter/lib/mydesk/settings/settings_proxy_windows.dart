import 'package:flutter_hbb/common.dart' show showToast, translate;

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';

Future<void> showMdWindowsProxy(
  List<String> socks, {
  required int maxPasswordLength,
  required bool Function() active,
  required Future<String> Function(String proxy, String username,
          String password, bool Function() mayCommit)
      save,
}) async {
  if (!active() || MdSheet.busy) return;
  const ids = ['proxy', 'username', 'password'];
  const labels = ['Server', 'Username', 'Password'];
  var busy = false;
  String? error;
  final shown = await MdSheet.show(
    replaceExisting: false,
    waitForEventOnClose: true,
    build: () => {
      'parent': 'settings',
      'restoreSettingsProxyFocus': true,
      'title': translate('Socks5/Http(s) Proxy'),
      'width': 500,
      'groups': [
        {
          'footer': translate('default_proxy_tip'),
          'rows': [
            for (final (i, id) in ids.indexed)
              {
                't': 'field',
                'id': id,
                'label': translate(labels[i]),
                'value': socks[i],
                'rev': '0',
                if (id == 'password') ...{
                  'secure': true,
                  'maxLength': maxPasswordLength,
                },
              },
          ],
        },
      ],
      'busy': busy,
      if (error != null) 'error': error,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true, 'enabled': !busy},
        {'id': 'save', 'label': tr('保存'), 'primary': true, 'enabled': !busy},
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      bool mayCommit() => !sheet.closed && active();
      if (id != 'save' || !mayCommit()) return;
      final fields = [
        for (final field in ids) mdSheetField(value, field).trim()
      ];
      busy = true;
      error = null;
      sheet.refresh();
      try {
        final result = await save(fields[0], fields[1], fields[2], mayCommit);
        if (result.isEmpty) return sheet.close();
        error = result;
      } catch (_) {
        error = tr('设置保存失败，请重试。');
      } finally {
        busy = false;
        sheet.refresh();
      }
    },
  );
  if (!shown && active()) showToast(tr('失败'));
}
