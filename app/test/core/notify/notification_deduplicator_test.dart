import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lane_transition.dart';

void main() {
  final start = DateTime.utc(2026, 12, 5);
  LaneState busy(DateTime at) => LaneState(
    lanes: {
      'lane': Lane(
        id: 'lane',
        title: 'Lane',
        directory: '/project',
        projectId: 'p',
        updatedAt: at,
        busySince: at,
        status: LaneStatus.busy,
      ),
    },
  );
  NotificationIntent evaluate(
    OpencodeEvent event,
    LaneState before,
    LaneState after,
  ) => const NotificationPolicy().evaluate(
    event: event,
    before: before,
    after: after,
    context: NotificationContext(
      serverId: 'server',
      foreground: false,
      now: start,
    ),
  )!;

  for (final kind in [NotificationKind.idle, NotificationKind.error]) {
    test(
      '${kind.name} deduplicates live/recovered events by run, even with different receive times',
      () {
        final seen = NotificationDeduplicator();
        final before = busy(start);
        final event = OpencodeEvent(
          type: kind == NotificationKind.idle
              ? 'session.idle'
              : 'session.error',
          properties: {'sessionID': 'lane', 'error': 'Lỗi API'},
          receivedAt: start.add(const Duration(seconds: 1)),
        );
        final after = apply(before, event);
        final intent = evaluate(event, before, after);
        final first = LaneTransition(
          event: event,
          before: before,
          after: after,
        );
        expect(seen.accept(intent, first), true);
        final replay = OpencodeEvent(
          type: event.type,
          properties: event.properties,
          receivedAt: start.add(const Duration(minutes: 1)),
        );
        final replayIntent = evaluate(replay, before, after);
        expect(replayIntent.id, intent.id);
        expect(
          seen.accept(
            replayIntent,
            LaneTransition(event: replay, before: before, after: after),
          ),
          false,
        );

        // A separate run can complete immediately; it must not hit a lane cooldown.
        final next = busy(start.add(const Duration(seconds: 2)));
        final nextAfter = apply(next, event);
        final nextIntent = evaluate(event, next, nextAfter);
        expect(nextIntent.id, isNot(intent.id));
        expect(
          seen.accept(
            nextIntent,
            LaneTransition(event: event, before: next, after: nextAfter),
          ),
          true,
        );
      },
    );
  }

  test('explicit run IDs survive receive and lane timestamp changes', () {
    final seen = NotificationDeduplicator();
    for (var i = 0; i < 3; i++) {
      final event = OpencodeEvent(
        type: 'session.error',
        receivedAt: start.add(Duration(minutes: i)),
        properties: {'sessionID': 'lane', 'runID': 'run-1', 'error': 'Lỗi'},
      );
      final before = busy(start.add(Duration(minutes: i)));
      final after = apply(before, event);
      final intent = evaluate(event, before, after);
      expect(intent.runId, 'run-1');
      expect(
        seen.accept(
          intent,
          LaneTransition(event: event, before: before, after: after),
        ),
        i == 0,
      );
    }
  });

  test('request identity includes server, session and kind and is shared by banner/system', () {
    final seen = NotificationDeduplicator();
    final state = busy(start);
    final transition = LaneTransition(
      event: const OpencodeEvent(type: 'question.asked'),
      before: state,
      after: state,
    );
    NotificationIntent request(
      String server,
      String lane,
      NotificationKind kind,
      NotificationDelivery delivery,
    ) => NotificationIntent(
      kind: kind,
      target: NotificationPayload(serverId: server, sessionId: lane),
      title: '',
      body: '',
      requestId: 'request-1',
      delivery: delivery,
    );
    final banner = request(
      'a',
      'lane',
      NotificationKind.question,
      NotificationDelivery.banner,
    );
    final system = request(
      'a',
      'lane',
      NotificationKind.question,
      NotificationDelivery.system,
    );
    expect(seen.accept(banner, transition), true);
    expect(seen.accept(system, transition), false);
    expect(
      seen.accept(
        request(
          'b',
          'lane',
          NotificationKind.question,
          NotificationDelivery.system,
        ),
        transition,
      ),
      true,
    );
    expect(
      seen.accept(
        request(
          'a',
          'other',
          NotificationKind.question,
          NotificationDelivery.system,
        ),
        transition,
      ),
      true,
    );
    expect(
      seen.accept(
        request(
          'a',
          'lane',
          NotificationKind.permission,
          NotificationDelivery.system,
        ),
        transition,
      ),
      true,
    );
  });
}
