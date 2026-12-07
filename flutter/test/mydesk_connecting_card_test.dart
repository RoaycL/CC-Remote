import 'package:flutter/material.dart';
import 'package:flutter_hbb/mydesk/remote/connecting_card.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Windows connection steps use the same font without overlapping',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: MdConnectingCard(stage: MdConnectingStage.connecting),
    ));

    final initializing = find.text('初始化连接');
    final connecting = find.text('建立服务器连接');
    final initialStyle = tester.widget<Text>(initializing).style!;

    await tester.pump(const Duration(milliseconds: 500));

    expect(initializing, findsNothing);
    final nextStyle = tester.widget<Text>(connecting).style!;
    expect(nextStyle.fontFamily, isNotNull);
    expect(nextStyle.fontFamily, initialStyle.fontFamily);
    expect(nextStyle.fontWeight, initialStyle.fontWeight);
    expect(nextStyle.fontSize, initialStyle.fontSize);
    await tester.pumpWidget(const SizedBox());
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
