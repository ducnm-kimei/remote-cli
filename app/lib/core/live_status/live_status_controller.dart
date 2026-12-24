import 'dart:async';

import 'live_status_channel.dart';
import 'live_status_summary.dart';

typedef LiveStatusClock = DateTime Function();
typedef AndroidNotificationUpdater =
    Future<void> Function({
      required String title,
      required String text,
      String? deepLink,
    });

/// Coordinates throttling and lifecycle for iOS Live Activity & Android
/// foreground status notification.
///
/// - Drops updates when [LiveStatusSummary] is unchanged (elapsed timers are
///   rendered natively by iOS `Text(timerInterval:)`).
/// - Throttles normal updates to at most once every [minUpdateInterval] (5s).
/// - Sends transitions into `waiting` or `errored` immediately with `alert: true`.
/// - Maintains at most ONE Activity at any time, reusing existing activities on
///   app restart and respecting user dismissal until the next background entry.
class LiveStatusController {
  LiveStatusController({
    required this.channel,
    this.androidUpdater,
    LiveStatusClock? clock,
    this.minUpdateInterval = const Duration(seconds: 5),
    this.idleEndDelay = const Duration(minutes: 2),
    this.staleOffset = const Duration(minutes: 2),
    this.finishedDismissAfterSeconds = 2 * 60,
  }) : _clock = clock ?? DateTime.now;

  final LiveActivityChannel channel;
  final AndroidNotificationUpdater? androidUpdater;
  final LiveStatusClock _clock;
  final Duration minUpdateInterval;
  final Duration idleEndDelay;
  final Duration staleOffset;
  final int finishedDismissAfterSeconds;

  LiveActivityMode _mode = LiveActivityMode.auto;
  bool _inBackground = false;
  bool _dismissedByUser = false;
  bool _disposed = false;
  String? _activeId;

  LiveStatusSummary _latest = LiveStatusSummary.empty;
  LiveStatusSummary? _lastSent;
  DateTime? _lastSentAt;
  final Map<String, DateTime> _runningStartedAt = {};

  Timer? _throttleTimer;
  Timer? _idleEndTimer;
  Future<void> _serial = Future.value();

  String? get activeActivityId => _activeId;
  LiveActivityMode get mode => _mode;

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _serial.then((_) async {
      if (!_disposed) await task();
    });
    _serial = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  /// Reconciles any pre-existing Activity left running across app restarts.
  Future<void> reconcileOnLaunch() => _enqueue(() async {
    final existing = await channel.current();
    if (existing == null) return;
    _activeId = existing;
    if (_mode == LiveActivityMode.off) {
      await _endInternal(headlineOverride: 'Đã xong');
    }
  });

  Future<void> setMode(LiveActivityMode mode) {
    _mode = mode;
    return _enqueue(() async {
      if (mode == LiveActivityMode.off) {
        _cancelTimers();
        if (_activeId != null) {
          await _endInternal(headlineOverride: 'Đã xong');
        }
        return;
      }
      if (mode == LiveActivityMode.always &&
          _latest.connectionState != LiveConnectionState.offline) {
        _dismissedByUser = false;
        await _ensureStartedOrUpdated(_latest, urgent: false);
      }
    });
  }

  Future<void> onAppLifecycleChanged({required bool inBackground}) {
    _inBackground = inBackground;
    if (inBackground) {
      // Allow restarting on the next background transition even if user previously dismissed.
      _dismissedByUser = false;
    }
    return _enqueue(() async {
      if (_mode == LiveActivityMode.off) return;
      if (!inBackground &&
          _mode == LiveActivityMode.auto &&
          _activeId != null &&
          !_latest.hasActiveWork) {
        await _endInternal(headlineOverride: 'Hoàn thành');
        return;
      }
      if (_shouldStartNow(_latest)) {
        await _ensureStartedOrUpdated(_latest, urgent: false);
      }
    });
  }

  /// Normalizes each running lane's `startedAt` onto the local device clock
  /// when the lane first enters `running`, preventing PC↔iPhone clock skew and
  /// avoiding timer resets whenever `updatedAt` changes mid-turn.
  LiveStatusSummary _withLocalRunningTimers(LiveStatusSummary summary) {
    final activeRunningKeys = <String>{};
    final now = _clock();
    final updatedLanes = <LiveLaneItem>[];
    for (final lane in summary.lanes) {
      final key = '${lane.serverId}:${lane.sessionId}';
      if (lane.phase == LiveLanePhase.running) {
        activeRunningKeys.add(key);
        final started = _runningStartedAt.putIfAbsent(key, () => now);
        updatedLanes.add(
          LiveLaneItem(
            serverId: lane.serverId,
            sessionId: lane.sessionId,
            title: lane.title,
            project: lane.project,
            cli: lane.cli,
            phase: lane.phase,
            startedAt: started,
            detail: lane.detail,
            deepLink: lane.deepLink,
          ),
        );
      } else {
        updatedLanes.add(lane);
      }
    }
    _runningStartedAt.removeWhere((k, _) => !activeRunningKeys.contains(k));
    return LiveStatusSummary(
      running: summary.running,
      waiting: summary.waiting,
      errored: summary.errored,
      doneRecently: summary.doneRecently,
      connectionState: summary.connectionState,
      lanes: updatedLanes,
    );
  }

  Future<void> onSummaryChanged(LiveStatusSummary incoming) {
    final next = _withLocalRunningTimers(incoming);
    final previous = _latest;
    _latest = next;

    // Ignore no-op updates (e.g. only wall-clock time passing).
    if (_lastSent != null && _lastSent == next && _activeId != null) {
      _updateIdleTimer(next);
      return _serial;
    }

    final urgent = _isUrgentTransition(previous, next);
    return _enqueue(() async {
      _updateIdleTimer(next);

      if (_mode == LiveActivityMode.off) return;

      if (_activeId == null) {
        if (_shouldStartNow(next)) {
          await _ensureStartedOrUpdated(next, urgent: urgent);
        }
        await _syncAndroid(next, urgent: urgent);
        return;
      }

      await _scheduleOrSend(next, urgent: urgent);
    });
  }

  bool _shouldStartNow(LiveStatusSummary summary) {
    if (_dismissedByUser || _mode == LiveActivityMode.off) return false;
    if (_mode == LiveActivityMode.always) {
      return summary.connectionState != LiveConnectionState.offline;
    }
    // LiveActivityMode.auto: start when backgrounded and at least 1 lane is running or waiting.
    return _inBackground && summary.hasActiveWork;
  }

  bool _isUrgentTransition(LiveStatusSummary prev, LiveStatusSummary next) {
    if (next.waiting > prev.waiting || next.errored > prev.errored) {
      return true;
    }
    final prevUrgentIds = {
      for (final lane in prev.lanes)
        if (lane.phase == LiveLanePhase.waiting ||
            lane.phase == LiveLanePhase.errored)
          '${lane.serverId}:${lane.sessionId}:${lane.phase.name}',
    };
    for (final lane in next.lanes) {
      if ((lane.phase == LiveLanePhase.waiting ||
              lane.phase == LiveLanePhase.errored) &&
          !prevUrgentIds.contains(
            '${lane.serverId}:${lane.sessionId}:${lane.phase.name}',
          )) {
        return true;
      }
    }
    return false;
  }

  Future<void> _ensureStartedOrUpdated(
    LiveStatusSummary summary, {
    required bool urgent,
  }) async {
    if (_activeId == null) {
      // Check if an existing Activity already exists before starting a new one.
      final existing = await channel.current();
      if (existing != null) {
        _activeId = existing;
      }
    }
    if (_activeId == null) {
      final now = _clock();
      final payload = summary.toChannelPayload(
        staleAt: now.add(staleOffset),
        alert: urgent,
      );
      final started = await channel.start(payload);
      if (started != null) {
        _activeId = started;
        _lastSent = summary;
        _lastSentAt = now;
        _updateIdleTimer(summary);
      }
      await _syncAndroid(summary, urgent: urgent);
      return;
    }
    await _scheduleOrSend(summary, urgent: urgent);
  }

  Future<void> _scheduleOrSend(
    LiveStatusSummary summary, {
    required bool urgent,
  }) async {
    if (_lastSent != null && _lastSent == summary) return;
    final now = _clock();
    final last = _lastSentAt;
    if (!urgent && last != null && now.difference(last) < minUpdateInterval) {
      final remaining = minUpdateInterval - now.difference(last);
      _throttleTimer ??= Timer(remaining, () {
        _throttleTimer = null;
        unawaited(
          _enqueue(() async {
            if (_activeId != null && _lastSent != _latest) {
              await _sendUpdateNow(_latest, alert: false);
            }
            await _syncAndroid(_latest, urgent: false);
          }),
        );
      });
      return;
    }
    _throttleTimer?.cancel();
    _throttleTimer = null;
    await _sendUpdateNow(summary, alert: urgent);
    await _syncAndroid(summary, urgent: urgent);
  }

  Future<void> _sendUpdateNow(
    LiveStatusSummary summary, {
    required bool alert,
  }) async {
    final id = _activeId;
    if (id == null) return;
    final now = _clock();
    final payload = summary.toChannelPayload(
      staleAt: now.add(staleOffset),
      alert: alert,
    );
    final ok = await channel.update(id, payload);
    if (!ok) {
      // User swiped away or system terminated the Live Activity.
      _activeId = null;
      _dismissedByUser = true;
      _cancelTimers();
      return;
    }
    _lastSent = summary;
    _lastSentAt = now;
  }

  void _updateIdleTimer(LiveStatusSummary summary) {
    if (_mode != LiveActivityMode.auto || _activeId == null) {
      _idleEndTimer?.cancel();
      _idleEndTimer = null;
      return;
    }
    if (summary.hasActiveWork) {
      _idleEndTimer?.cancel();
      _idleEndTimer = null;
      return;
    }
    _idleEndTimer ??= Timer(idleEndDelay, () {
      _idleEndTimer = null;
      unawaited(
        _enqueue(() async {
          if (_mode == LiveActivityMode.auto &&
              _activeId != null &&
              !_latest.hasActiveWork) {
            await _endInternal(headlineOverride: 'Hoàn thành');
          }
        }),
      );
    });
  }

  Future<void> _endInternal({required String headlineOverride}) async {
    final id = _activeId;
    if (id == null) return;
    _activeId = null;
    _cancelTimers();
    final now = _clock();
    final payload = _latest.toChannelPayload(
      staleAt: now.add(staleOffset),
      alert: false,
      headlineOverride: headlineOverride,
      dismissAfterSeconds: finishedDismissAfterSeconds,
    );
    await channel.end(id, payload);
    _lastSent = null;
    _lastSentAt = null;
  }

  Future<void> _syncAndroid(
    LiveStatusSummary summary, {
    required bool urgent,
  }) async {
    final updater = androidUpdater;
    if (updater == null) return;
    final top = summary.lanes.firstOrNull;
    final text = top == null
        ? 'Nhận thông báo từ mọi lane đang kết nối.'
        : '${top.title} · ${top.project} (${top.cli})';
    await updater(
      title: summary.headline,
      text: text,
      deepLink: summary.primaryDeepLink,
    );
  }

  void _cancelTimers() {
    _throttleTimer?.cancel();
    _throttleTimer = null;
    _idleEndTimer?.cancel();
    _idleEndTimer = null;
  }

  Future<void> dispose() async {
    _disposed = true;
    _cancelTimers();
    await _serial;
  }
}
