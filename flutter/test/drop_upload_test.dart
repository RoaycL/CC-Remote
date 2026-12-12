import 'dart:io';

import 'package:flutter_hbb/mydesk/remote/local_drop.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('desktop drops keep local paths, names and file or folder type', () {
    final dir = Directory.systemTemp.createTempSync('cc-drop-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/测试 file.txt')..writeAsStringSync('abc');
    final folder = Directory('${dir.path}/subfolder')..createSync();
    final selection = localDropItems(
        [file.path, folder.path, file.path, '${dir.path}/missing'],
        windows: true);
    expect(selection.isLocal, isTrue);
    expect(selection.items.map((item) => item.path), [file.path, folder.path]);
    expect(selection.items.first.name, '测试 file.txt');
    expect(selection.items.first.size, 3);
    expect(selection.items.first.isDirectory, isFalse);
    expect(selection.items.last.isDirectory, isTrue);
  });
}
