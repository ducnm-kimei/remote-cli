import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;

import '../theme/ios_theme.dart';

class StatusDot extends StatefulWidget {
  const StatusDot({
    super.key,
    required this.color,
    required this.label,
    this.pulsing = false,
    this.size = 8,
    this.iconKey,
  });

  final Color color;
  final String label;
  final bool pulsing;
  final double size;
  final Key? iconKey;

  @override
  State<StatusDot> createState() => _StatusDotState();
}

class _StatusDotState extends State<StatusDot>
    with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
    lowerBound: .35,
    value: 1,
  );

  @override
  void initState() {
    super.initState();
    if (widget.pulsing) _pulse.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(StatusDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pulsing == oldWidget.pulsing) return;
    if (widget.pulsing) {
      _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
      _pulse.value = 1;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _pulse,
    child: Icon(
      Icons.circle,
      key: widget.iconKey,
      semanticLabel: widget.label,
      size: widget.size,
      color: IosColors.resolve(widget.color, context),
    ),
  );
}
