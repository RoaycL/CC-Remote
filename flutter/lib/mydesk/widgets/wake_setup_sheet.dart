// 远程开机准备: shows whether this machine can be woken / can act as a wake
// agent, with one consented fix. Logic lives in wake_setup/.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';

import '../theme.dart';
import '../wake_setup/wake_setup.dart';
import 'md_dialog.dart';
import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../settings/settings_native.dart';

Future<void> showMdWakeSetup(BuildContext context) async {
  final r = MdWakeReadiness.instance;
  r.refresh();
  final settingsOwnedOnMac = isMacOS && MdNativeSettings.isOpen;
  String? repairFeedback;
  // macOS: a native sheet.
  final native = await MdSheet.show(
    listen: [r],
    build: () => _nativeSheet(r, repairFeedback: repairFeedback),
    onEvent: (sheet, id, _) async {
      switch (id) {
        case 'recheck':
          repairFeedback = null;
          r.refresh();
        case 'fix':
          if (settingsOwnedOnMac) {
            repairFeedback = null;
            repairFeedback = _repairMessage(await r.fixAll());
            sheet.refresh();
          } else {
            await _fixAll(r);
          }
        case 'done':
          sheet.close();
      }
    },
  );
  if (native || !context.mounted) return;
  return showMdDialog<void>(
    context,
    builder: (ctx) => AnimatedBuilder(
      animation: r,
      builder: (ctx, _) => _WakeSetupSheet(readiness: r),
    ),
  );
}

List<MdWakeCheck> _visible(List<MdWakeCheck> l) =>
    l.where((c) => c.status != MdCheckStatus.notApplicable).toList();

String _repairMessage(bool ok) =>
    tr(ok ? '已完成可自动修复的项目' : '修复未完成，可能是授权被取消');

Future<void> _fixAll(MdWakeReadiness r) async {
  final ok = await r.fixAll();
  showToast(_repairMessage(ok), timeout: const Duration(seconds: 4));
}

Map<String, Object?> _nativeSheet(MdWakeReadiness r, {String? repairFeedback}) {
  final target = _visible(r.targetChecks);
  final agent = _visible(r.agentChecks);
  final steps = r.manualSteps;
  Map<String, Object?> check(MdWakeCheck c) => {
        't': 'button',
        'title': c.title,
        if (c.detail.isNotEmpty) 'desc': c.detail,
        'symbol': switch (c.status) {
          MdCheckStatus.ok => 'checkmark.circle.fill',
          MdCheckStatus.problem => 'exclamationmark.circle.fill',
          _ => 'questionmark.circle.fill',
        },
        'symbolColor': switch (c.status) {
          MdCheckStatus.ok => 'ok',
          MdCheckStatus.problem => 'warn',
          _ => 'muted',
        },
        'badge': switch (c.status) {
          MdCheckStatus.ok => tr('已就绪'),
          MdCheckStatus.problem => tr(c.fixable ? '可自动修复' : '需手动完成'),
          _ => tr('未知'),
        },
        'badgeTone': switch (c.status) {
          MdCheckStatus.ok => 'ok',
          MdCheckStatus.problem => c.fixable ? 'warn' : 'danger',
          _ => 'muted',
        },
      };
  return {
    'wakeSetup': true,
    if (MdNativeSettings.isOpen) 'parent': 'settings',
    'title': tr('远程开机准备'),
    'description': tr('检查这台电脑能否被远程开机，或能否为其他电脑开机，并一键修复。'),
    'width': 480,
    'busy': r.checking,
    if (repairFeedback != null)
      'message': repairFeedback
    else if (target.isEmpty && agent.isEmpty)
      'message': r.checking ? tr('正在检查…') : tr('这台设备没有需要检查的项目。'),
    'groups': [
      if (target.isNotEmpty)
        {
          'header': tr('让这台电脑可以被远程开机'),
          'rows': target.map(check).toList(),
        },
      if (agent.isNotEmpty)
        {
          'header': tr('让这台设备为其他电脑开机（唤醒代理）'),
          'rows': agent.map(check).toList(),
        },
      if (steps.isNotEmpty)
        {
          'manual': true,
          'header': tr('还需要手动完成'),
          'rows': [
            for (var i = 0; i < steps.length; i++)
              {'t': 'button', 'title': '${i + 1}. ${steps[i]}', 'muted': true},
          ],
        },
    ],
    'buttons': [
      {
        'id': 'recheck',
        'label': tr('重新检查'),
        'leading': true,
        'enabled': !r.checking,
      },
      if (r.hasFixable)
        {
          'id': 'fix',
          'label': tr('一键修复'),
          'primary': true,
          'enabled': !r.checking,
        },
      {'id': 'done', 'label': tr('完成'), 'primary': !r.hasFixable, 'cancel': true},
    ],
  };
}

class _WakeSetupSheet extends StatelessWidget {
  final MdWakeReadiness readiness;
  const _WakeSetupSheet({required this.readiness});

  Future<void> _fix() => _fixAll(readiness);

  @override
  Widget build(BuildContext context) {
    final r = readiness;
    final target = _visible(r.targetChecks);
    final agent = _visible(r.agentChecks);
    final steps = r.manualSteps;
    return MdDialogFrame(
      title: tr('远程开机准备'),
      width: 460,
      titleTrailing: r.checking
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                  strokeWidth: 1.8, color: MdColors.accent),
            )
          : null,
      leadingAction: MdButton(
        label: tr('重新检查'),
        icon: Icons.refresh_rounded,
        kind: MdButtonKind.plain,
        onTap: r.checking ? null : r.refresh,
      ),
      actions: [
        if (r.hasFixable)
          MdButton(
            label: tr('一键修复'),
            kind: MdButtonKind.primary,
            onTap: r.checking ? null : _fix,
          ),
        MdButton(
          label: tr('完成'),
          kind: r.hasFixable ? MdButtonKind.normal : MdButtonKind.primary,
          onTap: () => Navigator.of(context).pop(),
        ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 460),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (target.isEmpty && agent.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(r.checking ? tr('正在检查…') : tr('这台设备没有需要检查的项目。'),
                      textAlign: TextAlign.center, style: MdText.caption),
                ),
              if (target.isNotEmpty)
                _Section(title: tr('让这台电脑可以被远程开机'), checks: target),
              if (agent.isNotEmpty)
                _Section(title: tr('让这台设备为其他电脑开机（唤醒代理）'), checks: agent),
              if (steps.isNotEmpty) _ManualSteps(steps: steps),
            ],
          ),
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  final String title;
  final List<MdWakeCheck> checks;
  const _Section({required this.title, required this.checks});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 6),
            child: Text(title,
                style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: MdColors.textSecondary)),
          ),
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFFF6F7F9),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(children: [
              for (var i = 0; i < checks.length; i++) ...[
                if (i > 0)
                  Container(
                      margin: const EdgeInsets.only(left: 40),
                      height: 0.5,
                      color: Colors.black.mdAlpha(0.08)),
                _CheckRow(check: checks[i]),
              ],
            ]),
          ),
        ],
      ),
    );
  }
}

class _CheckRow extends StatelessWidget {
  final MdWakeCheck check;
  const _CheckRow({required this.check});

  @override
  Widget build(BuildContext context) {
    final (IconData icon, Color color) = switch (check.status) {
      MdCheckStatus.ok => (Icons.check_circle_rounded, const Color(0xFF2E9F5B)),
      MdCheckStatus.problem => (Icons.error_rounded, const Color(0xFFE08A1E)),
      _ => (Icons.help_rounded, MdColors.textTertiary),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 17, color: color),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Flexible(
                    child: Text(check.title,
                        style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: MdColors.textPrimary)),
                  ),
                  if (check.fixable && check.status != MdCheckStatus.ok) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: MdColors.accentSoft,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(tr('可自动修复'),
                          style: TextStyle(
                              fontSize: 10.5, color: MdColors.accent)),
                    ),
                  ],
                ]),
                if (check.detail.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(check.detail,
                      style: const TextStyle(
                          fontSize: 11.5,
                          color: MdColors.textMuted,
                          height: 1.4)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ManualSteps extends StatelessWidget {
  final List<String> steps;
  const _ManualSteps({required this.steps});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.only(left: 2, bottom: 6),
          child: Text(tr('还需要手动完成'),
              style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: MdColors.textSecondary)),
        ),
        for (var i = 0; i < steps.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 18,
                  child: Text('${i + 1}.',
                      style: const TextStyle(
                          fontSize: 12, color: MdColors.textSecondary)),
                ),
                Expanded(
                  child: Text(steps[i],
                      style: const TextStyle(
                          fontSize: 12,
                          color: MdColors.textSecondary,
                          height: 1.45)),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
