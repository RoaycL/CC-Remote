// UU-style connection info overlay ("显示网络状态"): a small translucent
// block in the session's bottom-right corner with one value per line —
// session time, transport, fps, bitrate, latency, frame latency, loss and
// resolution, worded as UU's: "UDP P2P", "18 ms frm.", "0.0% loss".
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';


final _started = Expando<DateTime>('MyDesk session start');

class MdNetworkStatus extends StatefulWidget {
  const MdNetworkStatus({super.key, required this.ffi});

  final FFI ffi;

  @override
  State<MdNetworkStatus> createState() => _MdNetworkStatusState();
}

class _MdNetworkStatusState extends State<MdNetworkStatus> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _started[widget.ffi] ??= DateTime.now();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.ffi.qualityMonitorModel.show) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  static String _resolution(int w, int h) {
    final long = w > h ? w : h;
    if (long >= 3840) return '4K';
    if (long >= 2560) return '2K';
    if (long >= 1920) return '1080P';
    if (long >= 1280) return '720P';
    return w > 0 ? '$w×$h' : '-';
  }

  String _transport() {
    final type = ConnectionTypeState.find(widget.ffi.id);
    final stream = type.stream_type.value;
    if (stream.startsWith('LAN')) return 'TCP LAN';
    final proto = switch (stream.toUpperCase()) {
      'UDP' || 'TCP' => stream.toUpperCase(),
      _ => stream.isEmpty ? '' : stream,
    };
    final path =
        type.direct.value == ConnectionType.strDirect ? 'P2P' : 'Relay';
    return [proto, path].where((s) => s.isNotEmpty).join(' ');
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: widget.ffi.qualityMonitorModel,
      child: Consumer<QualityMonitorModel>(builder: (context, model, _) {
        if (!model.show) return const SizedBox.shrink();
        final data = model.data;
        final display = widget.ffi.ffiModel.pi.tryGetDisplayIfNotAllDisplay();
        final fps = (data.fps ?? '').trim();
        final idle = fps.replaceAll(RegExp(r'[0\s]'), '').isEmpty;
        return IgnorePointer(
          child: Container(
            // UU's netDetail view: translucent dark grey, rounded corners,
            // light-grey Courier New Bold.
            padding: const EdgeInsets.fromLTRB(8, 6, 10, 6),
            decoration: BoxDecoration(
              color: const Color(0xA6262626),
              borderRadius: BorderRadius.circular(6),
            ),
            // Obx: rebuild when the transport changes mid-session.
            child: Obx(() {
              final lines = <String>[
                mdClock(DateTime.now().difference(_started[widget.ffi]!)),
                _transport(),
                '${fps.isEmpty ? '-' : fps} fps',
                mdBitrate(data.speed),
                '${data.delay == null ? '-' : (idle ? 0 : data.delay)} ms',
                if (double.tryParse(data.frameDelay ?? '') != null)
                  '${double.parse(data.frameDelay!).round()} ms frm.',
                if ((data.packetLoss ?? '').isNotEmpty)
                  '${data.packetLoss} loss',
                display == null
                    ? '-'
                    : _resolution(display.width, display.height),
              ];
              // One value per line, never wrapped: the card grows to the
              // longest line instead.
              return Text(
                lines.join('\n'),
                softWrap: false,
                // UU: CourierNewPS-BoldMT; every line is Latin, so the
                // monospace face never falls back for CJK.
                style: const TextStyle(
                  fontFamily: 'Courier New',
                  fontFamilyFallback: ['Menlo', 'Consolas', 'monospace'],
                  fontWeight: FontWeight.w700,
                  fontSize: 11.5,
                  height: 1.45,
                  color: Color(0xFFD9D9D9),
                ),
              );
            }),
          ),
        );
      }),
    );
  }
}

String mdClock(Duration d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
}

/// RustDesk reports e.g. "97.24kB/s"; UU shows bits per second.
String mdBitrate(String? speed) {
  if (speed == null || speed.isEmpty) return '-';
  final match = RegExp(r'([\d.]+)\s*([kKmMgG]?)B/s').firstMatch(speed.trim());
  if (match == null) return speed;
  var kbps = (double.tryParse(match.group(1)!) ?? 0) * 8;
  switch (match.group(2)!.toLowerCase()) {
    case '':
      kbps /= 1024;
      break;
    case 'm':
      kbps *= 1024;
      break;
    case 'g':
      kbps *= 1024 * 1024;
      break;
  }
  return kbps >= 1024
      ? '${(kbps / 1024).toStringAsFixed(1)} Mbps'
      : '${kbps.toStringAsFixed(1)} Kbps';
}
