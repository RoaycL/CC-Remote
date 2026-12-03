// "This computer is being controlled" banner at the top of the sidebar.
//
// Incoming connections are owned by the connection-manager (CM) process on
// desktop; the main window polls `cmGetClientsState` and simply hides the
// banner when it cannot see any authorized client.
// TODO(mydesk): verify this sees CM clients from the main window process;
// otherwise wire an IPC query.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../theme.dart';

class IncomingBanner extends StatefulWidget {
  const IncomingBanner({Key? key}) : super(key: key);

  @override
  State<IncomingBanner> createState() => _IncomingBannerState();
}

class _IncomingBannerState extends State<IncomingBanner> {
  Timer? _timer;
  int _count = 0;

  @override
  void initState() {
    super.initState();
    _poll();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  Future<void> _poll() async {
    int n = 0;
    try {
      final raw = await bind.cmGetClientsState();
      final list = jsonDecode(raw);
      if (list is List) {
        n = list
            .where((c) => c is Map && c['authorized'] == true)
            .length;
      }
    } catch (_) {}
    if (mounted && n != _count) setState(() => _count = n);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_count == 0) return const SizedBox(height: 8);
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 4),
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            colors: [MdColors.accent, MdColors.accentLight]),
        borderRadius: BorderRadius.circular(MdSizes.radius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('本机被控中',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text('当前有 $_count 台设备正在控制此电脑',
              style: const TextStyle(color: Colors.white, fontSize: 12)),
        ],
      ),
    );
  }
}
