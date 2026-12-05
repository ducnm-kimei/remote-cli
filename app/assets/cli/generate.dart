import 'dart:io';
import 'dart:math';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('render the original CLI identifiers', () async {
    for (final name in ['opencode', 'claude', 'antigravity']) {
      final recorder = PictureRecorder();
      final canvas = Canvas(recorder);
      final color = switch (name) {
        'opencode' => const Color(0xFF22252C),
        'claude' => const Color(0xFFB65F42),
        _ => const Color(0xFF2159B7),
      };
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(0, 0, 96, 96),
          const Radius.circular(22),
        ),
        Paint()..color = color,
      );
      final ink = Paint()
        ..color = const Color(0xFFFFFFFF)
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      if (name == 'opencode') {
        canvas.drawPath(
          Path()
            ..moveTo(23, 28)
            ..lineTo(41, 46)
            ..lineTo(23, 64),
          ink,
        );
        canvas.drawLine(const Offset(48, 65), const Offset(73, 65), ink);
      } else if (name == 'claude') {
        for (var i = 0; i < 12; i++) {
          final angle = i * pi / 6;
          canvas.drawLine(
            Offset(48 + 10 * cos(angle), 48 + 10 * sin(angle)),
            Offset(48 + 28 * cos(angle), 48 + 28 * sin(angle)),
            ink..strokeWidth = 5,
          );
        }
      } else {
        canvas.drawPath(
          Path()
            ..moveTo(27, 69)
            ..lineTo(48, 24)
            ..lineTo(69, 69)
            ..moveTo(37, 51)
            ..lineTo(59, 51),
          ink..strokeWidth = 6,
        );
        canvas.drawArc(
          const Rect.fromLTWH(14, 29, 69, 43),
          .1,
          pi,
          false,
          ink
            ..strokeWidth = 3
            ..color = const Color(0xFF9DE9FF),
        );
      }
      final image = await recorder.endRecording().toImage(96, 96);
      final data = await image.toByteData(format: ImageByteFormat.png);
      await File('assets/cli/$name.png')
          .writeAsBytes(data!.buffer.asUint8List());
      image.dispose();
    }
  });
}
