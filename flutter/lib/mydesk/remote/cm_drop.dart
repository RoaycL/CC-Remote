import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';

import '../../common.dart' show showToast;
import '../../models/platform_model.dart';
import '../../models/server_model.dart';
import '../i18n/i18n.dart';

/// UU 把文件拖到这儿，即可发送给主控端: files dropped on the connection
/// window go to the controller of the selected connection, which pulls them
/// into its Downloads folder.
class MdCmDrop extends StatefulWidget {
  const MdCmDrop({super.key, required this.model, required this.child});

  final ServerModel model;
  final Widget child;

  @override
  State<MdCmDrop> createState() => _MdCmDropState();
}

class _MdCmDropState extends State<MdCmDrop> {
  bool _hover = false;

  Client? get _target {
    final clients = widget.model.clients;
    final selected = widget.model.tabController.state.value.selected;
    final client = selected >= 0 && selected < clients.length
        ? clients[selected]
        : null;
    if (client != null && _accepts(client)) return client;
    // The hidden file connection of a drop may be the selected tab.
    for (final c in clients) {
      if (_accepts(c)) return c;
    }
    return null;
  }

  bool _accepts(Client c) =>
      c.authorized &&
      !c.disconnected &&
      c.file &&
      c.type_() == ClientType.remote;

  void _drop(DropDoneDetails details) {
    setState(() => _hover = false);
    final target = _target;
    if (target == null) {
      showToast(tr('无法进行文件传输'));
      return;
    }
    final files = <Map<String, Object>>[];
    for (final f in details.files) {
      final path = f.path;
      if (path.isEmpty) continue;
      final dir = FileSystemEntity.isDirectorySync(path);
      var size = 0;
      if (!dir) {
        try {
          size = File(path).lengthSync();
        } catch (_) {}
      }
      files.add({
        'path': path,
        'name': f.name.isNotEmpty ? f.name : path.split(RegExp(r'[\\/]')).last,
        'dir': dir,
        'size': size,
      });
    }
    if (files.isEmpty) return;
    bind.mainSetCommon(
        key: 'md-file-offer',
        value: jsonEncode({'conn': target.id, 'files': files}));
    showToast(tr('正在发送 {0} 个文件到「{1}」', ['${files.length}', target.name]));
  }

  @override
  Widget build(BuildContext context) => DropTarget(
        onDragEntered: (_) {
          if (_target != null) setState(() => _hover = true);
        },
        onDragExited: (_) => setState(() => _hover = false),
        onDragDone: _drop,
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            widget.child,
            if (_hover)
              Positioned.fill(
                child: IgnorePointer(
                  child: Container(
                    margin: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xf2eef4ff),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: const Color(0xff2f6bff), width: 1.5),
                    ),
                    alignment: Alignment.center,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.upload_rounded,
                            size: 40, color: Color(0xff2f6bff)),
                        const SizedBox(height: 8),
                        Text(
                          tr('把文件拖到这儿，即可发送给主控端'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              fontSize: 13,
                              color: Color(0xff1f2329),
                              decoration: TextDecoration.none),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
}
