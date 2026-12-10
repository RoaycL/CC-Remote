import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/mydesk/i18n/i18n.dart';
import 'package:flutter_hbb/mydesk/pages/server_settings_page.dart';
import 'package:flutter_hbb/mydesk/security/app_lock.dart';
import 'package:flutter_hbb/mydesk/security/lock_native.dart';
import 'package:flutter_test/flutter_test.dart';

List _fixtures() =>
    jsonDecode(
          File(
            '../custom/native_core/bootstrap_fixtures.json',
          ).readAsStringSync(),
        )
        as List;

void main() {
  tearDown(() => MdI18n.override = null);

  test('native startup uses the Dart Assist labels', () {
    for (final entry in _fixtures()) {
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
      expect({
        'title': tr('本设备'),
        'allow': tr('允许他人远程协助'),
        'idLabel': tr('本设备 ID'),
        'methodLabel': tr('验证方式：'),
        'methods': [tr('仅使用临时验证码'), tr('仅使用自定义验证码'), tr('同时使用两种验证码')],
        'show': tr('显示'),
        'hide': tr('隐藏'),
        'codeSettings': tr('验证码设置'),
        'refresh': tr('立即刷新'),
        'share': tr('复制并分享'),
        'change': tr('修改'),
        'copyId': tr('复制 ID'),
        'temporaryCaption': tr('每次远控结束后自动刷新'),
        'permanentCaption': tr('使用你设置的自定义验证码连接本机'),
      }, entry['device']);
    }
  });

  test('native startup lock and menu match the Dart producers', () {
    final lock = MdAppLock.instance;
    lock.isDesktopOverride = false;
    lock.canUseSystemAuthOverride = true;
    addTearDown(() {
      lock.isDesktopOverride = null;
      lock.canUseSystemAuthOverride = null;
    });
    for (final entry in _fixtures()) {
      MdI18n.override = MdLang.values.byName(entry['locale'] as String);
      expect(MdLockNative.instance.state(), entry['lock']);
      expect(mdSettingsMenuNative(), entry['menu']);
      expect({'minimize': tr('最小化'), 'close': tr('关闭')}, entry['captions']);
      expect(tr('我的'), entry['profileTitle']);
    }
  });

  test('standalone device routes use the Dart list and detail labels', () {
    for (final entry in _fixtures()) {
      MdI18n.override = MdLang.values.byName(entry['locale'] as String);
      expect({
        'sidebar': tr('我的设备'),
        'all': tr('全部设备'),
        'favorites': tr('收藏设备'),
        'refresh': tr('刷新设备'),
        'enter': tr('进入桌面'),
        'connectedText': tr('已建立远程连接'),
        'showWindow': tr('显示远控窗口'),
        'selfText': tr('这是本机，不能远程控制自己'),
        'powerTip': tr('远程开机'),
        'wakingTip': tr('正在开机…'),
        'more': tr('更多工具'),
      }, entry['deviceRoutes']);
    }
  });
}
