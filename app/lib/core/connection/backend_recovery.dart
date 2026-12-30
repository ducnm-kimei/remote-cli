import 'dart:async';

/// Retries one backend's SSE without replacing its HTTP client or SSH transport.
class BackendRecovery {
  BackendRecovery({
    required this.retry,
    required this.onFailure,
    required this.log,
    this.delayFor = defaultDelay,
    this.connectDeadline = const Duration(seconds: 20),
  });

  final Future<void> Function() retry;
  final void Function() onFailure;
  final void Function(String) log;
  final Duration Function(int) delayFor;

  /// How long one attempt may take to show a live stream before it is dropped.
  final Duration connectDeadline;

  /// The last failure was an attempt that never answered, not a closed stream.
  bool stalled = false;
  Timer? _watch;
  Timer? _timer;
  Timer? _stable;
  int _failures = 0;
  bool _running = false;
  bool _closed = false;
  bool _healthy = true;

  static Duration defaultDelay(int attempt) =>
      Duration(seconds: const [1, 2, 5, 10][attempt.clamp(0, 3)]);

  /// Arms the deadline for a stream that has just been asked to open. A stream
  /// that is dropped or hangs without reporting anything must still be retried.
  void watch() {
    if (_closed) return;
    _watch?.cancel();
    _watch = Timer(connectDeadline, () {
      _watch = null;
      _running = false;
      _fail(stalled: true);
    });
  }

  /// The stream delivered something: the attempt did not hang.
  void heard() {
    _watch?.cancel();
    _watch = null;
  }

  void failed() => _fail(stalled: false);

  void _fail({required bool stalled}) {
    if (_closed || _timer != null) return;
    this.stalled = stalled;
    heard();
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
    heard();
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
    watch();
    unawaited(() async {
      try {
        await retry().timeout(connectDeadline);
      } catch (_) {
        failed();
      } finally {
        _running = false;
      }
    }());
  }

  void close() {
    _closed = true;
    _watch?.cancel();
    _timer?.cancel();
    _stable?.cancel();
  }
}

/// Doubling delay for work that keeps being refused, until something changes.
class RetryBackoff {
  RetryBackoff({
    this.first = const Duration(seconds: 5),
    this.slowest = const Duration(minutes: 5),
  }) : current = first;

  final Duration first;
  final Duration slowest;
  Duration current;

  void advance() {
    final next = current * 2;
    current = next > slowest ? slowest : next;
  }

  void reset() => current = first;
}
