import 'package:flutter/material.dart';
import 'package:flutter_hbb/mydesk/native/md_remote_chrome.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const frame = Rect.fromLTWH(-1600, 100, 1616, 950);
  const viewport = Size(1600, 900);

  test('fits a 4:3 desktop inside the native frame without side bars', () {
    expect(mdAdaptiveRemoteFrame(frame, viewport, const Size(1024, 768)),
        const Rect.fromLTWH(-1400, 100, 1216, 950));
  });

  test('keeps native borders for portrait and ultrawide desktops', () {
    expect(mdAdaptiveRemoteFrame(frame, viewport, const Size(900, 1600)),
        const Rect.fromLTWH(-1053, 100, 522, 950));
    expect(mdAdaptiveRemoteFrame(frame, viewport, const Size(3200, 1200)),
        const Rect.fromLTWH(-1600, 250, 1616, 650));
  });

  test('skips matching or unavailable viewports', () {
    expect(mdAdaptiveRemoteFrame(frame, viewport, const Size(1920, 1080)), isNull);
    expect(mdAdaptiveRemoteFrame(frame, Size.zero, const Size(800, 600)), isNull);
  });
}
