import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

/// Poll only while Chat is visible and foregrounded. Schedule after completion
/// so slow requests never overlap; failures back off up to two minutes.
class SessionPolling extends StatefulWidget {
  const SessionPolling({
    super.key,
    required this.child,
    required this.onPoll,
    this.interval = const Duration(seconds: 4),
    this.enabled = true,
  });

  final Widget child;
  final Future<bool> Function() onPoll;
  // null loads once when the tab becomes visible; it never starts a list timer.
  final Duration? interval;
  final bool enabled;

  @override
  State<SessionPolling> createState() => _SessionPollingState();
}

class _SessionPollingState extends State<SessionPolling>
    with WidgetsBindingObserver {
  Timer? _timer;
  GoRouteInformationProvider? _route;
  bool _active = false;
  bool _running = false;
  int _failures = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = GoRouter.maybeOf(context)?.routeInformationProvider;
    if (!identical(route, _route)) {
      _route?.removeListener(_sync);
      _route = route;
      _route?.addListener(_sync);
    }
    _sync();
  }

  @override
  void didUpdateWidget(SessionPolling oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.interval != widget.interval) {
      _timer?.cancel();
      _timer = null;
    }
    _sync();
    if (oldWidget.interval != widget.interval) _schedule();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _sync();

  void _sync() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final path = _route?.value.uri.path;
    final chatTab =
        path == null ||
        path == '/chat' ||
        path.startsWith('/chat/') ||
        RegExp(r'^/servers/[^/]+/lanes/').hasMatch(path);
    final active =
        widget.enabled &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        chatTab;
    if (_active == active) return;
    _active = active;
    _timer?.cancel();
    _timer = null;
    if (active && !_running) {
      if (widget.interval == null) {
        scheduleMicrotask(_poll);
      } else {
        _schedule();
      }
    }
  }

  void _schedule() {
    if (!mounted ||
        !_active ||
        _running ||
        _timer != null ||
        widget.interval == null) {
      return;
    }
    final seconds = (widget.interval!.inSeconds * (1 << _failures.clamp(0, 4)))
        .clamp(1, 120);
    _timer = Timer(Duration(seconds: seconds), _poll);
  }

  Future<void> _poll() async {
    _timer = null;
    if (!mounted || !_active || _running) return;
    _running = true;
    try {
      final success = await widget.onPoll();
      _failures = success ? 0 : _failures + 1;
    } catch (_) {
      _failures++;
    } finally {
      _running = false;
      _schedule();
    }
  }

  @override
  void dispose() {
    _active = false;
    _timer?.cancel();
    _route?.removeListener(_sync);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
