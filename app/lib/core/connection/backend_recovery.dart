import 'dart:async';

/// Retries one backend's SSE without replacing its HTTP client or SSH transport.
class BackendRecovery {
  BackendRecovery({
    required this.retry,
    required this.onFailure,
    required this.log,
    this.delayFor = defaultDelay,
  });

  final Future<void> Function() retry;
  final void Function() onFailure;
  final void Function(String) log;
  final Duration Function(int) delayFor;
  Timer? _timer;
  Timer? _stable;
  int _failures = 0;
  bool _running = false;
  bool _closed = false;
  bool _healthy = true;

  static Duration defaultDelay(int attempt) =>
      Duration(seconds: const [1, 2, 5, 10, 30][attempt.clamp(0, 4)]);

  void failed() {
    if (_closed || _timer != null) return;
    _stable?.cancel();
    _healthy = false;
    onFailure();
    final delay = delayFor(_failures++);
    log('reason=sse retry=$_failures delayMs=${delay.inMilliseconds}');
    _timer = Timer(delay, () {
      // Clear a fired timer even when retryNow is a no-op: a slow attempt may
      // still be running, and its own failure must be able to schedule again.
      _timer = null;
      retryNow();
    });
  }

  void connected() {
    if (_closed) return;
    _healthy = true;
    _timer?.cancel();
    _timer = null;
    // A backend accepting then immediately closing SSE must still back off.
    _stable?.cancel();
    _stable = Timer(const Duration(seconds: 30), () => _failures = 0);
  }

  void retryNow() {
    if (_closed || _healthy || _running) return;
    _timer?.cancel();
    _timer = null;
    _running = true;
    unawaited(() async {
      try {
        await retry();
      } catch (_) {
        failed();
      } finally {
        _running = false;
      }
    }());
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _stable?.cancel();
  }
}
