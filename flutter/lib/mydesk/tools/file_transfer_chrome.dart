// 文件传输 window chrome in UU's layout: a header with the two machine names
// (本机 / 远端) and the 发送 buttons between them, and a 传输列表 table at the
// bottom (名称 / 状态 / 大小 / 发送路径 / 接收路径 / 操作). The two file
// panes in between stay upstream's FileManagerView.
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show readableFileSize, isMacOS;
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

import '../i18n/i18n.dart';
import '../remote/session_state.dart' show myDeskDeviceName;
import '../theme.dart';

const _border = Color(0xFFE4E4E4);
// macOS values are measured from UU Mac's 文件传输 window (4.50): #EDEDED
// window, 24 pt outer margin, 26 pt between the panes and the 传输列表 card,
// panes white with a 1 pt #E5E5E5 line and 3 pt corners.
final Color mdTransferPageBg =
    isMacOS ? const Color(0xFFEDEDED) : const Color(0xFFF2F4F8);
final EdgeInsets mdTransferPagePadding = isMacOS
    ? const EdgeInsets.fromLTRB(24, 10, 24, 24)
    : const EdgeInsets.fromLTRB(20, 12, 20, 16);
final double mdTransferPaneGap = isMacOS ? 26 : 24;

class MdTransferHeader extends StatelessWidget {
  const MdTransferHeader({super.key, required this.ffi, required this.id});

  final FFI ffi;
  final String id;

  FileModel get model => ffi.fileModel;

  // UU Mac: 36x20 tags, 本机 #D1D1D1 / #505050, 远端 #CBE3D3 / #47594D.
  static Widget _tag(String text, Color bg, Color fg) => Container(
        height: isMacOS ? 20 : null,
        alignment: isMacOS ? Alignment.center : null,
        padding: EdgeInsets.symmetric(horizontal: 6, vertical: isMacOS ? 0 : 2),
        decoration:
            BoxDecoration(color: bg, borderRadius: BorderRadius.circular(3)),
        child: Text(text, style: TextStyle(fontSize: 12, color: fg)),
      );

  static Widget _name(String name) => Flexible(
        child: Text(name,
            overflow: TextOverflow.ellipsis,
            // UU Mac: 20 pt medium black; Windows 24 bold.
            style: TextStyle(
                fontSize: isMacOS ? 20 : 24,
                fontWeight: isMacOS ? FontWeight.w500 : FontWeight.w700,
                color: isMacOS ? Colors.black : MdColors.textPrimary)),
      );

  void _send(FileController from, FileController to) {
    final items = from.selectedItems;
    if (items.items.isEmpty) return;
    from.sendFiles(items, to.directoryData());
    items.clear();
  }

  Widget _sendButton(FileController from, FileController to, bool toRemote) {
    return Obx(() {
      final enabled = from.selectedItems.items.isNotEmpty;
      if (isMacOS) return _macSendButton(from, to, toRemote, enabled);
      return SizedBox(
        height: 28,
        child: TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(66, 28),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            backgroundColor:
                enabled ? MdColors.accent : const Color(0xFFD5D8DD),
            foregroundColor: Colors.white,
            disabledForegroundColor: Colors.white,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          ),
          onPressed: enabled ? () => _send(from, to) : null,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (!toRemote) ...[
              const Icon(Icons.arrow_back, size: 14),
              const SizedBox(width: 4),
            ],
            Text(tr('发送'), style: const TextStyle(fontSize: 13)),
            if (toRemote) ...[
              const SizedBox(width: 4),
              const Icon(Icons.arrow_forward, size: 14),
            ],
          ]),
        ),
      );
    });
  }

  // UU Mac: a bordered white 58x22 button, grey text and arrow while
  // nothing is selected.
  Widget _macSendButton(
      FileController from, FileController to, bool toRemote, bool enabled) {
    final fg = enabled ? const Color(0xD9000000) : const Color(0xFFACACAC);
    return _MacBezel(
      width: 58,
      height: 22,
      onTap: enabled ? () => _send(from, to) : null,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (!toRemote) ...[
          Icon(Icons.arrow_back, size: 12, color: fg),
          const SizedBox(width: 3),
        ],
        Text(tr('发送'), style: TextStyle(fontSize: 13, color: fg)),
        if (toRemote) ...[
          const SizedBox(width: 3),
          Icon(Icons.arrow_forward, size: 12, color: fg),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    var local = '';
    try {
      local = Platform.localHostname.replaceAll(RegExp(r'\.local$'), '');
    } catch (_) {}
    return SizedBox(
      height: 44,
      child: Row(children: [
        Expanded(
          child: Row(children: [
            _name(local.isEmpty ? tr('本机') : local),
            const SizedBox(width: 10),
            isMacOS
                ? _tag(
                    tr('本机'), const Color(0xFFD1D1D1), const Color(0xFF505050))
                : _tag(
                    tr('本机'), const Color(0xFFE6E8EC), MdColors.textSecondary),
            const Spacer(),
            _sendButton(model.localController, model.remoteController, true),
          ]),
        ),
        const SizedBox(width: 24),
        Expanded(
          child: Row(children: [
            _sendButton(model.remoteController, model.localController, false),
            const Spacer(),
            isMacOS
                ? _tag(
                    tr('远端'), const Color(0xFFCBE3D3), const Color(0xFF47594D))
                : _tag(
                    tr('远端'), const Color(0xFFD8F3E6), const Color(0xFF1C9B62)),
            const SizedBox(width: 10),
            _name(myDeskDeviceName(id, ffi)),
          ]),
        ),
      ]),
    );
  }
}

class MdTransferList extends StatelessWidget {
  const MdTransferList({super.key, required this.jobs});

  final JobController jobs;

  static const _flex = [4, 4, 2, 4, 4, 2];

  String _status(JobProgress job) {
    switch (job.state) {
      case JobState.done:
        return tr('已完成');
      case JobState.error:
        return job.err.isEmpty ? tr('失败') : '${tr('失败')}：${job.err}';
      case JobState.paused:
        return tr('已暂停');
      case JobState.inProgress:
        final speed = job.speed > 0 ? '  ${readableFileSize(job.speed)}/s' : '';
        return '${job.percentText}$speed';
      default:
        return tr('等待中');
    }
  }

  Widget _cells(List<Widget> cells, {bool header = false}) => Container(
        height: header ? 32 : 38,
        decoration: BoxDecoration(
          color: header ? const Color(0xFFF7F8FA) : null,
          border: const Border(bottom: BorderSide(color: Color(0xFFEFEFEF))),
        ),
        child: Row(children: [
          for (var i = 0; i < _flex.length; i++)
            Expanded(
              flex: _flex[i],
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                alignment: Alignment.centerLeft,
                decoration: header && i > 0
                    ? const BoxDecoration(
                        border: Border(left: BorderSide(color: _border)))
                    : null,
                child: cells[i],
              ),
            ),
        ]),
      );

  static Widget _text(String s, {Color? color}) => Tooltip(
        message: s,
        waitDuration: const Duration(milliseconds: 600),
        child: Text(s,
            overflow: TextOverflow.ellipsis,
            style:
                TextStyle(fontSize: 12, color: color ?? MdColors.textPrimary)),
      );

  Widget _action(String label, VoidCallback? onTap) => Padding(
        padding: const EdgeInsets.only(left: 14),
        child: InkWell(
          onTap: onTap,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(label,
                style: TextStyle(
                    fontSize: 13,
                    color: onTap == null
                        ? MdColors.textMuted.mdAlpha(0.6)
                        : MdColors.textSecondary)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: _border),
      ),
      child: Obx(() {
        final table = jobs.jobTable.toList();
        final running = table
            .where((j) =>
                j.state == JobState.inProgress || j.state == JobState.none)
            .toList();
        final paused = table.where((j) => j.state == JobState.paused).toList();
        final finished = table
            .where((j) => j.state == JobState.done || j.state == JobState.error)
            .toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 44,
              child: Row(children: [
                const SizedBox(width: 14),
                Text(tr('传输列表'),
                    style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: MdColors.textPrimary)),
                const Spacer(),
                _action(
                    tr('全部开始'),
                    paused.isEmpty
                        ? null
                        : () {
                            for (final j in paused) {
                              jobs.resumeJob(j.id);
                            }
                          }),
                _action(
                    tr('全部取消'),
                    running.isEmpty
                        ? null
                        : () {
                            for (final j in running) {
                              jobs.cancelJob(j.id);
                            }
                          }),
                _action(
                    tr('清除完结任务'),
                    finished.isEmpty
                        ? null
                        : () => jobs.jobTable
                            .removeWhere((j) => finished.contains(j))),
                const SizedBox(width: 14),
              ]),
            ),
            _cells([
              for (final h in ['名称', '状态', '大小', '发送路径', '接收路径', '操作'])
                _text(tr(h), color: MdColors.textSecondary),
            ], header: true),
            Expanded(
              child: ListView(children: [
                for (final job in table.reversed)
                  _cells([
                    _text(job.fileName.isNotEmpty ? job.fileName : job.jobName),
                    job.state == JobState.inProgress && job.totalSize > 0
                        ? Row(children: [
                            SizedBox(
                              width: 60,
                              child: LinearProgressIndicator(
                                value: job.percent,
                                minHeight: 4,
                                backgroundColor: const Color(0xFFE6E8EC),
                                color: MdColors.accent,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Flexible(child: _text(_status(job))),
                          ])
                        : _text(_status(job),
                            color: job.state == JobState.error
                                ? const Color(0xFFE63E2A)
                                : job.state == JobState.done
                                    ? const Color(0xFF1C9B62)
                                    : null),
                    _text(job.totalSize > 0
                        ? readableFileSize(job.totalSize.toDouble())
                        : '--'),
                    _text(job.jobName.isEmpty ? '--' : job.jobName),
                    _text(job.to.isEmpty ? '--' : job.to),
                    job.state == JobState.inProgress ||
                            job.state == JobState.none
                        ? InkWell(
                            onTap: () => jobs.cancelJob(job.id),
                            child: Text(tr('取消'),
                                style: const TextStyle(
                                    fontSize: 12, color: MdColors.accent)),
                          )
                        : job.state == JobState.paused
                            ? InkWell(
                                onTap: () => jobs.resumeJob(job.id),
                                child: Text(tr('继续'),
                                    style: const TextStyle(
                                        fontSize: 12, color: MdColors.accent)),
                              )
                            : const SizedBox.shrink(),
                  ]),
              ]),
            ),
          ],
        );
      }),
    );
  }
}

/// UU #widgetFileTransfer: a white card, R4, 1 px black 24/255 border. The
/// theme override flattens upstream's grey row tiles and square buttons into
/// white rows and icon buttons with a light hover, as in UU's panes.
class MdFilePane extends StatelessWidget {
  const MdFilePane({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context);
    // UU Mac panes: 3 pt corners, 1 pt #E5E5E5 line, 12 pt black list text.
    final text = isMacOS
        ? base.textTheme.copyWith(
            bodyMedium: base.textTheme.bodyMedium
                ?.copyWith(fontSize: 12, color: Colors.black),
            bodySmall: base.textTheme.bodySmall
                ?.copyWith(fontSize: 12, color: Colors.black),
          )
        : base.textTheme;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(isMacOS ? 3 : 4),
        border: Border.all(
            color: isMacOS ? const Color(0xFFE5E5E5) : const Color(0x18000000)),
      ),
      child: Theme(
        data: base.copyWith(
          cardColor: Colors.white,
          hoverColor: const Color(0xFFF2F4F8),
          textTheme: text,
        ),
        child: child,
      ),
    );
  }
}

/// A macOS push-button bezel as UU Mac draws its path and 发送 buttons:
/// white, 0.5 pt black 15% line, a soft 0.5 pt drop shadow, 5 pt corners,
/// darker while pressed.
class _MacBezel extends StatefulWidget {
  const _MacBezel(
      {required this.width,
      required this.height,
      required this.child,
      this.onTap});
  final double width;
  final double height;
  final Widget child;
  final VoidCallback? onTap;
  @override
  State<_MacBezel> createState() => _MacBezelState();
}

class _MacBezelState extends State<_MacBezel> {
  bool _down = false;
  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: widget.onTap,
        onTapDown:
            widget.onTap == null ? null : (_) => setState(() => _down = true),
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        child: Container(
          width: widget.width,
          height: widget.height,
          alignment: Alignment.center,
          decoration: mdMacBezelDecoration(pressed: _down),
          child: widget.child,
        ),
      );
}

BoxDecoration mdMacBezelDecoration({bool pressed = false}) => BoxDecoration(
      color: pressed ? const Color(0xFFE6E6E6) : Colors.white,
      borderRadius: BorderRadius.circular(5),
      border: Border.all(color: const Color(0x26000000), width: 0.5),
      boxShadow: const [
        BoxShadow(
            color: Color(0x14000000), blurRadius: 1, offset: Offset(0, 0.5)),
      ],
    );
