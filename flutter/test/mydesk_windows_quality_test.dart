import 'dart:typed_data';

import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart' show platformFFI;
import 'package:flutter_hbb/mydesk/i18n/i18n.dart' show MdI18n, MdLang, tr;
import 'package:flutter_hbb/mydesk/native/md_windows_remote_quality.dart';
import 'package:flutter_hbb/mydesk/remote/quality_presets.dart';
import 'package:flutter_hbb/mydesk/settings/settings_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  String? savedFps = '144';
  bool publicServer = false;
  final writes = <Object>[];
  final userDefaults = <String, String>{};

  @override
  Future<String?> sessionGetImageQuality(
          {required UuidValue sessionId, dynamic hint}) async =>
      userDefaults[kOptionImageQuality] ?? kRemoteImageQualityCustom;

  @override
  Future<Int32List?> sessionGetCustomImageQuality(
          {required UuidValue sessionId, dynamic hint}) async =>
      Int32List.fromList(
          [int.parse(userDefaults[MdSettings.qualityRatioKey] ?? '100')]);

  @override
  Future<String?> sessionGetOption(
          {required UuidValue sessionId,
          required String arg,
          dynamic hint}) async =>
      arg == 'custom-fps' ? savedFps : null;

  @override
  Future<bool> mainIsUsingPublicServer({dynamic hint}) async => publicServer;

  @override
  int versionToNumber({required String v, dynamic hint}) =>
      v.split('.').fold(0, (result, part) => result * 1000 + int.parse(part));

  @override
  Future<void> sessionSetImageQuality(
      {required UuidValue sessionId,
      required String value,
      dynamic hint}) async {
    writes.add((value, null));
  }

  @override
  Future<void> sessionSetCustomImageQuality(
      {required UuidValue sessionId, required int value, dynamic hint}) async {
    writes.add((kRemoteImageQualityCustom, value));
  }

  @override
  Future<void> sessionSetCustomFps(
      {required UuidValue sessionId, required int fps, dynamic hint}) async {
    writes.add(fps);
  }

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;

  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) =>
      userDefaults[key] ?? '';

  @override
  Future<void> mainSetUserDefaultOption(
      {required String key, required String value, dynamic hint}) async {
    userDefaults[key] = value;
  }
}

class _Ffi extends Fake implements FFI {
  _Ffi({bool direct = true, String version = '1.2.2'})
      : ffiModel = _FfiModel(direct, version);

  @override
  final sessionId = const Uuid().v4obj();
  @override
  final FfiModel ffiModel;
  @override
  late final qualityMonitorModel = QualityMonitorModel(WeakReference(this));
}

class _FfiModel extends Fake implements FfiModel {
  _FfiModel(this.direct, String version) {
    pi.version = version;
  }

  @override
  final bool direct;
  @override
  final pi = PeerInfo();
}

Map<String, Object?> _row(Object? rows, String label) =>
    (rows as List).cast<Map<String, Object?>>().singleWhere(
          (row) => row['label'] == label,
        );

void main() {
  late _Binding binding;
  setUp(() {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    MdI18n.override = MdLang.en;
  });
  tearDown(() => MdI18n.override = null);

  test('144 fps can be selected on eligible sessions', () async {
    for (final (publicServer, direct, version, allowed) in [
      (true, true, '1.2.0', true),
      (false, false, '1.2.0', true),
      (true, false, '1.2.2', false),
      (false, true, '1.1.9', false),
    ]) {
      binding.publicServer = publicServer;
      await mdShowWindowsFullscreenQuality(
        _Ffi(direct: direct, version: version),
        () => true,
        (state, {metrics}) async {
          final rates = _row(state['items'], tr('帧率'));
          final rate = _row(rates['children'], '144');
          expect(rate['enabled'], allowed);
          expect(rate['checked'], allowed);
          return rate['id'] as int;
        },
      );
      expect(binding.writes, [if (allowed) 144]);
      binding.writes.clear();
    }
  });

  test('opening and canceling shows live packet loss without writes', () async {
    final ffi = _Ffi();
    await mdShowWindowsFullscreenQuality(ffi, () => true, (state,
        {metrics}) async {
      expect(binding.writes, isEmpty);
      expect(_row(state['metrics'], tr('丢包'))['value'], '?');
      for (final (loss, visible) in [
        ('2.5%', '2.5%'),
        ('0.0%', '0.0%'),
        ('', '?')
      ]) {
        ffi.qualityMonitorModel.updateQualityStatus({'packet_loss': loss});
        expect(_row(metrics!()['metrics'], tr('丢包'))['value'], visible);
      }
      return -1;
    });
    expect(binding.writes, isEmpty);
  });

  test('Auto restores a saved cap other than 30 fps', () async {
    for (final fps in [5, 29, 30, 144, null]) {
      binding.savedFps = fps == 144 ? '90' : fps?.toString();
      await mdShowWindowsFullscreenQuality(_Ffi(), () => true, (state,
          {metrics}) async {
        binding.savedFps = fps?.toString();
        final quality = _row(state['items'], tr('画质'));
        return _row(quality['children'], 'Auto')['id'] as int;
      });
      expect(binding.writes, [
        (kRemoteImageQualityBalanced, null),
        if (fps != null && fps != 30) fps,
      ]);
      binding.writes.clear();
    }
  });

  test('settings defaults and session selections use the same quality codes',
      () async {
    binding.savedFps = '30';
    binding.userDefaults[MdSettings.qualityRatioKey] = '60';
    for (final (label, mode, ratio) in [
      ('Auto', kRemoteImageQualityBalanced, null),
      ('Smooth', kRemoteImageQualityCustom, 20),
      ('Standard', kRemoteImageQualityCustom, 50),
      ('HD', kRemoteImageQualityCustom, 100),
      ('Ultra HD', kRemoteImageQualityCustom, 200),
      ('Original', kRemoteImageQualityCustom, 500),
    ]) {
      final preset =
          MdQualityPreset.values.singleWhere((preset) => preset.label == label);
      await MdSettings.instance
          .setDefaultQuality(preset.option.$1, preset.option.$2);
      expect(binding.userDefaults[kOptionImageQuality], mode);
      expect(binding.userDefaults[MdSettings.qualityRatioKey],
          ratio?.toString() ?? '60');

      await mdShowWindowsFullscreenQuality(_Ffi(), () => true, (state,
          {metrics}) async {
        final quality = _row(state['items'], tr('画质'));
        final item = _row(quality['children'], label);
        expect(item['checked'], isTrue);
        return item['id'] as int;
      });
      expect(binding.writes, [(mode, ratio)]);
      binding.writes.clear();
    }
  });
}
