import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import '../theme.dart';

bool get mdUseWindowChrome => (isWindows || isLinux) && !kUseCompatibleUiMode;

class MdWindowDragArea extends StatefulWidget {
  const MdWindowDragArea({super.key, required this.child});

  final Widget child;

  @override
  State<MdWindowDragArea> createState() => _MdWindowDragAreaState();
}

class _MdWindowDragAreaState extends State<MdWindowDragArea> {
  int? _lastClickTime;

  void _onTap() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final lastClickTime = _lastClickTime;
    final threshold = bind.getDoubleClickTime();
    if (lastClickTime != null &&
        now - lastClickTime < (threshold > 0 ? threshold : 500)) {
      _lastClickTime = null;
      toggleMaximize(true).then(stateGlobal.setMaximized);
    } else {
      _lastClickTime = now;
    }
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _onTap,
        onPanStart: (_) {
          _lastClickTime = null;
          startDragging(true);
        },
        child: widget.child,
      );
}

class MdWindowBrand extends StatelessWidget {
  const MdWindowBrand({super.key});

  @override
  Widget build(BuildContext context) => MdWindowDragArea(
        child: SizedBox(
          height: MdSizes.topBarHeight,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(width: 18),
              loadIcon(18),
              const SizedBox(width: 8),
              Flexible(
                child: Text(appName,
                    style: MdText.section, overflow: TextOverflow.ellipsis),
              ),
            ],
          ),
        ),
      );
}

class MdWindowActions extends StatelessWidget {
  const MdWindowActions({super.key});

  @override
  Widget build(BuildContext context) => Obx(() {
        final showTabBar = stateGlobal.showTabBar.value;
        final hasUpstreamBar = showTabBar &&
            Get.isRegistered<DesktopTabController>() &&
            Get.find<DesktopTabController>().state.value.tabs.length > 1;
        if (hasUpstreamBar) return const SizedBox(width: 16);
        return Material(
          type: MaterialType.transparency,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const VerticalDivider(
                width: 18,
                thickness: 1,
                indent: 16,
                endIndent: 16,
                color: MdColors.cardBorder,
              ),
              ActionIcon(
                message: 'Minimize',
                icon: IconFont.min,
                iconSize: 11,
                boxSize: 46,
                onTap: windowManager.minimize,
              ),
              ActionIcon(
                message: 'Close',
                icon: IconFont.close,
                iconSize: 11,
                boxSize: 46,
                isClose: true,
                onTap: windowManager.close,
              ),
            ],
          ),
        );
      });
}
