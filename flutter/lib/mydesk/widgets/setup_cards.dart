// macOS setup/permission warning cards shown at the top of AssistPage.
// Reuses upstream DesktopHomePage.buildHelpCards() conditions, order, actions,
// and 1s watch polling (plus window focus refresh).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import '../server_config.dart';
import '../theme.dart';
import '../i18n/i18n.dart';
import '../account/md_login_sheet.dart';
import '../native/md_sheet.dart';
import '../native/md_shell.dart';
import 'windows_controlled_setup.dart';

const _warnAccent = Color(0xFFD97706);
const _warnBg = Color(0xFFFEF3C7);

/// One setup/permission card.
class MdSetupItem {
  final IconData icon;

  /// SF Symbol for the native page.
  final String symbol;
  final String title;
  final String description;
  final String actionLabel;
  final VoidCallback onAction;
  final String? nativeSetup;

  const MdSetupItem({
    this.nativeSetup,
    this.icon = Icons.warning_amber_rounded,
    this.symbol = 'exclamationmark.triangle.fill',
    required this.title,
    required this.description,
    required this.actionLabel,
    required this.onAction,
  });
}

/// Which cards show, polled every second (and on window focus) while a
/// page showing them is up ([attach]/[detach]). Notifies when a card the
/// user acted on may have gone.
class MdSetupState extends ChangeNotifier with WindowListener {
  MdSetupState._();
  static final instance = MdSetupState._();

  int _users = 0;
  Timer? _timer;
  RxBool? _svcStopped;
  Worker? _svcWorker;
  bool _watchScreenRecording = false;
  bool _watchProcessTrusted = false;
  bool _watchInputMonitoring = false;
  bool _watchInstalledDaemon = false;

  void attach() {
    if (!isMacOS || _users++ > 0) return;
    if (Get.isRegistered<RxBool>(tag: 'stop-service')) {
      _svcStopped = Get.find<RxBool>(tag: 'stop-service');
      _svcWorker = ever(_svcStopped!, (_) => notifyListeners());
    }
    windowManager.addListener(this);
    _timer = periodic_immediate(const Duration(seconds: 1), _poll);
  }

  void detach() {
    if (!isMacOS || _users == 0 || --_users > 0) return;
    _timer?.cancel();
    _timer = null;
    _svcWorker?.dispose();
    _svcWorker = null;
    windowManager.removeListener(this);
  }

  bool _clearGrantedWatches() {
    var changed = false;
    if (_watchScreenRecording && bind.mainIsCanScreenRecording(prompt: false)) {
      _watchScreenRecording = false;
      changed = true;
    }
    if (_watchProcessTrusted && bind.mainIsProcessTrusted(prompt: false)) {
      _watchProcessTrusted = false;
      changed = true;
    }
    if (_watchInputMonitoring && bind.mainIsCanInputMonitoring(prompt: false)) {
      _watchInputMonitoring = false;
      changed = true;
    }
    if (_watchInstalledDaemon && bind.mainIsInstalledDaemon(prompt: false)) {
      _watchInstalledDaemon = false;
      changed = true;
    }
    return changed;
  }

  Future<void> _poll() async {
    if (_clearGrantedWatches()) notifyListeners();
  }

  @override
  void onWindowFocus() {
    _clearGrantedWatches();
    notifyListeners();
  }

  /// Account-gated built-in ID server in use while signed out: this device
  /// can't register its ID, so nobody can reach it until the user signs in.
  static bool _needsLogin() {
    if (bind.isOutgoingOnly()) return false;
    final gate = MdServerSettings.instance;
    return gate.accountGateRequired && !gate.accountGateLoggedIn;
  }

  /// The cards to show now.
  List<MdSetupItem> items({bool native = true}) {
    if (native && isWindows && MdShell.available == true && MdSheet.available) {
      final pending = MdWindowsControlledSetup.pending(_needsLogin());
      if (pending > 0) {
        return [
          MdSetupItem(
            title: MdWindowsControlledSetup.title,
            description: MdWindowsControlledSetup.remaining(pending),
            actionLabel: tr('展开详情'),
            onAction: () => unawaited(MdWindowsControlledSetup.show(_needsLogin)),
          ),
        ];
      }
    }
    final cards = <MdSetupItem>[];
    if (_needsLogin()) {
      cards.add(MdSetupItem(
        icon: Icons.person_outline_rounded,
        symbol: 'person.fill',
        title: tr('登录后才能被远程'),
        description: tr('登录 {0} 账号后，其他人才能通过设备 ID 连接这台电脑', [tr('CC远程')]),
        actionLabel: tr('登录'),
        onAction: () => mdLogin(),
      ));
    }
    if (isMacOS) cards.addAll(_macCards());
    return cards;
  }

  /// The native checklist keeps applicable completed steps visible. Action
  /// indices still refer to the exact missing rows in the Assist snapshot.
  List<Map<String, Object?>>? macChecklist(List<MdSetupItem> missing) {
    if (!isMacOS || bind.isOutgoingOnly()) return null;
    final indices = {
      for (final (index, item) in missing.indexed)
        item.nativeSetup ?? 'account': index,
    };
    final showPermissions =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) != 'Y';
    final svcStopped =
        _svcStopped?.value ?? mainGetBoolOptionSync(kOptionStopService);

    Map<String, Object?> row(String kind, String title, String body) {
      final index = indices[kind];
      final item = index == null ? null : missing[index];
      return {
        'kind': kind,
        'title': tr(title),
        'body': item?.description ?? tr(body),
        if (item != null) 'action': item.actionLabel,
        if (item != null) 'index': index,
      };
    }

    return [
      if (indices.containsKey('account'))
        row('account', '登录账号', ''),
      if (showPermissions) ...[
        row('screenRecording', '屏幕录制权限', '授予「屏幕录制」权限后，他人才能查看此电脑画面'),
        row('accessibility', '辅助功能权限', '授予「辅助功能」权限后，他人才能远程控制鼠键'),
        row('inputMonitoring', '输入监控权限', '授予「输入监控」权限后，才能通过键盘控制远程桌面'),
      ],
      if (!svcStopped && bind.mainIsInstalled())
        row('installService', '安装后台服务', '安装系统服务以支持开机自启和无人值守访问'),
    ];
  }

  List<MdSetupItem> _macCards() {
    final isOutgoingOnly = bind.isOutgoingOnly();
    final hideHelpCards =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y';
    final svcStopped =
        _svcStopped?.value ?? mainGetBoolOptionSync(kOptionStopService);

    final cards = <MdSetupItem>[];
    if (!hideHelpCards &&
        !(isOutgoingOnly || bind.mainIsCanScreenRecording(prompt: false))) {
      cards.add(MdSetupItem(
        nativeSetup: 'screenRecording',
        title: tr('屏幕录制权限'),
        description: tr('授予「屏幕录制」权限后，他人才能查看此电脑画面'),
        actionLabel: tr('前往设置'),
        onAction: () {
          bind.mainIsCanScreenRecording(prompt: true);
          // macOS shows the request prompt only once per app, so later
          // presses would do nothing without opening the settings pane.
          launchUrl(Uri.parse(
              'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'));
          _watchScreenRecording = true;
        },
      ));
    }
    if (!hideHelpCards &&
        !isOutgoingOnly &&
        !bind.mainIsProcessTrusted(prompt: false)) {
      cards.add(MdSetupItem(
        nativeSetup: 'accessibility',
        title: tr('辅助功能权限'),
        description: tr('授予「辅助功能」权限后，他人才能远程控制鼠键'),
        actionLabel: tr('前往设置'),
        onAction: () {
          bind.mainIsProcessTrusted(prompt: true);
          _watchProcessTrusted = true;
        },
      ));
    }
    if (!hideHelpCards && !bind.mainIsCanInputMonitoring(prompt: false)) {
      cards.add(MdSetupItem(
        nativeSetup: 'inputMonitoring',
        title: tr('输入监控权限'),
        description: tr('授予「输入监控」权限后，才能通过键盘控制远程桌面'),
        actionLabel: tr('前往设置'),
        onAction: () {
          bind.mainIsCanInputMonitoring(prompt: true);
          _watchInputMonitoring = true;
        },
      ));
    }
    if (!isOutgoingOnly &&
        !svcStopped &&
        bind.mainIsInstalled() &&
        !bind.mainIsInstalledDaemon(prompt: false)) {
      cards.add(MdSetupItem(
        nativeSetup: 'installService',
        title: tr('安装后台服务'),
        description: tr('安装系统服务以支持开机自启和无人值守访问'),
        actionLabel: tr('安装'),
        onAction: () {
          bind.mainIsInstalledDaemon(prompt: true);
          _watchInstalledDaemon = true;
        },
      ));
    }
    return cards;
  }
}

class SetupCards extends StatefulWidget {
  const SetupCards({Key? key}) : super(key: key);

  @override
  State<SetupCards> createState() => _SetupCardsState();
}

class _SetupCardsState extends State<SetupCards> {
  @override
  void initState() {
    super.initState();
    MdSetupState.instance.attach();
  }

  @override
  void dispose() {
    MdSetupState.instance.detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Gate state changes arrive through MdServerSettings (login/logout,
    // server change, registration rejected).
    return ListenableBuilder(
      listenable:
          Listenable.merge([MdServerSettings.instance, MdSetupState.instance]),
      builder: (_, __) => Obx(() {
        gFFI.userModel.userName.value;
        return _buildCards();
      }),
    );
  }

  Widget _buildCards() {
    final cards = MdSetupState.instance.items(native: false);
    if (cards.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < cards.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            _SetupCard(
              icon: cards[i].icon,
              title: cards[i].title,
              description: cards[i].description,
              actionLabel: cards[i].actionLabel,
              onAction: cards[i].onAction,
            ),
          ],
        ],
      ),
    );
  }
}

class _SetupCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String description;
  final String actionLabel;
  final VoidCallback onAction;

  const _SetupCard({
    this.icon = Icons.warning_amber_rounded,
    required this.title,
    required this.description,
    required this.actionLabel,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: mdCard(),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: _warnBg,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(icon, size: 17, color: _warnAccent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: MdText.section),
                const SizedBox(height: 2),
                Text(
                  description,
                  style: MdText.caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            height: 30,
            child: ElevatedButton(
              onPressed: onAction,
              style: ElevatedButton.styleFrom(
                elevation: 0,
                backgroundColor: MdColors.accent,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6)),
              ),
              child: Text(
                actionLabel,
                style:
                    const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
