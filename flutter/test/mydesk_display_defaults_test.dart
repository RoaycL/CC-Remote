import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/settings/settings_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  final userDefaults = <String, String>{};
  bool failPresetWrite = false;

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;

  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) =>
      userDefaults[key] ?? '';

  @override
  Future<void> mainSetUserDefaultOption(
      {required String key, required String value, dynamic hint}) async {
    if (key == kOptionImageQuality && failPresetWrite) return;
    userDefaults[key] = value;
  }
}

void main() {
  final settings = MdSettings.instance;
  late _Binding binding;

  setUp(() {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
  });

  test('default quality and frame rate persist independently', () async {
    await Future.wait([
      settings.setDefaultQuality(kRemoteImageQualityCustom, 60),
      settings.setDefaultFrameRate(144),
    ]);
    expect(binding.userDefaults, {
      kOptionImageQuality: kRemoteImageQualityCustom,
      MdSettings.qualityRatioKey: '60',
      MdSettings.frameRateKey: '144',
    });

    await settings.setDefaultQuality(kRemoteImageQualityBalanced, null);
    expect(
        binding.userDefaults[kOptionImageQuality], kRemoteImageQualityBalanced);
    expect(binding.userDefaults[MdSettings.frameRateKey], '144');
  });

  test('a failed preset write preserves the previous preset and ratio',
      () async {
    binding.userDefaults[kOptionImageQuality] = kRemoteImageQualityBest;
    binding.userDefaults[MdSettings.qualityRatioKey] = '50';
    binding.failPresetWrite = true;

    await expectLater(settings.setDefaultQuality(kRemoteImageQualityCustom, 35),
        throwsStateError);
    expect(binding.userDefaults[kOptionImageQuality], kRemoteImageQualityBest);
    expect(binding.userDefaults[MdSettings.qualityRatioKey], '50');
  });
}
