import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/mydesk/theme.dart';
import 'package:flutter_hbb/mydesk/widgets/device_platform_badge.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final entry in {'Mac OS': 'apple', 'Windows': 'windows'}.entries) {
    testWidgets('${entry.key} uses the same logo in both device views',
        (tester) async {
      final peer = Peer.fromJson({'platform': entry.key})..online = true;

      Future<void> showBadge({bool inList = false, bool local = false}) async {
        await tester.pumpWidget(MaterialApp(
          home: Center(
            child: MdDevicePlatformBadge(
              peer: peer,
              inList: inList,
              local: local,
            ),
          ),
        ));
        await tester.pumpAndSettle();
      }

      void checkBadge(double tileSize, double iconSize, Color color) {
        final glyph = tester.widget<SvgPicture>(find.byType(SvgPicture));
        final loader = glyph.bytesLoader as SvgAssetLoader;
        expect(loader.assetName,
            'assets/mydesk_icons/cc-platform-${entry.value}.svg');
        expect(glyph.width, iconSize);
        expect(glyph.height, iconSize);
        final tile = find.descendant(
          of: find.byType(MdDevicePlatformBadge),
          matching: find.byType(Container),
        );
        expect(tester.getSize(tile), Size.square(tileSize));
        final decoration =
            tester.widget<Container>(tile).decoration as BoxDecoration;
        expect(decoration.color, color);
        expect(tester.takeException(), isNull);
      }

      await showBadge();
      checkBadge(18, 12, MdColors.accent);
      peer.online = false;
      await showBadge(inList: true);
      checkBadge(22, 14, MdColors.offlineTile);
      await showBadge(inList: true, local: true);
      checkBadge(22, 14, MdColors.accent);
    });
  }
}
