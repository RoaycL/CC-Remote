import 'package:flutter_hbb/common.dart' show versionCmp;
import 'package:flutter_hbb/consts.dart'
    show kDefaultFps, kMaxMoreQuality, kMaxQuality, kMinFps;
import 'package:flutter_hbb/models/model.dart' show FFI;
import 'package:flutter_hbb/models/platform_model.dart' show bind;

import '../i18n/i18n.dart';
import '../remote/quality_presets.dart';

typedef PresentWindowsQuality = Future<int?> Function(
    Map<String, Object?> state,
    {Map<String, Object?> Function()? metrics});

// The MyDesk release overlay raises the session cap to 144 fps.
const _frameRates = [30, 60, 90, 144];
const _fpsOption = 'custom-fps';

int? _validSavedFps(String? option) {
  final fps = int.tryParse(option ?? '');
  return fps != null && fps >= kMinFps && fps <= _frameRates.last ? fps : null;
}

String _text((String, String, String) value) => switch (MdI18n.current) {
      MdLang.zhCN => value.$1,
      MdLang.zhTW => value.$2,
      MdLang.en => value.$3,
    };

Future<void> mdShowWindowsFullscreenQuality(
    FFI ffi, bool Function() current, PresentWindowsQuality present) async {
  final sid = ffi.sessionId;
  final (quality, custom, fpsOption, publicServer) = await (
    bind.sessionGetImageQuality(sessionId: sid),
    bind.sessionGetCustomImageQuality(sessionId: sid),
    bind.sessionGetOption(sessionId: sid, arg: _fpsOption),
    bind.mainIsUsingPublicServer(),
  ).wait;
  if (!current() || quality == null) return;

  bool supports(String version, bool isPublicServer) =>
      (!isPublicServer || ffi.ffiModel.direct == true) &&
      versionCmp(ffi.ffiModel.pi.version, version) >= 0;
  bool supportsQuality(int? ratio, bool isPublicServer) =>
      ratio == null ||
      ratio <= kMaxQuality ||
      (ratio <= kMaxMoreQuality && supports('1.2.2', isPublicServer));

  final canSetFps = supports('1.2.0', publicServer);
  final fps =
      (canSetFps ? _validSavedFps(fpsOption) : null) ?? kDefaultFps.toInt();
  final qualityOption = MdQualityPreset.selection(quality, custom?.firstOrNull);
  const qualityTiers = MdQualityPreset.values;

  final connectionLimit = _text((
    '当前连接限 30 帧',
    '目前連線限 30 幀',
    'This connection is limited to 30 fps',
  ));
  final bitrateUnsupported = _text((
    '此画质需要 1.2.2 或更新的对端及直连或私有服务器',
    '此畫質需要 1.2.2 或更新的對端及直連或私人伺服器',
    'Requires a 1.2.2+ peer and a direct or private-server connection',
  ));

  Map<String, Object?> metrics() {
    final data = ffi.qualityMonitorModel.data;
    final delay = int.tryParse(data.delay ?? '');
    final direct = ffi.ffiModel.direct;
    return {
      'metrics': [
        {
          'label': _text(('延迟', '延遲', 'Latency')),
          'value': delay == null || delay < 0 ? null : tr('{0} ms', [delay]),
        },
        {'label': tr('帧率'), 'value': data.fps},
        {'label': tr('丢包'), 'value': data.packetLoss ?? '?'},
      ],
      'summary': [
        if (direct != null) tr(direct ? '直连' : '中继'),
        if (data.codecFormat?.isNotEmpty == true) data.codecFormat!,
      ].join(' · '),
    };
  }

  final picked = await present({
    'layout': 'quality',
    'title': tr('画质'),
    'qualityHelp': _text((
      '码率跟着画质走，选「自动」时按网速调整',
      '位元率跟著畫質走，選「自動」時按網速調整',
      'Bitrate follows quality. Auto adapts to your network.',
    )),
    'qualityHelpDetail': _text((
      '标注为 4K 参考码率，实际码率随会话变化。',
      '標示為 4K 參考位元率，實際位元率隨連線變化。',
      'Labels show 4K reference bitrates. Actual bitrate varies by session.',
    )),
    'fpsNote': !canSetFps
        ? connectionLimit
        : !_frameRates.contains(fps)
            ? _text(('当前上限 $fps 帧', '目前上限 $fps 幀', 'Current limit: $fps fps'))
            : '',
    'items': [
      {
        't': 'sub',
        'label': tr('画质'),
        'children': [
          for (final (id, tier) in qualityTiers.indexed)
            {
              't': 'item',
              'id': id,
              'label': tier.label,
              'subtitle': tier.subtitle,
              'enabled': supportsQuality(tier.ratio, publicServer),
              if (!supportsQuality(tier.ratio, publicServer))
                'hint': bitrateUnsupported,
              'checked': qualityOption == tier.option &&
                  supportsQuality(tier.ratio, publicServer),
            },
        ],
      },
      {
        't': 'sub',
        'label': tr('帧率'),
        'children': [
          for (final (index, value) in _frameRates.indexed)
            {
              't': 'item',
              'id': qualityTiers.length + index,
              'label': '$value',
              'checked': fps == value,
              'enabled': canSetFps,
              if (!canSetFps) 'hint': connectionLimit,
            },
        ],
      },
    ],
    ...metrics(),
  }, metrics: metrics);

  if (!current() ||
      picked == null ||
      picked < 0 ||
      picked >= qualityTiers.length + _frameRates.length) {
    return;
  }
  final livePublicServer = await bind.mainIsUsingPublicServer();
  if (!current()) return;
  if (picked >= qualityTiers.length) {
    final value = _frameRates[picked - qualityTiers.length];
    if (supports('1.2.0', livePublicServer)) {
      await bind.sessionSetCustomFps(sessionId: sid, fps: value);
    }
    return;
  }
  final (preset, ratio) = qualityTiers[picked].option;
  if (ratio != null) {
    if (supportsQuality(ratio, livePublicServer)) {
      await bind.sessionSetCustomImageQuality(sessionId: sid, value: ratio);
    }
    return;
  }
  await bind.sessionSetImageQuality(sessionId: sid, value: preset);
  if (!current()) return;

  // Auto resets the active cap to 30 while retaining the saved FPS.
  final savedFps = _validSavedFps(
      await bind.sessionGetOption(sessionId: sid, arg: _fpsOption));
  if (current() &&
      savedFps != null &&
      savedFps != kDefaultFps &&
      supports('1.2.0', livePublicServer)) {
    await bind.sessionSetCustomFps(sessionId: sid, fps: savedFps);
  }
}
