import 'dart:async';

import '../ssh/ssh_connector.dart';
import '../ssh/ssh_keepalive.dart';

enum SshPathKind { urgent, bulk }

class SshPathEvent {
  const SshPathEvent(
    this.path,
    this.reason,
    this.at, {
    this.inForeground,
    this.backgroundMilliseconds,
    this.trigger,
  });
  final SshPathKind path;
  final String reason;
  final DateTime at;
  final bool? inForeground;
  final int? backgroundMilliseconds;
  final String? trigger;
}

/// Races a replacement against the existing socket. No request timeout can
/// close either transport. Raw inbound bytes and ping replies both prove life.
class SshPath {
  SshPath({
    required this.kind,
    required this.connect,
    required this.onChange,
    required this.onEvent,
    this.beforeRetire,
    this.drain,
    SshConnection? initial,
  }) {
    if (initial != null) _adopt(initial);
  }

  final SshPathKind kind;
  final Future<SshConnection> Function(ConnectionCancellation) connect;
  final void Function() onChange;
  final void Function(SshPathEvent) onEvent;
  final Future<void> Function(SshConnection next)? beforeRetire;
  final Future<void> Function(SshConnection previous)? drain;
  final changes = StreamController<void>.broadcast(sync: true);
  SshConnection? active;
  SshKeepalive? _monitor;
  StreamSubscription<void>? _activity;
  ConnectionCancellation? _candidate;
  Timer? _deadline;
  Timer? _retry;
  bool slow = false;
  bool lost = false;
  bool _closed = false;
  bool _initial = false;
  bool _forwardingFailed = false;
  final _retiring = <SshConnection>{};
  final _socketClosures = Expando<Future<void>>();
  final _stopped = Completer<void>();
  Future<void>? _closing;
  int revision = 0;
  SshConnection? _verifying;
  static const verifyTimeout = Duration(seconds: 4);

  /// Right after a network change a relayed link often needs longer than one
  /// ordinary ping, so both a longer wait and a second try precede a swap.
  static const networkChangeTimeout = Duration(seconds: 8);
  bool get recovering => _candidate != null;

  void _record(String reason) =>
      onEvent(SshPathEvent(kind, reason, DateTime.now().toUtc()));

  void _adopt(SshConnection ssh) {
    active = ssh;
    _forwardingFailed = false;
    lost = false;
    slow = false;
    _monitor?.stop();
    unawaited(_activity?.cancel());
    _monitor = SshKeepalive(
      ping: () async {
        await ssh.probe();
        received(ssh);
      },
      // The silence timer is also overdue after iOS suspends the process.
      onLost: () => unawaited(verify('silent_30s')),
      onSlow: (value) {
        if (_closed || !identical(active, ssh)) return;
        slow = value;
        onChange();
      },
    )..start();
    if (ssh is SshReceiveActivity) {
      _activity = (ssh as SshReceiveActivity).received.listen((_) {
        received(ssh);
      });
    }
    unawaited(
      ssh.done.then<void>(
        (_) => _socketClosed(ssh),
        onError: (Object _) => _socketClosed(ssh),
      ),
    );
  }

  void received(SshConnection source) {
    if (_closed || !identical(source, active)) return;
    _monitor?.received();
    if (_candidate != null && !_forwardingFailed) {
      _cancelRace();
      _record('old_recovered');
      lost = false;
      slow = false;
      onChange();
    }
  }

  void _socketClosed(SshConnection ssh) {
    if (_closed || !identical(active, ssh)) return;
    // A closed socket cannot win the race through a delayed ping completion.
    active = null;
    _monitor?.stop();
    unawaited(ssh.close().catchError((Object _) {}));
    replace('socket_closed');
  }

  void startBulk() {
    if (_closed || active != null || _candidate != null) return;
    _initial = true;
    replace('initial');
  }

  void probe() {
    final ssh = active;
    if (_closed || ssh == null) return;
    unawaited(
      ssh.probe().then<void>((_) => received(ssh), onError: (Object _) {}),
    );
  }

  /// Replaces the socket only if it fails a real ping. Connectivity events and
  /// overdue timers do not prove that the connection is gone.
  Future<void> verify(String reason) async {
    final ssh = active;
    if (_closed) return;
    if (ssh == null) return replace(reason);
    if (identical(_verifying, ssh)) return;
    _verifying = ssh;
    final changed = reason == 'network_changed';
    try {
      for (var attempt = changed ? 2 : 1; attempt > 0; attempt--) {
        try {
          await ssh.probe().timeout(
            changed ? networkChangeTimeout : verifyTimeout,
          );
          if (_closed || !identical(active, ssh)) return;
          _record('probe_ok');
          received(ssh);
          return;
        } catch (_) {
          if (_closed || !identical(active, ssh)) return;
          if (attempt == 1) return replace(reason);
        }
      }
    } finally {
      if (identical(_verifying, ssh)) _verifying = null;
    }
  }

  void replace(String reason) {
    if (_closed) return;
    // Confirmed HTTP-channel failures are not disproved by a keepalive reply
    // or successful exec on the same SSH socket. Keep it until a new one wins.
    if (reason == 'http_path_failed') _forwardingFailed = true;
    if (reason == 'http_path_failed' && _retiring.isNotEmpty) return;
    if (_candidate != null) {
      if (reason != 'network_changed' && reason != 'socket_closed') return;
      _cancelRace();
    }
    if (reason != 'initial') _initial = false;
    if (!_initial) _record(reason);
    _deadline ??= Timer(const Duration(seconds: 30), () {
      if (_closed) return;
      lost = !_initial;
      if (lost) _record('replacement_timeout');
      slow = lost;
      onChange();
    });
    _open();
  }

  void _open() {
    if (_closed) return;
    final cancellation = ConnectionCancellation();
    _candidate = cancellation;
    unawaited(() async {
      try {
        final ssh = await connect(cancellation);
        if (_closed ||
            cancellation.isCancelled ||
            !identical(_candidate, cancellation)) {
          await _closeSocket(ssh);
          return;
        }
        final previous = active;
        _candidate = null; // The winning socket keeps its authentication token.
        _cancelRace();
        _adopt(ssh);
        revision++;
        if (previous != null && !identical(previous, ssh)) {
          _retiring.add(previous);
        }
        try {
          if (previous != null) {
            await Future.any([
              beforeRetire?.call(ssh) ?? Future<void>.value(),
              _stopped.future,
            ]);
          }
          if (_closed || !identical(active, ssh)) return;
          if (!_initial) _record('replacement_ready');
          _initial = false;
          changes.add(null);
          onChange();
          // Notify subscribers before retiring the previous SSH socket.
          if (previous != null && drain != null) {
            await Future.any([drain!(previous), _stopped.future]);
          }
        } finally {
          if (previous != null && _retiring.contains(previous)) {
            await _closeSocket(previous);
            _retiring.remove(previous);
          }
        }
      } catch (_) {
        if (_closed ||
            cancellation.isCancelled ||
            !identical(_candidate, cancellation)) {
          return;
        }
        // A failed bulk connection remains optional. Retry independently without
        // resetting the original 30-second replacement deadline.
        _retry = Timer(const Duration(seconds: 5), _open);
      }
    }());
  }

  void _cancelRace() {
    _candidate?.cancel();
    _candidate = null;
    _deadline?.cancel();
    _deadline = null;
    _retry?.cancel();
    _retry = null;
  }

  Future<void> _closeSocket(SshConnection ssh) =>
      _socketClosures[ssh] ??= Future<void>.sync(ssh.close)
          .catchError((Object _) {});

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    _stopped.complete();
    _cancelRace();
    _monitor?.stop();
    unawaited(_activity?.cancel());
    final connected = active;
    active = null;
    final owned = {?connected, ..._retiring};
    _retiring.clear();
    unawaited(changes.close());
    await Future.wait([for (final ssh in owned) _closeSocket(ssh)]);
  }
}
