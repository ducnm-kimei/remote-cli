import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';

class ManualTimer implements Timer {
  ManualTimer(this.callback);

  final void Function() callback;
  bool active = true;
  int ticks = 0;

  void fire() {
    if (!active) return;
    ticks++;
    callback();
  }

  @override
  void cancel() => active = false;

  @override
  bool get isActive => active;

  @override
  int get tick => ticks;
}

Lane busyLane(
  DateTime activity, {
  int questions = 0,
  int permissions = 0,
  DateTime? busySince,
}) => Lane(
  id: 'lane',
  title: 'API',
  directory: '/repo',
  projectId: 'project',
  status: LaneStatus.busy,
  updatedAt: activity,
  lastActivityAt: activity,
  busySince: busySince ?? activity,
  pendingQuestion: questions,
  pendingPermission: permissions,
);

void main() {
  test(
    'busy lane idle for 61 minutes is auto-stopped once for its run',
    () async {
      final started = DateTime.utc(2026, 12, 5);
      var now = started.add(const Duration(minutes: 59));
      var lane = busyLane(started);
      var aborted = 0;
      final monitor = StaleLaneMonitor(
        lanes: () => [lane],
        enabled: () => true,
        thresholdMinutes: () => 60,
        isExcluded: (_) => false,
        now: () => now,
        onStale: (candidate, threshold) async {
          expect(candidate.id, 'lane');
          expect(threshold, 60);
          aborted++;
        },
      );

      await monitor.check();
      expect(aborted, 0);
      now = started.add(const Duration(minutes: 61));
      await monitor.check();
      await monitor.check();
      now = now.add(const Duration(minutes: 10));
      await monitor.check();

      expect(aborted, 1);
      lane = lane.copyWith(status: LaneStatus.idle);
      await monitor.check();
      lane = busyLane(
        now.subtract(const Duration(minutes: 61)),
        busySince: now.subtract(const Duration(minutes: 61)),
      );
      await monitor.check();
      expect(aborted, 2);
    },
  );

  test(
    'stream activity every ten minutes keeps a three-hour run active',
    () async {
      final started = DateTime.utc(2026, 12, 5);
      var now = started;
      var lane = busyLane(started);
      var aborted = 0;
      final monitor = StaleLaneMonitor(
        lanes: () => [lane],
        enabled: () => true,
        thresholdMinutes: () => 60,
        isExcluded: (_) => false,
        now: () => now,
        onStale: (_, _) async {
          aborted++;
        },
      );

      for (var step = 1; step <= 18; step++) {
        now = started.add(Duration(minutes: step * 10));
        lane = lane.copyWith(lastActivityAt: now, updatedAt: now);
        await monitor.check();
      }

      expect(now.difference(started), const Duration(hours: 3));
      expect(aborted, 0);
    },
  );

  test('a pending question protects a lane even after five hours', () async {
    final started = DateTime.utc(2026, 12, 5);
    var aborted = 0;
    final lane = busyLane(started, questions: 1);
    final monitor = StaleLaneMonitor(
      lanes: () => [lane],
      enabled: () => true,
      thresholdMinutes: () => 60,
      isExcluded: (_) => false,
      now: () => started.add(const Duration(hours: 5)),
      onStale: (_, _) async {
        aborted++;
      },
    );

    await monitor.check();

    expect(aborted, 0);
    expect(staleLaneLabel(lane, started.add(const Duration(hours: 5))), isNull);
  });

  test('pending permission protects a lane after five hours', () async {
    final started = DateTime.utc(2026, 12, 5);
    final lane = busyLane(started, permissions: 1);
    var aborted = 0;
    final monitor = StaleLaneMonitor(
      lanes: () => [lane],
      enabled: () => true,
      thresholdMinutes: () => 60,
      isExcluded: (_) => false,
      now: () => started.add(const Duration(hours: 5)),
      onStale: (_, _) async => aborted++,
    );
    await monitor.check();
    expect(aborted, 0);
    expect(staleLaneLabel(lane, started.add(const Duration(hours: 5))), isNull);
  });

  for (final threshold in [15, 30, 60, 120]) {
    test('stops at the configured $threshold-minute boundary', () async {
      final started = DateTime.utc(2026, 12, 5);
      var now = started.add(Duration(minutes: threshold - 1));
      var aborted = 0;
      final monitor = StaleLaneMonitor(
        lanes: () => [busyLane(started)],
        enabled: () => true,
        thresholdMinutes: () => threshold,
        isExcluded: (_) => false,
        now: () => now,
        onStale: (_, minutes) async {
          expect(minutes, threshold);
          aborted++;
        },
      );
      await monitor.check();
      expect(aborted, 0);
      now = started.add(Duration(minutes: threshold));
      await monitor.check();
      await monitor.check();
      expect(aborted, 1);
    });
  }

  test('rechecks other lanes after awaiting an abort', () async {
    final started = DateTime.utc(2026, 12, 5);
    final now = started.add(const Duration(minutes: 61));
    var second = Lane(
      id: 'second',
      title: 'Second',
      directory: '/repo',
      projectId: 'project',
      status: LaneStatus.busy,
      updatedAt: started,
      lastActivityAt: started,
      busySince: started,
    );
    final gate = Completer<void>();
    final aborted = <String>[];
    final monitor = StaleLaneMonitor(
      lanes: () => [busyLane(started), second],
      enabled: () => true,
      thresholdMinutes: () => 60,
      isExcluded: (_) => false,
      now: () => now,
      onStale: (lane, _) async {
        aborted.add(lane.id);
        await gate.future;
      },
    );
    final checking = monitor.check();
    second = second.copyWith(lastActivityAt: now);
    gate.complete();
    await checking;
    expect(aborted, ['lane']);
  });

  test('disconnect cancels the minute timer and reconnect uses fresh snapshot time', () async {
    final started = DateTime.utc(2026, 12, 5);
    var now = started;
    var lane = busyLane(started);
    var aborted = 0;
    ManualTimer? timer;
    final monitor = StaleLaneMonitor(
      lanes: () => [lane],
      enabled: () => true,
      thresholdMinutes: () => 60,
      isExcluded: (_) => false,
      now: () => now,
      timerFactory: (interval, callback) => timer = ManualTimer(callback),
      onStale: (_, _) async {
        aborted++;
      },
    );

    monitor.start();
    now = started.add(const Duration(minutes: 61));
    timer!.fire();
    await Future<void>.delayed(Duration.zero);
    expect(aborted, 1);
    monitor.stop();
    expect(monitor.isRunning, isFalse);
    now = now.add(const Duration(minutes: 1));
    timer!.fire();
    await Future<void>.delayed(Duration.zero);
    expect(aborted, 1);

    lane = busyLane(now.subtract(const Duration(minutes: 10)));
    await monitor.check();
    expect(aborted, 1);
    expect(staleLaneLabel(lane, now), isNull);
  });

  test(
    'disabled auto-stop preserves the warning label without aborting',
    () async {
      final now = DateTime.utc(2026, 12, 5, 1);
      final lane = busyLane(now.subtract(const Duration(minutes: 23)));
      var aborted = 0;
      final monitor = StaleLaneMonitor(
        lanes: () => [lane],
        enabled: () => false,
        thresholdMinutes: () => 60,
        isExcluded: (_) => false,
        now: () => now,
        onStale: (_, _) async {
          aborted++;
        },
      );

      await monitor.check();

      expect(aborted, 0);
      expect(staleLaneLabel(lane, now), 'Không phản hồi 23 phút');
    },
  );
}
