// Upstream's remote-configuration guard, applied per control instead of to
// the whole main window: while this machine is being controlled and remote
// configuration is not allowed, a controller can still use the device list,
// connect and browse, but not change settings, the account or this device's
// password, nor disconnect sessions.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart'
    show buildRemoteBlock, canBeBlocked, shouldBeBlocked;
import 'package:get/get.dart';

Widget mdRemoteConfigGuard(Widget child) => _MdRemoteConfigGuard(child: child);

class _MdRemoteConfigGuard extends StatefulWidget {
  const _MdRemoteConfigGuard({required this.child});

  final Widget child;

  @override
  State<_MdRemoteConfigGuard> createState() => _MdRemoteConfigGuardState();
}

class _MdRemoteConfigGuardState extends State<_MdRemoteConfigGuard>
    with WidgetsBindingObserver {
  final _block = false.obs;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }

  @override
  Widget build(BuildContext context) => buildRemoteBlock(
        block: _block,
        mask: false,
        use: canBeBlocked,
        child: widget.child,
      );
}
