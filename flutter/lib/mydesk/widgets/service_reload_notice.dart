// Sidebar notice shown when the macOS background service (root daemon) still
// runs an older build after an install, with a one-click reload.
// Logic: service_recovery.dart. This file is presentation only.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show showToast;

import '../i18n/i18n.dart';
import '../service_recovery.dart';
import '../theme.dart';

class MdServiceReloadNotice extends StatefulWidget {
  const MdServiceReloadNotice({super.key});

  @override
  State<MdServiceReloadNotice> createState() => _MdServiceReloadNoticeState();
}

class _MdServiceReloadNoticeState extends State<MdServiceReloadNotice> {
  static bool _dismissed = false; // for this app run
  Timer? _timer;
  bool _needed = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _check();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _check());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _check() {
    bool needed;
    try {
      needed = mdServiceNeedsReload();
    } catch (_) {
      needed = false;
    }
    if (needed != _needed && mounted) setState(() => _needed = needed);
  }

  Future<void> _reload() async {
    if (_busy) return;
    setState(() => _busy = true);
    bool ok;
    try {
      ok = await mdReloadServices();
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    _check();
    showToast(ok ? tr('后台服务已更新') : tr('后台服务未更新，可稍后在这里重试'));
  }

  @override
  Widget build(BuildContext context) {
    final show = _needed && !_dismissed;
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      alignment: Alignment.topCenter,
      child: !show
          ? const SizedBox(width: double.infinity)
          : Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 11, 12, 10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF6E5),
                  borderRadius: BorderRadius.circular(MdSizes.radius),
                  border: Border.all(color: const Color(0xFFF5DDB0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      const Icon(Icons.system_update_alt_rounded,
                          size: 15, color: Color(0xFFB26B00)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(tr('后台服务需要更新'),
                            style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF6B4200))),
                      ),
                    ]),
                    const SizedBox(height: 5),
                    Text(
                      tr('刚安装了新版本，后台服务还在运行旧版本。更新后登录界面远控、设置同步等功能才会正常。需要输入一次电脑密码。'),
                      style: const TextStyle(
                          fontSize: 11.5,
                          height: 1.45,
                          color: Color(0xFF8A6420)),
                    ),
                    const SizedBox(height: 9),
                    Row(children: [
                      _NoticeButton(
                        label: _busy ? tr('正在更新…') : tr('立即更新'),
                        primary: true,
                        onTap: _busy ? null : _reload,
                      ),
                      const SizedBox(width: 6),
                      _NoticeButton(
                        label: tr('稍后'),
                        onTap: _busy
                            ? null
                            : () => setState(() => _dismissed = true),
                      ),
                    ]),
                  ],
                ),
              ),
            ),
    );
  }
}

class _NoticeButton extends StatefulWidget {
  const _NoticeButton({required this.label, this.onTap, this.primary = false});
  final String label;
  final VoidCallback? onTap;
  final bool primary;

  @override
  State<_NoticeButton> createState() => _NoticeButtonState();
}

class _NoticeButtonState extends State<_NoticeButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final bg = widget.primary
        ? (_hover && enabled
            ? const Color(0xFFD98A12)
            : const Color(0xFFE8992A))
        : (_hover && enabled ? const Color(0x14000000) : Colors.transparent);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: enabled ? bg : bg.mdAlpha(0.5),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Text(widget.label,
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color:
                      widget.primary ? Colors.white : const Color(0xFF8A6420))),
        ),
      ),
    );
  }
}
