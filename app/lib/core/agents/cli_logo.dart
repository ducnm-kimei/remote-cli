import 'package:flutter/widgets.dart';

import 'agent_backend_id.dart';

class CliLogo extends StatelessWidget {
  const CliLogo(this.backend, {super.key, this.size = 24});
  final AgentBackendId backend;
  final double size;

  @override
  Widget build(BuildContext context) => backend.asset == null
      ? Semantics(
          key: ValueKey('cli-logo-${backend.name}'),
          label: backend.label,
          image: true,
          child: CustomPaint(
            size: Size.square(size),
            painter: const _CodexLogoPainter(),
          ),
        )
      : Image.asset(
          backend.asset!,
          key: ValueKey('cli-logo-${backend.name}'),
          width: size,
          height: size,
          semanticLabel: backend.label,
        );
}

// Original identifier matching assets/cli/codex.svg, without a new asset bundle.
class _CodexLogoPainter extends CustomPainter {
  const _CodexLogoPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 96, size.height / 96);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(0, 0, 96, 96),
        const Radius.circular(22),
      ),
      Paint()..color = const Color(0xFF171A1E),
    );
    canvas.drawPath(
      Path()
        ..moveTo(62, 28)
        ..lineTo(42, 28)
        ..lineTo(24, 48)
        ..lineTo(42, 68)
        ..lineTo(62, 68)
        ..moveTo(69, 36)
        ..lineTo(57, 60),
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_CodexLogoPainter oldDelegate) => false;
}
