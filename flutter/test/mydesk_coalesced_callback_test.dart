import 'package:flutter_hbb/mydesk/native/md_coalesced_callback.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reports the latest state once for a burst without a frame', () async {
    final reports = <int>[];
    var state = 0;
    final update = MdCoalescedCallback(() => reports.add(state));

    update.schedule();
    state = 1;
    update.schedule();
    await Future<void>.microtask(() {
      state = 2;
      update.schedule();
    });
    expect(reports, isEmpty);

    await Future<void>.delayed(Duration.zero);
    expect(reports, [2]);
  });

  test('a request during reporting schedules one follow-up', () async {
    var reports = 0;
    late final MdCoalescedCallback update;
    update = MdCoalescedCallback(() {
      reports++;
      if (reports == 1) {
        update.schedule();
        update.schedule();
      }
    });

    update.schedule();
    await Future<void>.delayed(Duration.zero);
    expect(reports, 1);

    await Future<void>.delayed(Duration.zero);
    expect(reports, 2);
  });
}
