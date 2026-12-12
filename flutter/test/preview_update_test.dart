import 'package:flutter_hbb/mydesk/updater/preview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Map release(int build, String suffix) => {
        'prerelease': true,
        'draft': false,
        'tag_name': 'preview-native-core-$build',
        'assets': [
          {'name': 'CC-Remote-1.5.5-$build-$suffix', 'state': 'uploaded'}
        ],
      };
  const win = 'x86_64-windows-setup.exe';
  const mac = 'aarch64.dmg';

  test('manual check offers a preview only above the stable update', () {
    final releases = [release(125, win)];
    for (final stable in ['1.5.5+125', '1.5.6+1']) {
      expect(latestPreview(releases, '1.5.5+123', macOS: false, stable: stable),
          isNull);
    }
    expect(
        latestPreview(releases, '1.5.5+123', macOS: false, stable: '1.5.5+124')
            ?.version,
        '1.5.5+125');
  });

  test('offers only a newer published preview for the chosen platform', () {
    final releases = [
      release(123, win),
      release(119, mac),
      release(99, win),
      release(127, win)..['draft'] = true,
      release(128, win)..['prerelease'] = false,
      release(129, win)..['tag_name'] = 'preview-other-129',
    ];
    expect(latestPreview(releases, '1.5.5+98', macOS: false)?.page.toString(),
        'https://github.com/RoaycL/CC-Remote/releases/tag/preview-native-core-123');
    expect(latestPreview(releases, '1.5.5+118', macOS: true)?.version,
        '1.5.5+119');
    expect(latestPreview(releases, '1.5.5+119', macOS: true), isNull);
    expect(latestPreview(releases, '1.5.6+1', macOS: false), isNull);
  });
}
