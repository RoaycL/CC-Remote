import 'dart:io';

import 'package:flutter_hbb/models/file_model.dart';
import 'package:path/path.dart' as path;

SelectedItems localDropItems(Iterable<String> paths, {required bool windows}) {
  final items = SelectedItems(isLocal: true);
  for (final source in paths.toSet()) {
    if (!path.isAbsolute(source) || path.rootPrefix(source) == source) continue;
    final name = path.basename(source);
    if (name == '.' || name == '..' || !PathUtil.validName(name, windows)) {
      continue;
    }
    final stat = FileStat.statSync(source);
    final directory = stat.type == FileSystemEntityType.directory;
    if (!directory && stat.type != FileSystemEntityType.file) continue;
    items.add(Entry()
      ..name = name
      ..path = source
      ..entryType = directory ? 1 : 4
      ..size = directory ? 0 : stat.size);
  }
  return items;
}

Future<void> uploadLocalDrop(FileModel model, Iterable<String> paths) async {
  final target = model.remoteController.directoryData();
  final destination = target.directory.path;
  final windows = target.options.isWindows;
  if (destination.isEmpty || (windows && destination == '/')) {
    throw StateError('Remote directory is unavailable');
  }
  final items = localDropItems(paths, windows: windows);
  if (items.items.isEmpty) throw StateError('No usable files in drop');
  await model.localController.sendFiles(items, target);
}
