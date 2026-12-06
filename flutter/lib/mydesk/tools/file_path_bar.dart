// UU 4.50 file-transfer chrome for the upstream file manager panes: the
// path bar buttons, the path box and the per-row file type icons.
//
// Metrics come from the UU package (names and sizes only, nothing copied):
// Windows /file_transfer/file_transfer_{back,up,refresh}_normal.svg are
// 36x36 with the glyph at 0.7 opacity, file_combo_* corners are 4 px,
// item/file_transfer_item_{folder,word,excel,ppt,pdf,text,video,link,other}
// are 22x22 and item_{disk,my_computer} 16x16. macOS Assets.car has
// icon_file_{word,excel,ppt,pdf,pic,video,text,other} 18x18,
// icon_file_folder 20x20, icon_file_{computer,disk} 16x16 and a 6x11 back
// chevron. The type colours are the ones those icons use; the drawings are
// our own.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show isWeb, isWindows, isMacOS;
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart' show ActionIcon;

import 'file_transfer_chrome.dart' show mdMacBezelDecoration;
import 'package:flutter_hbb/desktop/widgets/menu_button.dart' as upstream;

const _ink = Color(0xff040b18);
const _glyph = Color(0xb3040b18); // UU: #040B18 at 0.7
const _pageLine = Color(0xff9d9c9b);

/// UU Mac (measured from its 文件传输 window): 30x24 push buttons 5 pt
/// apart, a 26 pt path pop-up with a folder icon, the full path in 12 pt and a
/// blue 18x18 stepper, a 28 pt list header with 1 pt #E6E6E6 lines, 22 pt
/// rows striped white / #F5F5F5, 16 pt row icons 6 pt after the checkbox
/// column and 8 pt before the name.
bool get _mac => !isWeb && isMacOS;

/// Path box height: 36 on Windows (UU svg canvas), 26 on macOS.
double get mdPathBarHeight => isWindows ? 36 : 26;

/// Drop-in for the upstream file manager's MenuButton with UU's flat 36x36
/// (Windows) / 28x28 (macOS) buttons: no fill, 4 px corners, a 6% hover
/// tint and the glyph in #040B18 at 70%.
class MenuButton extends StatefulWidget {
  final GestureTapCallback? onPressed;
  final Color color;
  final Color hoverColor;
  final Color? splashColor;
  final Widget child;
  final String? tooltip;
  final EdgeInsetsGeometry padding;
  final bool enableFeedback;
  const MenuButton({
    super.key,
    required this.onPressed,
    required this.color,
    required this.hoverColor,
    required this.child,
    this.splashColor,
    this.tooltip = "",
    this.padding = const EdgeInsets.symmetric(horizontal: 3, vertical: 6),
    this.enableFeedback = true,
  });

  @override
  State<MenuButton> createState() => _MenuButtonState();
}

class _MenuButtonState extends State<MenuButton> {
  bool _hover = false;
  bool _down = false;

  Widget _macButton(bool enabled) {
    Widget button = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: widget.onPressed,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTapCancel: () => setState(() => _down = false),
        child: Container(
          width: 30,
          height: 24,
          alignment: Alignment.center,
          decoration: mdMacBezelDecoration(pressed: _down),
          child: SizedBox.square(
            dimension: 13,
            child: ColorFiltered(
              colorFilter: ColorFilter.mode(
                  enabled ? const Color(0xD9000000) : const Color(0x40000000),
                  BlendMode.srcIn),
              child: FittedBox(child: widget.child),
            ),
          ),
        ),
      ),
    );
    if ((widget.tooltip ?? '').isNotEmpty) {
      button = Tooltip(
        waitDuration: const Duration(milliseconds: 300),
        message: widget.tooltip!,
        child: button,
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2.5, vertical: 1),
      child: button,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (isWeb) {
      return upstream.MenuButton(
        onPressed: widget.onPressed,
        color: widget.color,
        hoverColor: widget.hoverColor,
        splashColor: widget.splashColor,
        tooltip: widget.tooltip,
        padding: widget.padding,
        enableFeedback: widget.enableFeedback,
        child: widget.child,
      );
    }
    final enabled = widget.onPressed != null;
    if (_mac) return _macButton(enabled);
    final side = mdPathBarHeight;
    // UU Mac glyphs are small: icon_file_left 6x11, icon_file_parent 11x6,
    // icon_file_refresh 11x14.
    final icon = isWindows ? 16.0 : 12.0;
    Widget button = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onPressed,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTapCancel: () => setState(() => _down = false),
        child: Container(
          width: side,
          height: side,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: !enabled
                ? null
                : _down
                    ? const Color(0x1a000000)
                    : _hover
                        ? const Color(0x0f000000)
                        : null,
            borderRadius: BorderRadius.circular(4),
          ),
          child: SizedBox.square(
            dimension: icon,
            child: ColorFiltered(
              colorFilter: ColorFilter.mode(
                  enabled ? _glyph : const Color(0x4d040b18), BlendMode.srcIn),
              child: FittedBox(child: widget.child),
            ),
          ),
        ),
      ),
    );
    if ((widget.tooltip ?? '').isNotEmpty) {
      button = Tooltip(
        waitDuration: const Duration(milliseconds: 300),
        message: widget.tooltip!,
        child: button,
      );
    }
    // UU Windows spaces the path bar buttons 2 px apart.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1, vertical: 4),
      child: button,
    );
  }
}

/// UU's path box. Windows (file_combo_*): white, 1 px #DCDFE6 line, 4 px
/// corners. macOS: a pop-up button bezel.
BoxDecoration mdPathBoxDecoration() => _mac
    ? mdMacBezelDecoration()
    : BoxDecoration(
        color: Colors.white,
        border: Border.all(color: const Color(0xffdcdfe6)),
        borderRadius: BorderRadius.circular(4),
      );

/// Breadcrumb separator: a small grey chevron like UU's 6x11 arrow.
Widget mdPathChevron() => const Padding(
      padding: EdgeInsets.symmetric(horizontal: 2),
      child: CustomPaint(
          size: Size(5, 9), painter: _ChevronPainter(Color(0xff8a8f99))),
    );

class _ChevronPainter extends CustomPainter {
  const _ChevronPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size s) => canvas.drawPath(
        Path()
          ..moveTo(0.6, 0.6)
          ..lineTo(s.width - 0.6, s.height / 2)
          ..lineTo(0.6, s.height - 0.6),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
  @override
  bool shouldRepaint(_ChevronPainter old) => old.color != color;
}

/// 此电脑 in the path box / drive list (UU item_my_computer 16x16).
Widget mdThisPcLabel(String label, [TextStyle? style]) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const MdFileIcon.computer(size: 16),
        const SizedBox(width: 6),
        Text(label,
            style: (style ?? const TextStyle())
                .copyWith(fontSize: 13, color: _ink)),
      ],
    );

enum _Kind {
  folder,
  drive,
  computer,
  word,
  excel,
  ppt,
  pdf,
  picture,
  video,
  music,
  text,
  link,
  archive,
  app,
  other,
}

_Kind _kindOf(String name) {
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  const map = {
    _Kind.word: ['doc', 'docx', 'rtf', 'odt', 'pages', 'wps'],
    _Kind.excel: ['xls', 'xlsx', 'xlsm', 'csv', 'ods', 'numbers', 'et'],
    _Kind.ppt: ['ppt', 'pptx', 'pps', 'ppsx', 'odp', 'key', 'dps'],
    _Kind.pdf: ['pdf'],
    _Kind.picture: [
      'png',
      'jpg',
      'jpeg',
      'gif',
      'bmp',
      'webp',
      'heic',
      'heif',
      'tif',
      'tiff',
      'svg',
      'ico',
      'icns',
      'raw',
      'psd',
    ],
    _Kind.video: [
      'mp4',
      'mov',
      'mkv',
      'avi',
      'wmv',
      'flv',
      'webm',
      'm4v',
      '3gp',
      'ts',
      'rmvb',
    ],
    _Kind.music: ['mp3', 'wav', 'flac', 'aac', 'm4a', 'ogg', 'wma', 'aiff'],
    _Kind.text: [
      'txt',
      'md',
      'log',
      'ini',
      'cfg',
      'conf',
      'json',
      'xml',
      'yaml',
      'yml',
      'toml',
      'c',
      'h',
      'cpp',
      'rs',
      'py',
      'js',
      'ts',
      'dart',
      'java',
      'go',
      'sh',
      'bat',
      'ps1',
      'html',
      'css',
    ],
    _Kind.link: ['lnk', 'url', 'webloc', 'alias'],
    _Kind.archive: ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'dmg', 'iso'],
    _Kind.app: ['exe', 'msi', 'app', 'pkg', 'apk', 'dll'],
  };
  for (final e in map.entries) {
    if (e.value.contains(ext)) return e.key;
  }
  return _Kind.other;
}

/// File row icon in UU's colours: 22 px on Windows, 16 pt on macOS.
class MdFileIcon extends StatelessWidget {
  final _Kind _kind;
  final double? size;
  MdFileIcon(
      {super.key,
      required String name,
      required bool isFile,
      bool isDrive = false,
      this.size})
      : _kind = isDrive
            ? _Kind.drive
            : isFile
                ? _kindOf(name)
                : _Kind.folder;
  const MdFileIcon.computer({super.key, this.size}) : _kind = _Kind.computer;

  @override
  Widget build(BuildContext context) {
    // Windows 22 (UU item_*.svg); macOS rows draw 16 pt icons.
    final box = size ?? (isWindows ? 22.0 : 16.0);
    return SizedBox.square(
      dimension: box,
      child: CustomPaint(painter: _FileIconPainter(_kind)),
    );
  }
}

class _FileIconPainter extends CustomPainter {
  const _FileIconPainter(this.kind);
  final _Kind kind;

  @override
  void paint(Canvas canvas, Size size) {
    // Draw in a 22x22 design space.
    final k = size.width / 22;
    canvas.save();
    canvas.scale(k);
    switch (kind) {
      case _Kind.folder:
        _folder(canvas);
      case _Kind.drive:
        _drive(canvas);
      case _Kind.computer:
        _computer(canvas);
      default:
        _page(canvas);
        _badge(canvas);
    }
    canvas.restore();
  }

  void _folder(Canvas c) {
    final mac = !isWindows;
    final back = mac ? const Color(0xff4d9de8) : const Color(0xffeab03c);
    final front = mac ? const Color(0xff7cbcf6) : const Color(0xffffd666);
    c.drawRRect(
        RRect.fromRectAndCorners(const Rect.fromLTWH(2, 4, 8.5, 4),
            topLeft: const Radius.circular(1.5),
            topRight: const Radius.circular(1.5)),
        Paint()..color = back);
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(2, 5.5, 18, 13), const Radius.circular(1.5)),
        Paint()..color = back);
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(2, 7.5, 18, 11), const Radius.circular(1.5)),
        Paint()..color = front);
  }

  void _drive(Canvas c) {
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(2, 7, 18, 9), const Radius.circular(1.5)),
        Paint()..color = const Color(0xffb6c2cf));
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(2, 7, 18, 9), const Radius.circular(1.5)),
        Paint()
          ..color = const Color(0xff6d7a8a)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
    c.drawRect(const Rect.fromLTWH(4, 12, 9, 2),
        Paint()..color = const Color(0xff28ce28));
    c.drawCircle(
        const Offset(17, 13), 0.9, Paint()..color = const Color(0xff454545));
  }

  void _computer(Canvas c) {
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(1.5, 3, 19, 13), const Radius.circular(1.5)),
        Paint()..color = const Color(0xff4e5357));
    c.drawRect(
        const Rect.fromLTWH(3, 4.5, 16, 10),
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xff1182c6), Color(0xff3adae0)],
          ).createShader(const Rect.fromLTWH(3, 4.5, 16, 10)));
    c.drawRect(const Rect.fromLTWH(9.5, 16, 3, 2.5),
        Paint()..color = const Color(0xff81888f));
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(6, 18.5, 10, 1.6), const Radius.circular(0.8)),
        Paint()..color = const Color(0xffaeb5bd));
  }

  // A white sheet with a folded top-right corner and a #9D9C9B outline.
  void _page(Canvas c) {
    final sheet = Path()
      ..moveTo(4.5, 1.5)
      ..lineTo(13.5, 1.5)
      ..lineTo(18.5, 6.5)
      ..lineTo(18.5, 20.5)
      ..lineTo(4.5, 20.5)
      ..close();
    c.drawPath(sheet, Paint()..color = Colors.white);
    c.drawPath(
        sheet,
        Paint()
          ..color = _pageLine
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
    final fold = Path()
      ..moveTo(13.5, 1.5)
      ..lineTo(13.5, 6.5)
      ..lineTo(18.5, 6.5);
    c.drawPath(
        fold,
        Paint()
          ..color = _pageLine
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
  }

  void _letterBadge(Canvas c, Color color, String letter,
      {double fontSize = 7.5}) {
    c.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(1.5, 9, 11, 9), const Radius.circular(1.5)),
        Paint()..color = color);
    final tp = TextPainter(
      text: TextSpan(
          text: letter,
          style: TextStyle(
              fontSize: fontSize,
              height: 1,
              fontWeight: FontWeight.w700,
              color: Colors.white)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(c, Offset(7 - tp.width / 2, 13.5 - tp.height / 2));
  }

  void _lines(Canvas c, Color color, {double from = 9}) {
    final p = Paint()
      ..color = color
      ..strokeWidth = 1.2;
    for (var y = from; y <= 17; y += 2.7) {
      c.drawLine(Offset(7, y), Offset(16, y), p);
    }
  }

  void _badge(Canvas c) {
    switch (kind) {
      case _Kind.word:
        _lines(c, const Color(0xff6bb3ec));
        _letterBadge(c, const Color(0xff3770c3), 'W');
      case _Kind.excel:
        _lines(c, const Color(0xff69c997));
        _letterBadge(c, const Color(0xff3d8a58), 'X');
      case _Kind.ppt:
        _lines(c, const Color(0xffe48762));
        _letterBadge(c, const Color(0xffc25b33), 'P');
      case _Kind.pdf:
        _letterBadge(c, const Color(0xffa02621), 'PDF', fontSize: 4.6);
      case _Kind.picture:
        c.drawRect(const Rect.fromLTWH(6.5, 9, 10, 8),
            Paint()..color = const Color(0xffdefcff));
        c.drawPath(
            Path()
              ..moveTo(6.5, 17)
              ..lineTo(10, 12.5)
              ..lineTo(12.5, 15)
              ..lineTo(14, 13.5)
              ..lineTo(16.5, 17)
              ..close(),
            Paint()..color = const Color(0xff24a5ec));
        c.drawCircle(const Offset(14.3, 11), 1.1,
            Paint()..color = const Color(0xff0775c1));
      case _Kind.video:
        c.drawRRect(
            RRect.fromRectAndRadius(const Rect.fromLTWH(6.5, 9.5, 10, 7.5),
                const Radius.circular(1)),
            Paint()..color = const Color(0xff535767));
        c.drawPath(
            Path()
              ..moveTo(10.3, 11.3)
              ..lineTo(13.6, 13.25)
              ..lineTo(10.3, 15.2)
              ..close(),
            Paint()..color = const Color(0xffd8dae4));
      case _Kind.music:
        final p = Paint()..color = const Color(0xff3a7bfc);
        c.drawCircle(const Offset(10, 16), 1.8, p);
        c.drawRect(const Rect.fromLTWH(11.1, 9.5, 1.2, 6.5), p);
        c.drawPath(
            Path()
              ..moveTo(12.3, 9.5)
              ..lineTo(15.5, 11)
              ..lineTo(15.5, 12.4)
              ..lineTo(12.3, 11)
              ..close(),
            p);
      case _Kind.text:
        _lines(c, const Color(0xffc9c7c5));
      case _Kind.link:
        final p = Paint()
          ..color = const Color(0xff3f6096)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..strokeCap = StrokeCap.round;
        c.drawPath(
            Path()
              ..moveTo(8, 17)
              ..quadraticBezierTo(8, 11.5, 14, 11.5),
            p);
        c.drawPath(
            Path()
              ..moveTo(12, 9.5)
              ..lineTo(14.2, 11.5)
              ..lineTo(12, 13.5),
            p);
      case _Kind.archive:
        final p = Paint()..color = const Color(0xff9d9c9b);
        for (var y = 3.0; y < 14; y += 2.4) {
          c.drawRect(Rect.fromLTWH(10, y, 1.6, 1.2), p);
          c.drawRect(Rect.fromLTWH(11.6, y + 1.2, 1.6, 1.2), p);
        }
        c.drawRRect(
            RRect.fromRectAndRadius(const Rect.fromLTWH(9.8, 15, 3.6, 3.2),
                const Radius.circular(0.6)),
            p);
      case _Kind.app:
        c.drawRRect(
            RRect.fromRectAndRadius(
                const Rect.fromLTWH(6.5, 9.5, 10, 8), const Radius.circular(1)),
            Paint()..color = const Color(0xff3a7bfc));
        c.drawRect(const Rect.fromLTWH(6.5, 9.5, 10, 2),
            Paint()..color = const Color(0xff2a5fc8));
      default:
        break;
    }
  }

  @override
  bool shouldRepaint(_FileIconPainter old) => old.kind != kind;
}

/// macOS path box content: a folder (or 此电脑) icon and the full path, as
/// UU Mac shows it instead of breadcrumbs.
Widget mdMacPathLabel(String path, {required bool thisPc, String? pcLabel}) =>
    Padding(
      padding: const EdgeInsets.only(left: 8),
      child: Row(children: [
        thisPc
            ? const MdFileIcon.computer(size: 16)
            : const SizedBox(
                width: 18,
                height: 15,
                child: CustomPaint(painter: _FileIconPainter(_Kind.folder))),
        const SizedBox(width: 4),
        Expanded(
          child: Text(thisPc ? (pcLabel ?? path) : path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: Colors.black)),
        ),
      ]),
    );

/// The path box's drop-down: upstream's chevron on Windows/web, UU Mac's
/// blue 18x18 pop-up stepper on macOS.
Widget mdPathDropButton(
        {String? message,
        required IconData icon,
        GestureTapCallback? onTap,
        double iconSize = 20}) =>
    _mac
        ? Padding(
            padding: const EdgeInsets.only(left: 4, right: 3),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: onTap,
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: const Color(0xFF4083F8),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: const CustomPaint(painter: _StepperPainter()),
                ),
              ),
            ),
          )
        : ActionIcon(
            message: message, icon: icon, onTap: onTap, iconSize: iconSize);

class _StepperPainter extends CustomPainter {
  const _StepperPainter();
  @override
  void paint(Canvas canvas, Size s) {
    final p = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final cx = s.width / 2;
    canvas.drawPath(
        Path()
          ..moveTo(cx - 3, 7)
          ..lineTo(cx, 4.5)
          ..lineTo(cx + 3, 7),
        p);
    canvas.drawPath(
        Path()
          ..moveTo(cx - 3, 11)
          ..lineTo(cx, 13.5)
          ..lineTo(cx + 3, 11),
        p);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// List header: macOS has 1 pt #E6E6E6 lines above and below.
BoxDecoration? mdFileHeaderDecoration() => _mac
    ? const BoxDecoration(
        border: Border(
          top: BorderSide(color: Color(0xFFE6E6E6)),
          bottom: BorderSide(color: Color(0xFFE5E5E5)),
        ),
      )
    : null;

/// List header text: UU Mac 12 pt #292929.
TextStyle mdFileHeaderTextStyle(TextStyle base) => _mac
    ? base.copyWith(
        fontSize: 12,
        color: const Color(0xFF292929),
        fontWeight: FontWeight.w400)
    : base;

/// Row background: UU Mac stripes rows white / #F5F5F5.
Widget mdFileRowStripe(int index, Widget row) => _mac
    ? ColoredBox(
        color: index.isOdd ? const Color(0xFFF5F5F5) : Colors.white, child: row)
    : row;

/// Row tile colour when not selected: transparent on macOS so the stripe
/// shows, the card colour elsewhere.
Color mdFileRowColor(Color card) => _mac ? Colors.transparent : card;

/// Row tile corners: square stripes on macOS, upstream's 5 px elsewhere.
double get mdFileRowRadius => _mac ? 0 : 5;
