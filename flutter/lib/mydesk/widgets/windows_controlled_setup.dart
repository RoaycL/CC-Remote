import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../account/md_login_sheet.dart';
import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../native/md_shell.dart';
import '../security/app_lock.dart';
import '../settings/settings_model.dart';
import '../server_config.dart';
import 'md_dialog.dart';

class MdWindowsControlledSetup {
  static final _settings = MdSettings.instance;
  static final _lock = MdAppLock.instance;

  static String get title => tr('让这台电脑可以被远程');

  static String remaining(int count) =>
      tr('还差 {0} 步。完成后，别人或你的其他设备就能连到这台电脑。', [count]);

  static List<
          ({String title, String body, String label, String? id, bool ready})>
      _steps(bool needsLogin) {
    if (bind.isOutgoingOnly()) return const [];
    final installed = _settings.serviceInstalled;
    final stopped = mainGetBoolOptionSync(kOptionStopService);
    final showService =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) != 'Y' &&
            _settings.canManageService &&
            (installed || _settings.canInstallService);
    final canChange = showService && !_settings.isLocked(kOptionStopService);
    final ready = installed && !stopped;
    return [
      if (needsLogin && !bind.isDisableAccount())
        (
          title: tr('登录账号'),
          body: tr('登录 {0} 账号后，其他人才能通过设备 ID 连接这台电脑', [tr('CC远程')]),
          label: tr('登录'),
          id: 'login',
          ready: false,
        ),
      if (showService)
        (
          title: tr(installed ? '允许远程协助' : '安装后台服务'),
          body: tr(installed
              ? '开启后，其他设备可以凭本机 ID 和验证码向本机发起远程协助。'
              : '安装后可开机自启，并在锁屏或未登录时接受远程协助。'),
          label: ready
              ? tr('已开启')
              : canChange
                  ? tr(installed ? '开启' : '安装')
                  : tr('暂不可用'),
          id: ready || !canChange
              ? null
              : installed
                  ? 'start'
                  : 'install',
          ready: ready,
        ),
    ];
  }

  static int pending(bool needsLogin) =>
      _steps(needsLogin).where((step) => !step.ready).length;

  static bool get _available =>
      MdShell.available == true &&
      !MdShellRouteObserver.instance.blocked &&
      !_lock.locked &&
      !bind.isOutgoingOnly();

  static Future<bool> _canAct() async =>
      _available && !await mdRemoteBlocked() && _available;

  static Future<void> show(bool Function() needsLogin) async {
    try {
      if (!await _canAct()) return;
      await _settings.load();
      if (!_available || pending(needsLogin()) == 0) return;
      await MdSheet.show(
        replaceExisting: false,
        listen: [_settings, MdServerSettings.instance],
        build: () {
          final steps = _steps(needsLogin());
          final missing = steps.where((step) => !step.ready).length;
          return {
            'kind': 'controlled-setup',
            'title': title,
            if (missing > 0) 'message': remaining(missing),
            'steps': [
              for (final step in steps)
                {
                  'title': step.title,
                  'body': step.body,
                  'label': step.label,
                  'id': step.id,
                  'ready': step.ready,
                },
            ],
            'later': tr('稍后'),
          };
        },
        onEvent: (sheet, id, _) async {
          if (id == 'later') {
            await sheet.close();
            return;
          }
          bool isCurrent() => _steps(needsLogin()).any((step) => step.id == id);
          try {
            if (!await _canAct() || sheet.closed) return;
            await _settings.load();
            if (!_available || sheet.closed || !isCurrent()) return;
            await sheet.close();
            if (!sheet.closed || !await _canAct() || !isCurrent()) return;
            switch (id) {
              case 'login':
                await mdLogin();
              case 'install':
                await _settings.installService();
              case 'start':
                final context = globalKey.currentContext;
                if (context == null || !context.mounted) return;
                final confirmed = await showMdConfirm(
                  context,
                  title: tr('允许远程协助'),
                  message: tr('开启后，其他设备可以凭本机 ID 和验证码向本机发起远程协助。'),
                  confirmLabel: tr('开启'),
                );
                if (confirmed &&
                    context.mounted &&
                    await _canAct() &&
                    context.mounted &&
                    isCurrent()) {
                  await _settings.setServiceRunning(true);
                }
            }
          } catch (error) {
            showToast(tr('修改失败：{0}', [error]));
          }
        },
      );
    } catch (error) {
      showToast(tr('修改失败：{0}', [error]));
    }
  }
}
