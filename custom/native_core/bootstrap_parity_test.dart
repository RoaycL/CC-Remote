import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/mydesk/i18n/i18n.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('native startup uses the Dart Assist labels', () {
    addTearDown(() => MdI18n.override = null);
    final cases =
        jsonDecode(
              File(
                '../custom/native_core/bootstrap_fixtures.json',
              ).readAsStringSync(),
            )
            as List;
    for (final entry in cases) {
      MdI18n.override = MdLang.values.byName(entry['locale'] as String);
      expect([
        tr('CC远程'),
        tr('开始协助'),
        tr('远程协助'),
        tr('显示主界面'),
        {
          'title': tr('远控伙伴设备'),
          'subtitle': tr('输入对方的设备 ID，连接时再输入对方的验证码'),
          'label': tr('伙伴的设备 ID'),
          'placeholder': tr('请输入设备 ID'),
          'connect': tr('连接'),
        },
      ], entry['dart']);
    }
  });
}
