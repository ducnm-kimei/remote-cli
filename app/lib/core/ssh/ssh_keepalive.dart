import 'dart:async';

class SshKeepalive {
  SshKeepalive({
    required this.ping,
    required this.onLost,
    this.interval = const Duration(seconds: 15),
    this.responseTimeout = const Duration(seconds: 10),
  });

  final Future<void> Function() ping;
  final void Function() onLost;
  final Duration interval;
  final Duration responseTimeout;
  Timer? _timer;
  bool _checking = false;
  bool _stopped = false;
  int _failures = 0;

  void start() {
    _timer ??= Timer.periodic(interval, (_) => unawaited(_check()));
  }

  Future<void> _check() async {
    if (_stopped || _checking) return;
    _checking = true;
    try {
      await ping().timeout(responseTimeout);
      _failures = 0;
    } catch (_) {
      if (!_stopped && ++_failures >= 2) {
        stop();
        onLost();
      }
    } finally {
      _checking = false;
    }
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }
}
