// "This computer is being controlled" banner at the top of the sidebar.
//
// Incoming connections live in the separate `--cm` process on desktop, so the
// main window reads `video_conn_count` from `bind.mainGetConnectStatus()`
// (synced every 1s from `--server` via `ipc::Data::VideoConnCount`).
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
      final raw = await bind.mainGetConnectStatus();
      final status = jsonDecode(raw);
      if (status is Map && status['status_num'] != -1) {
        final v = status['video_conn_count'];
        if (v is int) n = v;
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
