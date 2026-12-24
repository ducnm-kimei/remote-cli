import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lane_transition.dart';
import 'package:remote_cli/features/lanes/reconnect_snapshot_diff.dart';

void main() {
  final now = DateTime.utc(2026, 12, 4, 12);
  Lane lane(String id, {LaneStatus status = LaneStatus.idle}) => Lane(
    id: id,
    title: 'Lane $id',
    directory: '/project',
    projectId: 'p',
    updatedAt: now,
    createdAt: now,
    busySince: now.subtract(const Duration(minutes: 1)),
    status: status,
  );

  NotificationIntent intentFor(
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
      now: now,
    ),
  )!;

  test('snapshot recovery produces created/idle/new pending intents, excluding known requests', () {
    final before = LaneState(
      lanes: {'busy': lane('busy', status: LaneStatus.busy)},
      permissions: {'known': 'busy'},
    );
    final after = LaneState(
      lanes: {'busy': lane('busy'), 'new': lane('new')},
      permissions: {'known': 'busy', 'p': 'busy'},
      questions: {'q': 'new'},
      permissionDetails: {
        'known': {'id': 'known', 'sessionID': 'busy'},
        'p': {
          'id': 'p',
          'sessionID': 'busy',
          'permission': 'bash',
          'patterns': ['pwd'],
        },
      },
      questionDetails: {
        'q': {
          'id': 'q',
          'sessionID': 'new',
          'questions': [
            {
              'header': 'Tiếp tục?',
              'question': 'Chọn bước',
              'options': [
                {'label': 'Có'},
              ],
            },
          ],
        },
      },
    );
    final events = reconnectSnapshotDiff(before, after, receivedAt: now);
    final intents = events
        .map((event) => intentFor(event, before, after))
        .toList();
    expect(intents.map((intent) => intent.kind).toSet(), {
      NotificationKind.created,
      NotificationKind.idle,
      NotificationKind.permission,
      NotificationKind.question,
    });
    expect(intents.where((intent) => intent.requestId == 'known'), isEmpty);
    expect(
      intents
          .singleWhere((intent) => intent.kind == NotificationKind.permission)
          .actions,
      hasLength(3),
    );
    expect(
      intents
          .singleWhere((intent) => intent.kind == NotificationKind.question)
          .actions
          .single
          .title,
      'Có',
    );
    expect(reconnectSnapshotDiff(after, after), isEmpty);
    final deduplicator = NotificationDeduplicator();
    for (var i = 0; i < events.length; i++) {
      final transition = LaneTransition(
        event: events[i],
        before: before,
        after: after,
      );
      expect(deduplicator.accept(intents[i], transition), isTrue);
      expect(deduplicator.accept(intents[i], transition), isFalse);
    }
  });

  test('live and catch-up notifications share identities across repeated reconnects and servers', () {
    final before = LaneState(
      lanes: {'busy': lane('busy', status: LaneStatus.busy)},
    );
    final after = LaneState(lanes: {'busy': lane('busy'), 'new': lane('new')});
    final deduplicator = NotificationDeduplicator();
    for (final event in reconnectSnapshotDiff(before, after, receivedAt: now)) {
      final transition = LaneTransition(
        event: event,
        before: before,
        after: after,
      );
      final intent = intentFor(event, before, after);
      expect(deduplicator.accept(intent, transition), isTrue);
      expect(deduplicator.accept(intent, transition), isFalse);
      expect(
        deduplicator.accept(
          NotificationIntent(
            kind: intent.kind,
            target: NotificationPayload(
              serverId: 'other',
              sessionId: intent.sessionId,
            ),
            title: intent.title,
            body: intent.body,
          ),
          transition,
        ),
        isTrue,
      );
    }
    final busyAgain = apply(
      after,
      OpencodeEvent(
        type: 'session.status',
        receivedAt: now.add(const Duration(minutes: 1)),
        properties: {
          'sessionID': 'busy',
          'status': {'type': 'busy'},
        },
      ),
    );
    final idle = OpencodeEvent(
      type: 'session.idle',
      properties: {'sessionID': 'busy'},
      receivedAt: now.add(const Duration(minutes: 2)),
    );
    final completed = apply(busyAgain, idle);
    expect(
      deduplicator.accept(
        intentFor(idle, busyAgain, completed),
        LaneTransition(event: idle, before: busyAgain, after: completed),
      ),
      isTrue,
    );
  });
}
