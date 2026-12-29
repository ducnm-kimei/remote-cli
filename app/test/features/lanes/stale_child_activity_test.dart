import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  final started = DateTime.utc(2026, 12, 5);
  final project = OpencodeProject(id: 'p', worktree: '/project');
  const sessions = [
    OpencodeSession(
      id: 'grandchild',
      parentId: 'child',
      directory: '/project',
      projectId: 'p',
    ),
    OpencodeSession(
      id: 'child',
      parentId: 'parent',
      directory: '/project',
      projectId: 'p',
    ),
    OpencodeSession(
      id: 'idle-child',
      parentId: 'parent',
      directory: '/project',
      projectId: 'p',
    ),
    OpencodeSession(
      id: 'parent',
      title: 'Parent',
      directory: '/project',
      projectId: 'p',
    ),
  ];

  LaneState snapshot({Map<String, DateTime>? activityAt}) => laneSnapshot(
    projects: [project],
    sessions: sessions,
    statuses: const {
      'parent': OpencodeSessionStatus(type: 'busy'),
      'child': OpencodeSessionStatus(type: 'busy'),
      'grandchild': OpencodeSessionStatus(type: 'retry'),
    },
    permissions: const [],
    questions: const [],
    previous: LaneState(),
    now: started,
    activityAt:
        activityAt ??
        {'parent': started, 'child': started, 'grandchild': started},
  );

  test(
    'snapshot aggregates only busy descendants through unordered ancestry',
    () {
      final recent = started.add(const Duration(minutes: 40));
      final state = snapshot(
        activityAt: {
          'parent': started,
          'child': started.add(const Duration(minutes: 20)),
          'grandchild': recent,
          'idle-child': started.add(const Duration(minutes: 59)),
        },
      );
      expect(state.lanes.keys, ['parent']);
      expect(state.lanes['parent']!.lastActivityAt, recent);
      expect(state.lanes['parent']!.busySince, started);
      expect(state.sessionParents, {
        'child': 'parent',
        'grandchild': 'child',
        'idle-child': 'parent',
      });
      expect(
        state.copyWith(isLoading: true).sessionParents,
        state.sessionParents,
      );
      expect(
        () => state.sessionParents['new'] = 'parent',
        throwsUnsupportedError,
      );
    },
  );

  for (final type in [
    'message.updated',
    'message.part.updated',
    'message.part.delta',
    'session.status',
    'session.idle',
    'session.error',
    'todo.updated',
    'permission.asked',
    'question.asked',
    'tool.updated',
  ]) {
    test('$type from a nested child refreshes only the root lane activity', () {
      final at = started.add(const Duration(minutes: 30));
      final state = apply(
        snapshot(),
        OpencodeEvent(
          type: type,
          receivedAt: at,
          properties: {
            'sessionID': 'grandchild',
            'id': 'request',
            'info': {
              'id': 'message',
              'time': {'created': at.millisecondsSinceEpoch},
            },
            'part': {
              'id': 'part',
              'type': 'tool',
              'state': {'status': 'running'},
            },
            'status': {'type': 'idle'},
            'todos': [],
            'delta': 'Working',
          },
        ),
      );
      final parent = state.lanes['parent']!;
      expect(parent.lastActivityAt, at);
      expect(parent.updatedAt, at);
      expect(parent.status, LaneStatus.busy);
      expect(parent.title, 'Parent');
      expect(parent.todos, isEmpty);
      expect(parent.busySince, started);
      expect(state.lanes.keys, ['parent']);
    });
  }

  test('child renames keep ancestry without refreshing root inactivity', () {
    final state = apply(
      snapshot(),
      OpencodeEvent(
        type: 'session.updated',
        receivedAt: started.add(const Duration(hours: 2)),
        properties: {
          'info': {'id': 'child', 'title': 'Renamed'},
        },
      ),
    );
    expect(state.sessionParents['child'], 'parent');
    expect(state.sessionParents['grandchild'], 'child');
    expect(state.lanes['parent']!.lastActivityAt, started);
    expect(state.lanes, isNot(contains('child')));
  });

  test('SSE establishes ancestry and never moves root activity backwards', () {
    var state = laneSnapshot(
      projects: [project],
      sessions: [sessions.last],
      statuses: const {'parent': OpencodeSessionStatus(type: 'busy')},
      permissions: const [],
      questions: const [],
      previous: LaneState(),
      activityAt: {'parent': started},
    );
    for (final entry in {'child': 'parent', 'grandchild': 'child'}.entries) {
      state = apply(
        state,
        OpencodeEvent(
          type: 'session.created',
          properties: {
            'info': {'id': entry.key, 'parentID': entry.value},
          },
        ),
      );
    }
    final at = started.add(const Duration(minutes: 50));
    for (final receivedAt in [at, started.add(const Duration(minutes: 5))]) {
      state = apply(
        state,
        OpencodeEvent(
          type: 'message.part.delta',
          receivedAt: receivedAt,
          properties: {'sessionID': 'grandchild', 'delta': 'Working'},
        ),
      );
    }
    expect(state.lanes['parent']!.lastActivityAt, at);
    state = apply(
      state,
      const OpencodeEvent(
        type: 'session.deleted',
        properties: {'sessionID': 'grandchild'},
      ),
    );
    expect(state.sessionParents, {'child': 'parent'});
    expect(state.childSessionIds, {'child'});
  });

  test('explicit reparenting and fresh snapshots replace stale ancestry', () {
    final detached = apply(
      snapshot(),
      const OpencodeEvent(
        type: 'session.updated',
        properties: {
          'info': {'id': 'child', 'parentID': null},
        },
      ),
    );
    expect(detached.sessionParents, isNot(contains('child')));
    expect(detached.lanes, contains('child'));
    final refreshed = laneSnapshot(
      projects: [project],
      sessions: [sessions.last],
      statuses: const {},
      permissions: const [],
      questions: const [],
      previous: detached,
    );
    expect(refreshed.sessionParents, isEmpty);
    expect(refreshed.childSessionIds, isEmpty);
  });

  test('cyclic ancestry cannot refresh an unrelated root or loop forever', () {
    final state = apply(
      snapshot().copyWith(
        sessionParents: {'child': 'grandchild', 'grandchild': 'child'},
      ),
      OpencodeEvent(
        type: 'message.part.delta',
        receivedAt: started.add(const Duration(hours: 2)),
        properties: {'sessionID': 'grandchild', 'delta': 'Working'},
      ),
    );
    expect(state.lanes['parent']!.lastActivityAt, started);
  });
}
