import 'dart:typed_data';

import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart' show platformFFI;
import 'package:flutter_hbb/mydesk/i18n/i18n.dart' show tr;
import 'package:flutter_hbb/mydesk/native/md_macos_session_panels.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  int savedFps = 144;
  bool publicServer = false;
  final writes = <Object>[];

  @override
  Future<String?> sessionGetImageQuality(
          {required UuidValue sessionId, dynamic hint}) async =>
      kRemoteImageQualityCustom;

  @override
  Future<Int32List?> sessionGetCustomImageQuality(
          {required UuidValue sessionId, dynamic hint}) async =>
      Int32List.fromList([100]);

  @override
  Future<String?> sessionGetOption(
          {required UuidValue sessionId,
          required String arg,
          dynamic hint}) async =>
      arg == 'custom-fps' ? '$savedFps' : null;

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
    writes.add(value);
  }

  @override
  Future<void> sessionSetCustomFps(
      {required UuidValue sessionId, required int fps, dynamic hint}) async {
    writes.add(fps);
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
  });

  test('144 fps follows the session version and connection rules', () async {
    for (final (publicServer, direct, version, allowed) in [
      (true, true, '1.2.0', true),
      (false, false, '1.2.0', true),
      (true, false, '1.2.2', false),
      (false, true, '1.1.9', false),
    ]) {
      binding.publicServer = publicServer;
      binding.writes.clear();
      await showMdMacFullscreenQuality(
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
    }
  });

  test('the live packet loss tile updates without writing session options',
      () async {
    final ffi = _Ffi();
    await showMdMacFullscreenQuality(ffi, () => true, (state, {metrics}) async {
      final loss = tr('丢包');
      expect(_row(state['metrics'], loss)['value'], '—');
      ffi.qualityMonitorModel.updateQualityStatus({'packet_loss': '0.0%'});
      expect(_row(metrics!()['metrics'], loss)['value'], '0.0%');
      return -1;
    });
    expect(binding.writes, isEmpty);
  });

  test('Auto restores the latest saved FPS above and below 30', () async {
    for (final fps in [5, 29, 30, 144]) {
      binding.savedFps = 90;
      binding.writes.clear();
      await showMdMacFullscreenQuality(_Ffi(), () => true, (state,
          {metrics}) async {
        binding.savedFps = fps;
        final quality = _row(state['items'], tr('画质'));
        return _row(quality['children'], tr('自动'))['id'] as int;
      });
      expect(binding.writes, [kRemoteImageQualityBalanced, if (fps != 30) fps]);
    }
  });
}
