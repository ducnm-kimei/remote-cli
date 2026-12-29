import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lane_transition.dart';
import 'package:remote_cli/features/lanes/reconnect_snapshot_diff.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';

void main() {
  final now = DateTime.utc(2026, 12, 24, 12);
  late RcBridgeClient wire;
  late BridgeSessionClient bridge;
  var eventSequence = 0;

  setUp(() {
    wire = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:1'),
      password: '',
    );
    bridge = BridgeSessionClient(
      wire,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({
        'id': 'claude',
        'installed': true,
        'loggedIn': true,
      }),
    );
  });
  tearDown(() => wire.close());

  Map<String, dynamic> bridgeData(
    String id,
    DateTime createdAt, {
    bool? trusted = true,
    String status = 'idle',
  }) => {
    'id': id,
    'backend': 'claude',
    'title': 'Lane $id',
    'directory': '/project',
    'createdAt': createdAt.toIso8601String(),
    'createdAtTrusted': ?trusted,
    'updatedAt': now.toIso8601String(),
    'status': status,
    if (status == 'error') 'error': {'message': 'Historical error'},
  };

  OpencodeSession session(String source, String id, DateTime? createdAt) =>
      source == 'opencode'
      ? OpencodeSession.fromJson({
          'id': id,
          'title': 'Lane $id',
          'directory': '/project',
          'time': {
            if (createdAt != null) 'created': createdAt.millisecondsSinceEpoch,
            'updated': now.millisecondsSinceEpoch,
          },
        })
      : bridge.normalizeSession(
          BridgeSession.fromJson(
            bridgeData(id, createdAt ?? now, trusted: createdAt != null),
          ),
        );

  OpencodeEvent created(String source, OpencodeSession session) =>
      source == 'opencode'
      ? OpencodeEvent(
          type: 'session.created',
          properties: {'info': session.toJson()},
          receivedAt: now,
        )
      : bridge
            .normalizeEvent(
              BridgeEvent.fromJson({
                'id': 'created-${eventSequence++}',
                'type': 'session.created',
                'backend': 'claude',
                'sessionId': session.id.substring('claude:'.length),
                'at': now.toIso8601String(),
                'data': bridgeData(
                  session.id.substring('claude:'.length),
                  session.createdAt ?? now,
                  trusted: session.createdAt != null,
                ),
              }),
            )
            .single;

  LaneState baseline() => LaneState(hasSnapshot: true);

  LaneState snapshot(LaneState before, List<OpencodeSession> sessions) =>
      laneSnapshot(
        projects: const [],
        sessions: sessions,
        statuses: const {},
        permissions: const [],
        questions: const [],
        previous: before,
        now: now,
      ).copyWith(hasSnapshot: true);

  NotificationIntent? evaluate(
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
  );

  for (final source in ['opencode', 'bridge']) {
    for (final snapshotLoad in [false, true]) {
      final path =
          '$source / ${snapshotLoad ? 'snapshot diff' : 'created event'}';
      test(
        '$path: loading 100 old sessions keeps rows and emits no kind',
        () async {
          var state = baseline();
          final sessions = [
            for (var i = 0; i < 100; i++)
              session(source, 'old-$i', now.subtract(Duration(days: i + 2))),
          ];
          final intents = <NotificationIntent>[];
          if (snapshotLoad) {
            final after = snapshot(state, sessions);
            final events = reconnectSnapshotDiff(state, after, receivedAt: now);
            expect(events, hasLength(100));
            for (final event in events) {
              final intent = evaluate(event, state, after);
              if (intent != null) intents.add(intent);
            }
            state = after;
          } else {
            for (final row in sessions) {
              final event = created(source, row);
              final after = apply(state, event);
              final intent = evaluate(event, state, after);
              if (intent != null) intents.add(intent);
              state = after;
            }
          }
          expect(state.lanes, hasLength(100));
          expect(intents, isEmpty); // Includes idle, error and stale.
          final stopped = <String>[];
          final monitor = StaleLaneMonitor(
            lanes: () => state.lanes.values.toList(),
            enabled: () => true,
            thresholdMinutes: () => 60,
            isExcluded: (_) => false,
            onStale: (lane, _) async => stopped.add(lane.id),
            now: () => now,
          );
          await monitor.check();
          expect(stopped, isEmpty);
        },
      );

      for (final age in [
        const Duration(minutes: -5),
        const Duration(minutes: -5, milliseconds: -1),
        Duration.zero,
        const Duration(minutes: 5),
        const Duration(minutes: 5, milliseconds: 1),
        null,
      ]) {
        test('$path: created age $age uses trusted time and deduplicates', () {
          final before = baseline();
          final at = age == null ? null : now.subtract(age);
          final row = session(source, 'new', at);
          final event = created(source, row);
          final after = snapshotLoad
              ? snapshot(before, [row])
              : apply(before, event);
          expect(after.lanes[row.id]!.createdAt, at);
          final notificationEvent = snapshotLoad
              ? reconnectSnapshotDiff(before, after, receivedAt: now).single
              : event;
          final intent = evaluate(notificationEvent, before, after);
          final recent = age != null && age.abs() <= const Duration(minutes: 5);
          expect(intent?.kind, recent ? NotificationKind.created : null);
          if (!recent) return;
          expect(intent!.body, 'Lane mới: Lane new');
          expect(intent.delivery, NotificationDelivery.system);
          final deduplicator = NotificationDeduplicator();
          final transition = LaneTransition(
            event: notificationEvent,
            before: before,
            after: after,
          );
          expect(deduplicator.accept(intent, transition), isTrue);
          expect(deduplicator.accept(intent, transition), isFalse);
          expect(evaluate(event, after, apply(after, event)), isNull);
        });
      }
    }
  }

  test(
    'bridge missing/false trust never turns discovery time into createdAt',
    () {
      for (final trusted in [null, false]) {
        final row = bridge.normalizeSession(
          BridgeSession.fromJson(
            bridgeData('untrusted', now, trusted: trusted),
          ),
        );
        expect(row.createdAt, isNull);
        expect(snapshot(baseline(), [row]).lanes[row.id]!.createdAt, isNull);
        final event = created('bridge', row);
        final after = apply(baseline(), event);
        expect(after.lanes[row.id]!.createdAt, isNull);
        expect(evaluate(event, baseline(), after), isNull);
      }
    },
  );

  test(
    'old and unknown-age lanes retain pending permission/question alerts',
    () {
      for (final at in [null, now.subtract(const Duration(days: 10))]) {
        final row = session('opencode', 'old', at);
        var state = snapshot(baseline(), [row]);
        for (final type in ['permission.asked', 'question.asked']) {
          final event = OpencodeEvent(
            type: type,
            properties: {'id': type, 'sessionID': row.id},
          );
          final after = apply(state, event);
          expect(
            evaluate(event, state, after)?.kind,
            type == 'permission.asked'
                ? NotificationKind.permission
                : NotificationKind.question,
          );
          state = after;
        }
      }
    },
  );
}
