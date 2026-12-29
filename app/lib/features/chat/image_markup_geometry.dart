import 'dart:math' as math;
import 'dart:ui';

/// Drawing tools supported by the image markup editor.
enum MarkupTool { freehand, rectangle, arrow }

/// Three high-contrast annotation colors.
enum MarkupColor {
  red(Color(0xFFFF3B30), 'Đỏ'),
  yellow(Color(0xFFFFCC00), 'Vàng'),
  blue(Color(0xFF007AFF), 'Xanh');

  const MarkupColor(this.color, this.label);
  final Color color;
  final String label;
}

/// A single annotation stroke stored in **original image pixel coordinates**.
class MarkupStroke {
  const MarkupStroke({
    required this.tool,
    required this.color,
    required this.points,
    required this.strokeWidth,
  });

  final MarkupTool tool;
  final MarkupColor color;
  final List<Offset> points;

  /// Stroke width in original image pixels.
  final double strokeWidth;
}

/// Computes the rectangle where an image of [imageSize] is rendered inside
/// [canvasSize] using `BoxFit.contain`.
Rect computeContainedImageRect(Size canvasSize, Size imageSize) {
  if (canvasSize.isEmpty || imageSize.isEmpty) return Rect.zero;
  final scale = math.min(
    canvasSize.width / imageSize.width,
    canvasSize.height / imageSize.height,
  );
  final fittedWidth = imageSize.width * scale;
  final fittedHeight = imageSize.height * scale;
  final left = (canvasSize.width - fittedWidth) / 2;
  final top = (canvasSize.height - fittedHeight) / 2;
  return Rect.fromLTWH(left, top, fittedWidth, fittedHeight);
}

/// Converts a screen/widget coordinate inside [canvasSize] into original image
/// pixel coordinates for [imageSize] rendered with `BoxFit.contain`.
Offset? screenToImagePoint(
  Offset screenPoint, {
  required Size canvasSize,
  required Size imageSize,
  bool clamp = true,
}) {
  final rect = computeContainedImageRect(canvasSize, imageSize);
  if (rect.isEmpty) return null;
  if (!clamp && !rect.contains(screenPoint)) return null;
  final dx = ((screenPoint.dx - rect.left) / rect.width) * imageSize.width;
  final dy = ((screenPoint.dy - rect.top) / rect.height) * imageSize.height;
  return Offset(
    clamp ? dx.clamp(0.0, imageSize.width) : dx,
    clamp ? dy.clamp(0.0, imageSize.height) : dy,
  );
}

/// Converts an original image pixel coordinate into screen/widget coordinates
/// inside [canvasSize].
Offset imageToScreenPoint(
  Offset imagePoint, {
  required Size canvasSize,
  required Size imageSize,
}) {
  final rect = computeContainedImageRect(canvasSize, imageSize);
  if (rect.isEmpty || imageSize.isEmpty) return Offset.zero;
  return Offset(
    rect.left + (imagePoint.dx / imageSize.width) * rect.width,
    rect.top + (imagePoint.dy / imageSize.height) * rect.height,
  );
}

/// Default stroke width in original image pixels scaled proportionally to
/// image resolution so strokes stay legible on both 4000x3000 and 800x600 images.
double defaultImageStrokeWidth(Size imageSize) {
  final maxDim = math.max(imageSize.width, imageSize.height);
  return (maxDim * 0.006).clamp(3.0, 28.0);
}

/// Renders a [MarkupStroke] onto [canvas].
///
/// Pass `scale = 1.0, offset = Offset.zero` when rendering directly onto the
/// full-resolution export canvas, or pass the `BoxFit.contain` scale & top-left
/// offset when rendering in the interactive preview `CustomPainter`.
void paintMarkupStroke(
  Canvas canvas,
  MarkupStroke stroke, {
  required double scale,
  Offset offset = Offset.zero,
}) {
  if (stroke.points.isEmpty) return;

  Offset map(Offset p) =>
      Offset(offset.dx + p.dx * scale, offset.dy + p.dy * scale);

  final paint = Paint()
    ..color = stroke.color.color
    ..strokeWidth = math.max(1.5, stroke.strokeWidth * scale)
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  switch (stroke.tool) {
    case MarkupTool.freehand:
      if (stroke.points.length == 1) {
        final p = map(stroke.points.first);
        canvas.drawCircle(
          p,
          paint.strokeWidth / 2,
          Paint()
            ..color = stroke.color.color
            ..style = PaintingStyle.fill,
        );
        return;
      }
      final path = Path()
        ..moveTo(map(stroke.points.first).dx, map(stroke.points.first).dy);
      for (var i = 1; i < stroke.points.length; i++) {
        final p = map(stroke.points[i]);
        path.lineTo(p.dx, p.dy);
      }
      canvas.drawPath(path, paint);
    case MarkupTool.rectangle:
      final start = map(stroke.points.first);
      final end = map(stroke.points.last);
      canvas.drawRect(Rect.fromPoints(start, end), paint);
    case MarkupTool.arrow:
      final start = map(stroke.points.first);
      final end = map(stroke.points.last);
      canvas.drawLine(start, end, paint);
      final dx = end.dx - start.dx;
      final dy = end.dy - start.dy;
      final length = math.sqrt(dx * dx + dy * dy);
      if (length < 1) return;
      final angle = math.atan2(dy, dx);
      final headLen = math.max(
        paint.strokeWidth * 3.5,
        math.min(length * 0.35, paint.strokeWidth * 6),
      );
      const headAngle = math.pi / 6;
      final leftWing = Offset(
        end.dx - headLen * math.cos(angle - headAngle),
        end.dy - headLen * math.sin(angle - headAngle),
      );
      final rightWing = Offset(
        end.dx - headLen * math.cos(angle + headAngle),
        end.dy - headLen * math.sin(angle + headAngle),
      );
      canvas.drawLine(end, leftWing, paint);
      canvas.drawLine(end, rightWing, paint);
  }
}
