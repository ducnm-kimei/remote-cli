import 'dart:async';

class SshKeepalive {
  SshKeepalive({
    required this.ping,
    required this.onLost,
    this.onSlow,
    this.interval = const Duration(seconds: 5),
    this.responseTimeout = const Duration(seconds: 30),
  });

  final Future<void> Function() ping;
  final void Function() onLost;
  final void Function(bool)? onSlow;
  final Duration interval;
  final Duration responseTimeout;
  Timer? _timer;
  Timer? _slowTimer;
  Timer? _silenceTimer;
  bool _checking = false;
  bool _stopped = false;
  bool _slow = false;

  void start() {
    received();
    _timer ??= Timer.periodic(interval, (_) => unawaited(_check()));
  }

  void received() {
    if (_stopped) return;
    _slowTimer?.cancel();
    _silenceTimer?.cancel();
    if (_slow) onSlow?.call(false);
    _slow = false;
    _slowTimer = Timer(const Duration(seconds: 10), () {
      _slow = true;
      onSlow?.call(true);
    });
    _silenceTimer = Timer(responseTimeout, onLost);
  }

  Future<void> _check() async {
    if (_stopped || _checking) return;
    _checking = true;
    try {
      await ping();
      received();
    } catch (_) {
      // A failed probe is not a socket close. Only inbound silence authorizes
      // a competing connection; the owner keeps the old socket during the race.
    } finally {
      _checking = false;
    }
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _slowTimer?.cancel();
    _silenceTimer?.cancel();
    _timer = null;
  }
}
