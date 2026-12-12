// UU 连接信息 panel, opened from the signal/timer in the session title bar:
// latency, transport, encryption, fps, bandwidth, codec, quality and both
// ends' system and version, with 复制全部信息.
import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show isMacOS, isWindows, showToast;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../i18n/i18n.dart';
import '../native/md_macos_session_panels.dart';
import '../native/md_native.dart';
import '../theme.dart';
import '../widgets/popover.dart';
import 'network_status.dart' show mdBitrate, mdClock;
import 'security_panel.dart' show MdSessionSecurity;
import 'session_state.dart';

Future<void> showMdConnectionInfo(
    BuildContext anchor, FFI ffi, MyDeskSessionState session,
    {bool centered = false}) {
  Widget content(BuildContext _) => _ConnectionInfo(ffi: ffi, session: session);
  if (centered) {
    return showDialog<void>(
      context: anchor,
      builder: (context) => Dialog(
        child: SizedBox(
          width: 320,
          child: SingleChildScrollView(child: content(context)),
        ),
      ),
    );
  }
  return showMdPopover<void>(
    anchor: anchor,
    alignLeft: true,
    width: 320,
    gap: 6,
    builder: content,
  );
}

Future<void> showMdNativeConnectionInfo(
  FFI ffi,
  MyDeskSessionState session, {
  required Future<({bool available, int? value})> Function(Map<String, Object?>)
      present,
  required Future<bool> Function(Map<String, Object?>) update,
  required Future<void> Function() fallback,
  required bool Function() current,
}) async {
  final (version, quality) = await (
    bind.mainGetVersion(),
    bind.sessionGetImageQuality(sessionId: ffi.sessionId),
  ).wait;
  if (!current()) return;

  Map<String, Object?> snapshot() {
    final data = ffi.qualityMonitorModel.data;
    if (mdNativeSessionCardsAvailable) {
      return _windowsConnectionInfo(ffi, session, quality ?? '', version);
    }
    final state = <String, Object?>{
      'title': tr('网络延时'),
      'items': [
        for (final (label, value) in [
          (tr('当前'), _ConnectionInfoState._ms(data.delay)),
          (tr('平均'), _ConnectionInfoState._ms(data.delayAvg)),
          (tr('最高'), _ConnectionInfoState._ms(data.delayMax)),
          ..._ConnectionInfoState._rows(ffi, session, quality ?? '', version),
        ])
          {'t': 'value', 'label': label, 'hint': value},
        {
          't': 'item',
          'id': 0,
          'label': tr('复制全部信息'),
          'enabled': true,
        },
      ],
    };
    return isMacOS ? mdMacConnectionInfoState(ffi, state) : state;
  }

  final initial = snapshot();
  var lastSent = isMacOS || isWindows ? jsonEncode(initial) : null;
  final answer = present(initial);
  final tick = Timer.periodic(const Duration(seconds: 1), (timer) {
    if (!current()) {
      timer.cancel();
      return;
    }
    final next = snapshot();
    final encoded = isMacOS || isWindows ? jsonEncode(next) : null;
    if (encoded != null && encoded == lastSent) return;
    lastSent = encoded;
    unawaited(update(next).then<void>((ok) {
      if (!ok && lastSent == encoded) lastSent = null;
    }));
  });
  final result = await answer.whenComplete(tick.cancel);
  if (!current()) return;
  if (!result.available) {
    await fallback();
  } else if (result.value == 0) {
    final data = ffi.qualityMonitorModel.data;
    final rows = _ConnectionInfoState._rows(ffi, session, quality ?? '', version);
    final text = _ConnectionInfoState._copyText(data, rows);
    final windows = mdNativeSessionCardsAvailable ? _windowsProtection(ffi) : null;
    await Clipboard.setData(ClipboardData(
      text: windows != null
          ? [
              text,
              for (final row in windows)
                '${row.label}: ${row.value}',
              _windowsFingerprint(ffi),
            ].join('\n')
          : isMacOS ? mdMacConnectionInfoCopyText(ffi, text) : text,
    ));
    if (current()) showToast(tr('已复制'));
  }
}

const _missing = '—';

String _informationValue(String? value) =>
    value == null || value.isEmpty || value == '-' ? _missing : value;

List<({String label, String value, String tone})> _windowsProtection(FFI ffi) {
  final security = MdSessionSecurity(ffi.id);
  final privacy = PrivacyModeState.find(ffi.id).value;
  final lock = bind.sessionGetToggleOptionSync(
      sessionId: ffi.sessionId, arg: 'lock-after-session-end');
  ({String label, String value, String tone}) setting(
      String label, bool value, bool available) =>
      (label: label,
       value: !available ? _missing : value ? tr('已开启') : tr('未开启'),
       tone: !available ? 'neutral' : value ? 'good' : 'warn');
  return [
    (
      label: tr('加密连接'),
      value: !security.valid ? _missing
          : security.lanUnverified ? security.summary
          : security.encrypted ? tr('已防护') : tr('未加密连接'),
      tone: !security.valid ? 'neutral' : security.trusted ? 'good' : 'warn',
    ),
    setting(tr('被控端防窥模式'), privacy.isNotEmpty,
        ffi.ffiModel.pi.features.privacyMode || privacy.isNotEmpty),
    setting(tr('远程结束后，被控端自动锁屏'), lock, security.valid),
  ];
}

String _windowsFingerprint(FFI ffi) {
  final security = MdSessionSecurity(ffi.id);
  final fingerprint = security.trusted ? security.fingerprint : '';
  return "${tr('对方身份指纹')}  ${_informationValue(fingerprint)}";
}

Map<String, Object?> _windowsConnectionInfo(
    FFI ffi, MyDeskSessionState session, String quality, String version) {
  final data = ffi.qualityMonitorModel.data;
  final security = MdSessionSecurity(ffi.id);
  final values = Map.fromEntries(_ConnectionInfoState._rows(ffi, session, quality, version)
      .map((row) => MapEntry(row.$1, row.$2)));
  return {
    'layout': 'connectionInfo',
    'title': security.valid ? security.summary : tr('网络延时'),
    'tone': !security.valid ? 'neutral' : security.trusted ? 'good' : 'warn',
    'transport': {
      'value': security.valid ? security.transport : _missing,
      'tone': security.trusted ? 'good' : 'neutral',
    },
    'latency': [
      for (final (label, value) in [
        (tr('当前'), data.delay),
        (tr('平均'), data.delayAvg),
        (tr('最高'), data.delayMax),
      ])
        {'label': label, 'value': _informationValue(_ConnectionInfoState._ms(value))},
    ],
    'details': [
      for (final label in [
        tr('帧率'), tr('丢包率'), tr('卡顿'), tr('带宽占用'), tr('编解码器'), tr('建立用时'),
      ])
        {'label': label, 'value': _informationValue(values[label])},
    ],
    'securityTitle': tr('安全状态'),
    'security': [
      for (final row in _windowsProtection(ffi))
        {'label': row.label, 'value': row.value, 'tone': row.tone},
    ],
    'fingerprint': _windowsFingerprint(ffi),
    'copy': tr('复制全部信息'),
  };
}

class _ConnectionInfo extends StatefulWidget {
  const _ConnectionInfo({required this.ffi, required this.session});

  final FFI ffi;
  final MyDeskSessionState session;

  @override
  State<_ConnectionInfo> createState() => _ConnectionInfoState();
}

class _ConnectionInfoState extends State<_ConnectionInfo> {
  Timer? _tick;
  String _localVersion = '';
  String _quality = '';

  FFI get ffi => widget.ffi;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    bind.mainGetVersion().then((v) {
      if (mounted) setState(() => _localVersion = v);
    });
    bind.sessionGetImageQuality(sessionId: ffi.sessionId).then((q) {
      if (mounted) setState(() => _quality = q ?? '');
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  static String _transport(FFI ffi) {
    final type = ConnectionTypeState.find(ffi.id);
    final stream = type.stream_type.value;
    if (stream.startsWith('LAN')) return tr('局域网直连');
    return type.direct.value == ConnectionType.strDirect
        ? tr('直连')
        : tr('安全中转连接');
  }

  static String _system(String platform) => switch (platform) {
        'Mac OS' => 'macOS',
        '' => tr('未知'),
        _ => platform,
      };

  static String _localSystem() {
    try {
      if (Platform.isMacOS) return 'macOS';
      if (Platform.isWindows) return 'Windows';
      if (Platform.isLinux) return 'Linux';
    } catch (_) {}
    return tr('未知');
  }

  static String _qualityLabel(String quality) => switch (quality) {
        'best' => tr('原画'),
        'balanced' => tr('自动'),
        'low' => tr('高清'),
        'custom' => tr('自定义'),
        _ => '-',
      };

  /// "23.4" → "23 ms"; empty or missing → "-".
  static String _ms(String? v, {bool unit = true}) {
    final n = double.tryParse(v ?? '');
    if (n == null) return '-';
    return unit ? '${n.round()} ms' : '${n.round()}';
  }

  static Widget _latency(BuildContext context, String value, String label,
          {bool big = false}) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(value,
                  style: TextStyle(
                      fontSize: big ? 26 : 18,
                      height: 1,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              const SizedBox(width: 3),
              Text('ms',
                  style: TextStyle(
                      fontSize: 11, color: MdColors.secondaryText(context))),
            ],
          ),
          const SizedBox(height: 3),
          Text(label,
              style: TextStyle(
                  fontSize: 11, color: MdColors.secondaryText(context))),
        ],
      );

  /// 「30 fps（接收 31 · 目标 60）」 once the breakdown is known.
  static String _fps(QualityMonitorData data, String fps) {
    String n(double? v) => v == null ? '-' : v.toStringAsFixed(0);
    if (data.decodedFps == null && data.receivedFps == null) {
      return fps.isEmpty ? '-' : '$fps fps';
    }
    final shown = data.decodedFps != null ? n(data.decodedFps) : fps;
    final detail = [
      if (data.receivedFps != null) tr('接收 {0}', [n(data.receivedFps)]),
      if (data.targetFps != null) tr('目标 {0}', [data.targetFps!]),
    ].join(' · ');
    return detail.isEmpty ? '$shown fps' : tr('{0} fps（{1}）', [shown, detail]);
  }

  /// 「近 1 分钟 2 次，最长 1.2 秒」; stalls of 0.5 s or more count.
  static String _freezes(QualityMonitorData data) {
    final count = data.freezeCount60s;
    if (count == null) return '-';
    if (count == 0) return tr('近 1 分钟无卡顿');
    final longest = ((data.longestFreezeMs60s ?? 0) / 1000).toStringAsFixed(1);
    return tr('近 1 分钟 {0} 次，最长 {1} 秒', [count, longest]);
  }

  static List<(String, String)> _rows(
      FFI ffi, MyDeskSessionState session, String quality, String version) {
    final data = ffi.qualityMonitorModel.data;
    final pi = ffi.ffiModel.pi;
    final security = MdSessionSecurity(ffi.id);
    final fps = (data.fps ?? '').trim();
    final codec = [
      if ((data.codecFormat ?? '').isNotEmpty) data.codecFormat!,
      if ((data.chroma ?? '').isNotEmpty && data.chroma != '-') data.chroma!,
      if (data.decoder == 'hw') tr('硬解'),
      if (data.decoder == 'sw') tr('软解'),
      if ((data.decoderBackend ?? '').isNotEmpty) data.decoderBackend!,
      if (data.cpuReadback == true) tr('经 CPU 回读'),
    ].join(' ');
    final frameDelay = double.tryParse(data.frameDelay ?? '');
    final total = data.timelineTotalMs;
    return [
      (tr('连接时间'), mdClock(session.elapsed.elapsed)),
      (tr('连接方式'), _transport(ffi)),
      (tr('加密通道'), security.encrypted ? tr('已加密') : tr('未加密')),
      if (security.lanUnverified) (tr('安全状态'), security.summary),
      (tr('帧率'), _fps(data, fps)),
      (
        tr('帧延时'),
        frameDelay == null ? '-' : '${frameDelay.toStringAsFixed(0)} ms'
      ),
      (tr('丢包率'), data.packetLoss ?? '-'),
      (tr('卡顿'), _freezes(data)),
      if (total != null) (tr('建立用时'), '$total ms'),
      (tr('带宽占用'), mdBitrate(data.speed)),
      (tr('编解码器'), codec.isEmpty ? '-' : codec),
      (tr('画质'), _qualityLabel(quality)),
      (tr('被控端系统'), _system(pi.platform)),
      (tr('客户端版本'), pi.version.isEmpty ? '-' : pi.version),
      (tr('控制端系统'), _localSystem()),
      (tr('控制端版本'), version.isEmpty ? '-' : version),
    ];
  }

  static String _copyText(
      QualityMonitorData data, List<(String, String)> rows) => [
        '${tr('网络延时')}: ${data.delay ?? '-'} ms '
            '(${tr('平均')} ${_ms(data.delayAvg)}, '
            '${tr('最高')} ${_ms(data.delayMax)})',
        for (final (k, v) in rows) '$k: $v',
        if (data.timelinePhases?.isNotEmpty == true)
          '${tr('建立过程')}: ${data.timelinePhases!.entries.map((e) => '${e.key} ${e.value} ms').join(', ')}',
      ].join('\n');

  @override
  Widget build(BuildContext context) {
    final data = ffi.qualityMonitorModel.data;
    final delay = data.delay;
    final rows = _rows(ffi, widget.session, _quality, _localVersion);
    return MdGlass(
      glass: mdGlassPlatform,
      radius: isMacOS ? 14 : 8,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: DefaultTextStyle(
        style: TextStyle(fontSize: 12, color: MdColors.primaryText(context)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Text(tr('网络延时'),
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600)),
              const Spacer(),
              InkWell(
                onTap: () {
                  final text = _copyText(data, rows);
                  Clipboard.setData(ClipboardData(text: text));
                  showToast(tr('已复制'));
                },
                child: Text(tr('复制全部信息'),
                    style:
                        const TextStyle(fontSize: 12, color: MdColors.accent)),
              ),
            ]),
            const SizedBox(height: 8),
            Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              _latency(context, delay ?? '-', tr('当前'), big: true),
              const SizedBox(width: 18),
              _latency(context, _ms(data.delayAvg, unit: false), tr('平均')),
              const SizedBox(width: 18),
              _latency(context, _ms(data.delayMax, unit: false), tr('最高')),
            ]),
            const SizedBox(height: 10),
            Divider(
                height: 1,
                color: MdColors.adaptive(
                    context, const Color(0x14000000), MdColors.darkBorder)),
            const SizedBox(height: 6),
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(children: [
                  SizedBox(
                    width: 84,
                    child: Text(k,
                        style:
                            TextStyle(color: MdColors.secondaryText(context))),
                  ),
                  Expanded(
                    child: Text(v,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontFeatures: [FontFeature.tabularFigures()])),
                  ),
                ]),
              ),
          ],
        ),
      ),
    );
  }
}
