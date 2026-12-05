import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lane_transition.dart';

void main() {
  test('stale stop notifies once for the running lane and can be disabled', () {
    final now = DateTime.utc(2026, 12, 5, 1);
    final lane = Lane(
      id: 'lane',
      title: 'API',
      directory: '/repo',
      projectId: 'project',
      status: LaneStatus.busy,
      updatedAt: now,
      busySince: now.subtract(const Duration(hours: 1)),
      lastActivityAt: now.subtract(const Duration(hours: 1)),
    );
    final state = LaneState(lanes: {'lane': lane});
    final event = OpencodeEvent(
      type: 'session.stale',
      directory: '/repo',
      receivedAt: now,
      properties: {
        'sessionID': 'lane',
        'thresholdMinutes': 60,
        'runID': 'run-1',
      },
    );
    final transition = LaneTransition(
      event: event,
      before: state,
      after: state,
    );
    final context = NotificationContext(
      serverId: 'server',
      foreground: false,
      now: now,
    );
    final intent = const NotificationPolicy().evaluate(
      event: event,
      before: state,
      after: state,
      context: context,
    );

    expect(intent?.kind, NotificationKind.stale);
    expect(intent?.title, '⏹ API: đã tự dừng vì không phản hồi 60 phút');
    expect(intent?.body, isEmpty);
    final deduplicator = NotificationDeduplicator();
    expect(deduplicator.accept(intent!, transition), isTrue);
    expect(deduplicator.accept(intent, transition), isFalse);
    expect(
      const NotificationPolicy().evaluate(
        event: event,
        before: state,
        after: state,
        context: NotificationContext(
          serverId: 'server',
          foreground: false,
          now: now,
          disabledKinds: {NotificationKind.stale},
        ),
      ),
      isNull,
    );
  });
}
