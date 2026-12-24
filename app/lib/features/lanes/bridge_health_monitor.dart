import 'dart:async';

/// Watches `/info` without touching the transport: three consecutive timeouts
/// raise an "unresponsive" notice, and the first answer clears it. It never
/// restarts the bridge; the user decides with the explicit restart button.
class BridgeHealthMonitor {
  BridgeHealthMonitor({
    required this.probe,
    required this.onUnresponsive,
    this.interval = const Duration(seconds: 15),
    this.threshold = 3,
    this.timerFactory,
    this.shouldProbe,
  });

  final Future<bool> Function() probe;
  final void Function(bool unresponsive) onUnresponsive;
  final Duration interval;
  final int threshold;
  final Timer Function(Duration, void Function())? timerFactory;
  final bool Function()? shouldProbe;

  Timer? _timer;
  int _failures = 0;
  bool _reported = false;
  bool _checking = false;

  void start() {
    if (_timer != null) return;
    final create =
        timerFactory ??
        (duration, callback) => Timer.periodic(duration, (_) => callback());
    _timer = create(interval, () {
      if (shouldProbe?.call() != false) unawaited(check());
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<bool> check() async {
    if (_checking) return false;
    _checking = true;
    bool healthy;
    try {
      healthy = await probe();
    } catch (_) {
      healthy = false;
    } finally {
      _checking = false;
    }
    if (healthy) {
      _failures = 0;
      if (_reported) {
        _reported = false;
        onUnresponsive(false);
      }
      return true;
    }
    _failures++;
    if (_failures >= threshold && !_reported) {
      _reported = true;
      onUnresponsive(true);
    }
    return false;
  }
}
