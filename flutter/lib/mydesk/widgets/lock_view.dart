// Full-window cover shown while 安全锁定 is on. Only gates the local UI:
// the incoming service keeps running, so the machine stays reachable.
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../brand.dart';
import '../security/app_lock.dart';
import '../theme.dart';
import '../i18n/i18n.dart';

class MdLockView extends StatefulWidget {
  const MdLockView({super.key});

  @override
  State<MdLockView> createState() => _MdLockViewState();
}

class _MdLockViewState extends State<MdLockView> {
  bool _busy = false;
  bool _hover = false;
  bool _failed = false;

  Future<void> _unlock() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    final ok = await MdAppLock.instance.unlock(context);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _failed = !ok;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: MdColors.contentBg,
      child: Column(
        children: [
          const DragToMoveArea(
              child: SizedBox(height: 44, width: double.infinity)),
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    decoration: const BoxDecoration(
                      color: MdColors.accentSoft,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.lock_rounded,
                        size: 30, color: MdColors.accent),
                  ),
                  const SizedBox(height: 18),
                  Text(tr('已安全锁定'), style: MdText.h2),
                  const SizedBox(height: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 320),
                    child: Text(
                      tr('{0} 已锁定，解锁前无法在本机操作。远程连接服务仍在运行，不影响他人连接本机。',
                          [mdAppName]),
                      textAlign: TextAlign.center,
                      style: MdText.caption.copyWith(height: 1.55),
                    ),
                  ),
                  const SizedBox(height: 24),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    onEnter: (_) => setState(() => _hover = true),
                    onExit: (_) => setState(() => _hover = false),
                    child: GestureDetector(
                      onTap: _unlock,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 120),
                        width: 160,
                        height: 38,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _hover
                              ? MdColors.accent.mdAlpha(0.88)
                              : MdColors.accent,
                          borderRadius: BorderRadius.circular(19),
                        ),
                        child: _busy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white),
                              )
                            : Text(
                                tr('解锁'),
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 30,
                    child: _failed
                        ? Padding(
                            padding: EdgeInsets.only(top: 12),
                            child: Text(tr('解锁未成功，请重试'),
                                style: TextStyle(
                                    fontSize: 12, color: Color(0xFFE5484D))),
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
