import 'package:flutter_hbb/common.dart' show isMacOS;

import '../i18n/i18n.dart';

/// UU 鼠标模式: 使用被控端鼠标 is upstream's relative ("game") mouse mode.
String mdGameMouseKey() => isMacOS ? '⌘G' : 'Ctrl+Alt';

String mdGameMouseOnTip() =>
    tr('正在使用被控端鼠标，快捷键“{0}”可解锁鼠标', [mdGameMouseKey()]);

String mdGameMouseOffTip() => tr('已关闭游戏鼠标模式');
