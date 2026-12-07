import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// Both preview states zoom the wallpaper, never the controls above it.
const mdPreviewScale = 1.05;
const mdPreviewSigma = 2.5;
const mdPreviewSourceSigma = mdPreviewSigma / mdPreviewScale;

/// WinUI uses the preblurred bitmap rather than a backdrop brush, so the
/// wallpaper is filtered without blurring the text or the rest of the window.
Future<Uint8List?> mdRenderPreviewBlur(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes,
      targetWidth: 1200, allowUpscaling: false);
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      // Calibrate against the 600×240 card's aspect-fill transform.
      final coverScale = math.max(600 / image.width, 240 / image.height);
      final sigma = mdPreviewSourceSigma / coverScale;
      final bounds = ui.Rect.fromLTWH(
          0, 0, image.width.toDouble(), image.height.toDouble());
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, bounds);
      canvas.saveLayer(
        bounds,
        ui.Paint()
          ..imageFilter = ui.ImageFilter.blur(
            sigmaX: sigma,
            sigmaY: sigma,
            tileMode: ui.TileMode.clamp,
          ),
      );
      canvas.drawImage(image, ui.Offset.zero, ui.Paint());
      canvas.restore();
      final picture = recorder.endRecording();
      try {
        final result = await picture.toImage(image.width, image.height);
        try {
          final png = await result.toByteData(format: ui.ImageByteFormat.png);
          if (png == null) return null;
          return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
        } finally {
          result.dispose();
        }
      } finally {
        picture.dispose();
      }
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}
