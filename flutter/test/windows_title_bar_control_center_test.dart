import 'package:flutter/material.dart';
import 'package:flutter_hbb/mydesk/remote/control_center_menu.dart';
import 'package:flutter_hbb/mydesk/remote/session_state.dart';
import 'package:flutter_test/flutter_test.dart';

class _WaitingSession extends Fake implements MyDeskSessionState {}

void main() {
  testWidgets('title bar keeps session actions and exit before the first frame',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    final session = _WaitingSession();
    final calls = <String>[];
    for (final exit in [false, true]) {
      await showMdTitleBarControlCenter(
        context,
        null,
        session,
        current: () => true,
        extra: [('New connection', () => calls.add('new'), false)],
        onExit: () => calls.add('exit'),
        present: (items) async {
          final item = items.singleWhere((item) => exit
              ? item['destructive'] == true
              : item['label'] == 'New connection');
          return item['id'] as int;
        },
      );
    }
    expect(calls, ['new', 'exit']);
  });
}
