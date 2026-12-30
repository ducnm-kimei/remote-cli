import 'dart:async';

import 'package:flutter/widgets.dart';

/// Outages that heal within this long are not worth telling the user about.
const reconnectNoticeDelay = Duration(seconds: 5);

/// Shows [child] only once it has been wanted for [delay] without a break.
class DelayedNotice extends StatefulWidget {
  const DelayedNotice({
    super.key,
    this.delay = reconnectNoticeDelay,
    required this.child,
  });
  final Duration delay;
  final Widget child;

  @override
  State<DelayedNotice> createState() => _DelayedNoticeState();
}

class _DelayedNoticeState extends State<DelayedNotice> {
  Timer? _timer;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _visible = widget.delay == Duration.zero;
    if (!_visible) {
      _timer = Timer(widget.delay, () => setState(() => _visible = true));
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _visible ? widget.child : const SizedBox.shrink();
}
