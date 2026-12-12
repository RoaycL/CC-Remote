// Upstream's 「请选择本地键盘类型」 (ISO / Not ISO), asked the first time a
// Windows or Linux computer controls a Mac, in the MyDesk dialog style:
// what the choice means, a sketch of the lower-left keys to compare with,
// and 确定 to save (upstream saved on every click and only offered 关闭).
import 'package:flutter/material.dart';

import '../../common.dart' show OverlayDialogManager;
import '../../models/platform_model.dart';
import '../i18n/i18n.dart';
import '../native/md_native.dart';
import '../native/md_windows_session_cards.dart';
import '../theme.dart';
import '../widgets/md_dialog.dart';
import '../widgets/md_overlay_dialog.dart';

const _iso = 'ISO';
const _ansi = 'Not ISO';

/// [onSaved] gets the stored value ('ISO' / 'Not ISO').
Future<void> mdShowKbLayoutChooser(
  OverlayDialogManager dialogManager, {
  void Function(String value)? onSaved,
}) async {
  final current = bind.getLocalKbLayoutType();
  final ffi = mdWindowsRemoteSessionFor(dialogManager);
  if (ffi != null && mdWindowsRemoteSessionCurrent(ffi)) {
    final generation = mdNativeDismissCount(dialogManager);
    final reply = await mdWindowsSessionCard(
      ffi,
      title: tr('选择本机键盘布局'),
      message: tr('远控 Mac 时需要知道你的键盘布局，才能把按键对应正确。请看看你键盘左下角的左 Shift 键：'),
      buttons: [tr('确定')],
      style: 'session-keyboard',
      details: {
        'initialIso': current == _iso,
        'ansi': {'title': tr('标准布局'), 'detail': tr('左 Shift 较长，国内常见')},
        'iso': {'title': tr('ISO 布局'), 'detail': tr('左 Shift 较短，多一个键')},
      },
    );
    if (!mdWindowsRemoteSessionCurrent(ffi) ||
        mdNativeDismissCount(dialogManager) != generation) return;
    if (reply != null) {
      if (reply.button == 0 && (reply.text == _iso || reply.text == _ansi)) {
        await bind.setLocalKbLayoutType(kbLayoutType: reply.text);
        onSaved?.call(bind.getLocalKbLayoutType());
      }
      return;
    }
  }
  dialogManager.show((setState, close, context) {
    return MdOverlayDialog(
      onEscape: close,
      child: MdKbLayoutDialog(
        // Most keyboards sold in China are ANSI: preselected when unset.
        initialIso: current == _iso,
        onConfirm: (iso) async {
          await bind.setLocalKbLayoutType(kbLayoutType: iso ? _iso : _ansi);
          close();
          onSaved?.call(bind.getLocalKbLayoutType());
        },
      ),
    );
  });
}

class MdKbLayoutDialog extends StatefulWidget {
  const MdKbLayoutDialog(
      {super.key, required this.initialIso, required this.onConfirm});

  final bool initialIso;
  final Future<void> Function(bool iso) onConfirm;

  @override
  State<MdKbLayoutDialog> createState() => _MdKbLayoutDialogState();
}

class _MdKbLayoutDialogState extends State<MdKbLayoutDialog> {
  late bool _iso = widget.initialIso;

  @override
  Widget build(BuildContext context) {
    Widget option(bool iso, String title, String detail) => Expanded(
          child: _LayoutCard(
            selected: _iso == iso,
            iso: iso,
            title: title,
            detail: detail,
            onTap: () => setState(() => _iso = iso),
          ),
        );

    return MdDialogFrame(
      width: 460,
      title: tr('选择本机键盘布局'),
      actions: [
        MdButton(
          label: tr('确定'),
          kind: MdButtonKind.primary,
          onTap: () => widget.onConfirm(_iso),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            tr('远控 Mac 时需要知道你的键盘布局，才能把按键对应正确。请看看你键盘左下角的左 Shift 键：'),
            style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: MdColors.secondaryText(context)),
          ),
          const SizedBox(height: 14),
          IntrinsicHeight(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              option(false, tr('标准布局'), tr('左 Shift 较长，国内常见')),
              const SizedBox(width: 12),
              option(true, tr('ISO 布局'), tr('左 Shift 较短，多一个键')),
            ]),
          ),
        ],
      ),
    );
  }
}

class _LayoutCard extends StatefulWidget {
  const _LayoutCard({
    required this.selected,
    required this.iso,
    required this.title,
    required this.detail,
    required this.onTap,
  });

  final bool selected;
  final bool iso;
  final String title;
  final String detail;
  final VoidCallback onTap;

  @override
  State<_LayoutCard> createState() => _LayoutCardState();
}

class _LayoutCardState extends State<_LayoutCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final border = selected
        ? MdColors.accent
        : _hover
            ? MdColors.accent.mdAlpha(0.45)
            : MdColors.adaptive(
                context, MdColors.cardBorder, MdColors.darkBorder);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          decoration: BoxDecoration(
            color: selected
                ? MdColors.accent.mdAlpha(0.06)
                : MdColors.adaptive(
                    context, MdColors.cardBg, Colors.white.mdAlpha(0.04)),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: border, width: selected ? 1.5 : 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 1.75,
                child: CustomPaint(
                  painter: _KeysPainter(
                    iso: widget.iso,
                    keyColor: MdColors.adaptive(context, Colors.white,
                        Colors.white.mdAlpha(0.10)),
                    keyBorder: MdColors.adaptive(context,
                        const Color(0xFFDADCE0), Colors.white.mdAlpha(0.16)),
                    label: MdColors.mutedText(context),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(children: [
                _Radio(selected: selected),
                const SizedBox(width: 6),
                Text(widget.title,
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: MdColors.primaryText(context))),
              ]),
              const SizedBox(height: 3),
              Padding(
                padding: const EdgeInsets.only(left: 22),
                child: Text(widget.detail,
                    style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: MdColors.mutedText(context))),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Radio extends StatelessWidget {
  const _Radio({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) => Container(
        width: 16,
        height: 16,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? MdColors.accent : Colors.transparent,
          border: Border.all(
              color: selected ? MdColors.accent : MdColors.actionDisabled,
              width: 1.5),
        ),
        child: selected
            ? Center(
                child: Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                      shape: BoxShape.circle, color: Colors.white),
                ),
              )
            : null,
      );
}

/// The lower-left corner of a keyboard, with the keys that differ (the left
/// Shift, plus the extra key beside it on ISO) in the brand blue.
class _KeysPainter extends CustomPainter {
  _KeysPainter({
    required this.iso,
    required this.keyColor,
    required this.keyBorder,
    required this.label,
  });

  final bool iso;
  final Color keyColor;
  final Color keyBorder;
  final Color label;

  @override
  void paint(Canvas canvas, Size size) {
    // Four rows in key units (1 unit = a letter key), clipped on the right.
    const rows = <List<(String, double, bool)>>[
      [('Tab', 1.5, false), ('Q', 1, false), ('W', 1, false), ('E', 1, false), ('R', 1, false)],
      [('Caps', 1.75, false), ('A', 1, false), ('S', 1, false), ('D', 1, false), ('F', 1, false)],
      [], // Shift row, below
      [('Ctrl', 1.25, false), ('Win', 1.25, false), ('Alt', 1.25, false), ('', 3, false)],
    ];
    final shiftRow = iso
        ? [('Shift', 1.25, true), ('\\', 1.0, true), ('Z', 1.0, false), ('X', 1.0, false), ('C', 1.0, false)]
        : [('Shift', 2.25, true), ('Z', 1.0, false), ('X', 1.0, false), ('C', 1.0, false)];
    const gap = 4.0;
    const units = 6.6; // visible width in key units
    final unit = (size.width - gap * 5) / units;
    final keyH = (size.height - gap * 3) / 4;
    final fill = Paint()..color = keyColor;
    final stroke = Paint()
      ..color = keyBorder
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final accent = Paint()..color = MdColors.accent;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var r = 0; r < 4; r++) {
      final keys = r == 2 ? shiftRow : rows[r];
      var x = 0.0;
      final y = r * (keyH + gap);
      for (final (text, w, hot) in keys) {
        final rect = RRect.fromRectAndRadius(
            Rect.fromLTWH(x, y, unit * w + gap * (w - 1).clamp(0, 9), keyH),
            const Radius.circular(4));
        if (hot) {
          canvas.drawRRect(rect, accent);
        } else {
          canvas.drawRRect(rect, fill);
          canvas.drawRRect(rect, stroke);
        }
        if (text.isNotEmpty) {
          final tp = TextPainter(
            text: TextSpan(
              text: text,
              style: TextStyle(
                fontSize: (keyH * 0.36).clamp(8, 12),
                fontWeight: hot ? FontWeight.w600 : FontWeight.w400,
                color: hot ? Colors.white : label,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          tp.paint(
              canvas,
              Offset(rect.left + (rect.width - tp.width) / 2,
                  rect.top + (rect.height - tp.height) / 2));
        }
        x += rect.width + gap;
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_KeysPainter old) =>
      old.iso != iso ||
      old.keyColor != keyColor ||
      old.keyBorder != keyBorder ||
      old.label != label;
}
