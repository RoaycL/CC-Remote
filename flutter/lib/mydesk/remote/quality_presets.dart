import 'package:flutter_hbb/consts.dart'
    show
        kRemoteImageQualityBalanced,
        kRemoteImageQualityCustom,
        kRemoteImageQualityLow;

import '../i18n/i18n.dart';

// The encoder scales the 5 Mbps 4K reference by quality / 50.
enum MdQualityPreset {
  auto(('自动', '自動', 'Auto'), null),
  smooth(('流畅', '流暢', 'Smooth'), 20, '2M'),
  standard(('标准', '標準', 'Standard'), 50, '5M'),
  hd(('高清', '高清', 'HD'), 100, '10M'),
  ultraHd(('超清', '超清', 'Ultra HD'), 200, '20M'),
  original(('原画', '原畫', 'Original'), 500, '50M');

  const MdQualityPreset(this._label, this.ratio, [this._bitrate]);

  final (String, String, String) _label;
  final int? ratio;
  final String? _bitrate;

  (String, int?) get option => (
        ratio == null ? kRemoteImageQualityBalanced : kRemoteImageQualityCustom,
        ratio,
      );

  // Keep the Smooth selection for existing profiles saved with the Low preset.
  static (String, int?) selection(String mode, int? customRatio) =>
      switch (mode) {
        kRemoteImageQualityLow => smooth.option,
        kRemoteImageQualityCustom => (mode, customRatio),
        _ => (mode, null),
      };

  String get label => _text(_label);
  String get subtitle => _bitrate ?? _text(('随网络', '隨網路', 'Network'));

  static String _text((String, String, String) value) =>
      switch (MdI18n.current) {
        MdLang.zhCN => value.$1,
        MdLang.zhTW => value.$2,
        MdLang.en => value.$3,
      };
}
