import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/mydesk/native/md_ui_style_state.dart';
import 'package:flutter_test/flutter_test.dart';

String catalog({int classic = 101, String selected = 'gallery'}) => jsonEncode({
  'option': 'md-ui-style',
  'selected': selected,
  'choices': [
    for (final item in [('classic', classic), ('gallery', 102), ('third', 103)])
      {
        'id': item.$1,
        'action': item.$2,
        'label': item.$1,
        'switchLabel': item.$1,
      },
  ],
});

void main() {
  test('labels follow locale while style and command IDs stay stable', () async {
    var locale = 'en';
    var saved = 'gallery';
    MdUiStyleState launch() => MdUiStyleState(
      read: () => catalog(selected: saved),
      save: (id) async => saved = id,
      translate: (label) => '$locale:$label',
    )..load();
    final styles = launch();
    expect(styles.menu.map((m) => m['id']), [101, 103]);
    locale = 'zhTW';
    expect(styles.menu.first['label'], 'zhTW:classic');
    await styles.select('third');
    expect(styles.options.last, ('third', 'zhTW:third'));
    expect(launch().menu.map((m) => m['id']), [101, 102]);
  });

  test('malformed and ambiguous catalogs keep the original shell', () {
    for (final raw in [
      '',
      '{}',
      catalog(classic: 102),
      catalog(classic: 1),
      catalog(selected: 'unknown'),
    ]) {
      final state = MdUiStyleState(
        translate: (s) => s,
        read: () => raw,
        save: (_) async => fail('unexpected write'),
      )..load();
      expect(state.selected, isNull);
      expect(state.target(101), isNull);
    }
  });

  test(
    'one confirmed write, no duplicate action or optimistic rebuild',
    () async {
      final write = Completer<String>();
      final writes = <String>[];
      final state = MdUiStyleState(
        translate: (s) => s,
        read: catalog,
        save: (id) {
          writes.add(id);
          return write.future;
        },
      )..load();
      var changes = 0;
      state.addListener(() => changes++);
      expect(state.target(102), isNull);
      expect(state.target(103), 'third');
      await state.select('bad');
      await state.select('gallery');
      final pending = state.select('classic');
      await state.select('classic');
      expect(state.selected, 'gallery');
      expect(changes, 0);
      write.complete('classic');
      await pending;
      expect(writes, ['classic']);
      expect(changes, 1);
      expect(state.target(101), isNull);
      expect(state.target(102), 'gallery');
    },
  );

  test(
    'failed preference writes leave the old UI intact and allow retry',
    () async {
      var saved = 'gallery';
      final state = MdUiStyleState(
        translate: (s) => s,
        read: catalog,
        save: (_) async => saved,
      )..load();
      await expectLater(state.select('classic'), throwsStateError);
      expect(state.selected, 'gallery');
      saved = 'classic';
      await state.select('classic');
      expect(state.selected, 'classic');
    },
  );
}
