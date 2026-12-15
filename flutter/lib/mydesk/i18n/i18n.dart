// CC远程 UI strings. Source strings are Simplified Chinese and double as keys:
//   tr('设置'), tr('关于 {0}', [kMdDisplayName])
// Language follows the app's 语言 setting (upstream `lang` option); 跟随系统 uses
// the OS locale. zh-TW/HK → Traditional Chinese, other zh → source, else English.
import 'dart:io' show Platform;

import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'en.dart';
import 'zh_tw.dart';

enum MdLang { zhCN, zhTW, en }

class MdI18n {
  MdI18n._();

  static MdLang? _lang;
  static DateTime _readAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Testing / preview override; null = follow settings.
  static MdLang? override;

  static MdLang resolve(String setting, String systemLocale) {
    var code = setting.trim().toLowerCase();
    if (code.isEmpty || code == 'default') {
      code = systemLocale.toLowerCase();
    }
    code = code.replaceAll('_', '-');
    if (code.startsWith('zh')) {
      final traditional = code.contains('tw') ||
          code.contains('hk') ||
          code.contains('mo') ||
          code.contains('hant');
      return traditional ? MdLang.zhTW : MdLang.zhCN;
    }
    return MdLang.en;
  }

  static MdLang get current {
    if (override != null) return override!;
    // Unit tests assert on source strings.
    if (Platform.environment.containsKey('FLUTTER_TEST')) return MdLang.zhCN;
    final now = DateTime.now();
    if (_lang == null || now.difference(_readAt).inMilliseconds > 500) {
      String setting = '';
      try {
        setting = bind.mainGetLocalOption(key: kCommConfKeyLang);
      } catch (_) {}
      _lang = resolve(setting, Platform.localeName);
      _readAt = now;
    }
    return _lang!;
  }

  /// Call after the language setting changed.
  static void reload() => _lang = null;

  static Map<String, String> table(MdLang lang) => switch (lang) {
        MdLang.zhCN => const {},
        MdLang.zhTW => mdZhTW,
        MdLang.en => mdEn,
      };
}

/// Translate a Simplified-Chinese source string. `{0}`, `{1}`… are replaced
/// by [args] after translation.
String tr(String source, [List<Object?> args = const []]) {
  final lang = MdI18n.current;
  var text =
      lang == MdLang.zhCN ? source : (MdI18n.table(lang)[source] ?? source);
  for (var i = 0; i < args.length; i++) {
    text = text.replaceAll('{$i}', '${args[i]}');
  }
  return text;
}
