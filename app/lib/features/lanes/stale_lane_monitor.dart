import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'lane_state.dart';

typedef StaleLaneTimerFactory = Timer Function(
  Duration interval,
  VoidCallback callback,
);

Timer _periodicStaleLaneTimer(Duration interval, VoidCallback callback) =>
    Timer.periodic(interval, (_) => callback());

final staleLaneTimerFactoryProvider = Provider<StaleLaneTimerFactory>(
  (ref) => _periodicStaleLaneTimer,
);

final staleLaneClockProvider = Provider<DateTime Function()>(
  (ref) =>
      () => DateTime.now().toUtc(),
);

Duration? staleLaneAge(Lane lane, DateTime now) {
  if (lane.status != LaneStatus.busy ||
      lane.needsAttention ||
      lane.archivedAt != null ||
      lane.lastActivityAt == null) {
    return null;
  }
  final elapsed = now.difference(lane.lastActivityAt!);
  return elapsed >= const Duration(minutes: 15) ? elapsed : null;
}

String? staleLaneLabel(Lane lane, DateTime now) {
  if (lane.liveKind == 'headless') return null;
  final age = staleLaneAge(lane, now);
  return age == null ? null : 'Không phản hồi ${age.inMinutes} phút';
}

class StaleLaneMonitor {
  StaleLaneMonitor({
    required this.lanes,
    required this.enabled,
    required this.thresholdMinutes,
    required this.isExcluded,
    required this.onStale,
    DateTime Function()? now,
    StaleLaneTimerFactory? timerFactory,
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _timerFactory = timerFactory ?? _periodicTimer;

  static const interval = Duration(minutes: 1);

  final List<Lane> Function() lanes;
  final bool Function() enabled;
  final int Function() thresholdMinutes;
  final bool Function(Lane lane) isExcluded;
  final Future<void> Function(Lane lane, int thresholdMinutes) onStale;
  final DateTime Function() _now;
  final StaleLaneTimerFactory _timerFactory;
  final Map<String, String> _runs = {};
  final Set<String> _attempted = {};
  Timer? _timer;
  bool _checking = false;
  int _generation = 0;

  bool get isRunning => _timer?.isActive ?? false;

  static Timer _periodicTimer(Duration interval, VoidCallback callback) =>
      _periodicStaleLaneTimer(interval, callback);

  void start() {
    if (isRunning) return;
    final generation = ++_generation;
    _timer = _timerFactory(interval, () {
      if (generation == _generation) unawaited(check());
    });
    unawaited(check());
  }

  void stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  Future<void> check() async {
    if (_checking || !enabled()) return;
    _checking = true;
    final generation = _generation;
    try {
      final current = lanes();
      final activeIds = <String>{};
      for (final candidate in current) {
        if (generation != _generation || !enabled()) return;
        // Earlier aborts can await I/O while another lane resumes streaming.
        final lane = lanes()
            .where((lane) => lane.id == candidate.id)
            .firstOrNull;
        if (lane == null) continue;
        if (lane.status != LaneStatus.busy) {
          final run = _runs.remove(lane.id);
          if (run != null) _attempted.remove('${lane.id}/$run');
          continue;
        }
        final run = (lane.busySince ?? lane.lastActivityAt ?? lane.updatedAt)
            .microsecondsSinceEpoch
            .toString();
        final previousRun = _runs[lane.id];
        if (previousRun != null && previousRun != run) {
          _attempted.remove('${lane.id}/$previousRun');
        }
        _runs[lane.id] = run;
        activeIds.add(lane.id);
        final key = '${lane.id}/$run';
        final threshold = thresholdMinutes();
        final age = staleLaneAge(lane, _now());
        if (age == null ||
            age < Duration(minutes: threshold) ||
            isExcluded(lane) ||
            !_attempted.add(key)) {
          continue;
        }
        await onStale(lane, threshold);
        if (generation != _generation) return;
      }
      for (final id in _runs.keys.toList()) {
        if (!activeIds.contains(id)) {
          final run = _runs.remove(id);
          if (run != null) _attempted.remove('$id/$run');
        }
      }
    } finally {
      _checking = false;
    }
  }
}
