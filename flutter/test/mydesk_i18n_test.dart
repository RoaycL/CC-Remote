import 'dart:io';

import 'package:flutter_hbb/mydesk/i18n/en.dart';
import 'package:flutter_hbb/mydesk/i18n/i18n.dart';
import 'package:flutter_hbb/mydesk/i18n/zh_tw.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every tr('…') source string under lib/mydesk must have an English entry,
/// and placeholders must survive translation.
void main() {
  final call = RegExp(r"tr\(\s*'((?:[^'\\\n]|\\.)*)'");
  final placeholder = RegExp(r'\{\d+\}');

  String unescape(String s) =>
      s.replaceAll(r"\'", "'").replaceAll(r'\n', '\n').replaceAll(r'\\', r'\');

  Set<String> sourceKeys() {
    final keys = <String>{};
    for (final f in Directory('lib/mydesk').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      if (f.path.contains('/i18n/')) continue;
      for (final m in call.allMatches(f.readAsStringSync())) {
        keys.add(unescape(m.group(1)!));
      }
    }
    return keys;
  }

  test('every source string has an English translation', () {
    final missing = sourceKeys().where((k) => !mdEn.containsKey(k)).toList();
    expect(missing, isEmpty);
  });

  test('placeholders are preserved', () {
    for (final table in [mdEn, mdZhTW]) {
      table.forEach((k, v) {
        final a = placeholder.allMatches(k).map((m) => m[0]).toList()..sort();
        final b = placeholder.allMatches(v).map((m) => m[0]).toList()..sort();
        expect(b, a, reason: k);
      });
    }
  });

  test('language resolution', () {
    expect(MdI18n.resolve('zh-cn', 'en_US'), MdLang.zhCN);
    expect(MdI18n.resolve('zh-tw', 'en_US'), MdLang.zhTW);
    expect(MdI18n.resolve('', 'zh_Hant_TW'), MdLang.zhTW);
    expect(MdI18n.resolve('default', 'zh_Hans_CN'), MdLang.zhCN);
    expect(MdI18n.resolve('', 'en_US'), MdLang.en);
    expect(MdI18n.resolve('ja', 'zh_CN'), MdLang.en);
  });

  test('native selection and countdown text follow the app language', () {
    addTearDown(() => MdI18n.override = null);

    MdI18n.override = MdLang.en;
    expect(tr('已选 {0} 项', [2]), 'Selected: 2');
    expect(tr(' ({0}s)', [5]), ' (5s)');

    MdI18n.override = MdLang.zhTW;
    expect(tr('已选 {0} 项', [2]), '已選 2 個項目');
    expect(tr(' ({0}s)', [5]), '（5 秒）');

    MdI18n.override = MdLang.zhCN;
    expect(tr('已选 {0} 项', [2]), '已选 2 项');
    expect(tr(' ({0}s)', [5]), ' (5s)');
  });

  test('tr formats placeholders', () {
    MdI18n.override = MdLang.en;
    expect(tr('关于 {0}', ['CC远程']), 'About CC远程');
    MdI18n.override = MdLang.zhTW;
    expect(tr('设备信息'), '裝置資訊');
    MdI18n.override = null;
  });
}
