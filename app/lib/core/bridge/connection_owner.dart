import 'dart:async';

import 'bootstrap.dart';

/// Serializes ownership across provider rebuilds, including an open that
/// completes after its provider was disposed. Only one local listener may live.
class BridgeConnectionOwner {
  Future<void>? _tail;
  RcBridgeConnection? _current;

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    void finish() {
      if (identical(_tail, done.future)) _tail = null;
      done.complete();
    }

    // Start an idle owner immediately, but publish the queue gate first so
    // reentrant invalidation cannot open another listener alongside it.
    final result = previous == null
        ? Future<T>.sync(operation)
        : previous.then((_) => operation());
    unawaited(
      result.then<void>(
        (_) => finish(),
        onError: (Object _, StackTrace _) => finish(),
      ),
    );
    return result;
  }

  Future<RcBridgeConnection?> open(
    Future<RcBridgeConnection> Function() create, {
    required bool Function() isCurrent,
  }) => _serialize(() async {
    if (!isCurrent()) return null;
    final previous = _current;
    if (previous != null) await previous.close();
    _current = null;
    if (!isCurrent()) return null;
    final connection = await create();
    _current = connection;
    if (!isCurrent()) {
      await connection.close();
      _current = null;
      return null;
    }
    return connection;
  });

  Future<void> close(RcBridgeConnection connection) => _serialize(() async {
    await connection.close();
    if (identical(_current, connection)) _current = null;
  });
}
