import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  final start = DateTime.utc(2026, 12, 8);
  OpencodeSession session(String id, int response) => OpencodeSession.fromJson({
    'id': id,
    'directory': '/$id',
    'time': {'created': 1, 'updated': 1},
    'lastAssistantResponseAt': start
        .add(Duration(seconds: response))
        .toIso8601String(),
    'lastAssistantResponseId': '$id-answer-$response',
  });
  LaneState initial() => laneSnapshot(
    projects: [],
    sessions: [session('a', 10), session('b', 20)],
    statuses: {},
    permissions: [],
    questions: [],
    previous: LaneState(),
  );
  List<String> order(LaneState state) =>
      state.sortedLanes.map((lane) => lane.id).toList();
  OpencodeEvent event(String type, Map<String, dynamic> data, [int at = 30]) =>
      OpencodeEvent(
        type: type,
        properties: {'sessionID': 'a', ...data},
        receivedAt: start.add(Duration(seconds: at)),
      );

  test('prompt, work, requests, children and idle preserve response order and activity', () {
    var state = initial();
    expect(order(state), ['b', 'a']);
    final events = [
      event('message.updated', {
        'info': {'id': 'user', 'role': 'user'},
      }),
      event('session.status', {
        'status': {'type': 'busy'},
      }),
      event('message.part.updated', {
        'part': {
          'id': 'think',
          'messageID': 'pre',
          'type': 'reasoning',
          'text': 'Thinking',
        },
      }),
      event('message.updated', {
        'info': {
          'id': 'pre',
          'role': 'assistant',
          'finish': 'tool-calls',
          'time': {
            'completed': start
                .add(const Duration(seconds: 30))
                .millisecondsSinceEpoch,
          },
        },
      }),
      event('message.part.updated', {
        'part': {
          'id': 'intro',
          'messageID': 'pre',
          'type': 'text',
          'text': 'I will inspect it',
        },
      }),
      for (final status in ['running', 'completed'])
        event('message.part.updated', {
          'part': {
            'id': 'tool',
            'messageID': 'pre',
            'type': 'tool',
            'state': {'status': status},
          },
        }),
      event('permission.asked', {'id': 'permission'}),
      event('question.asked', {'id': 'question'}),
      event('todo.updated', {
        'todos': [
          {
            'id': 'todo',
            'content': 'Work',
            'status': 'in_progress',
            'priority': 'high',
          },
        ],
      }),
      event('session.created', {
        'sessionID': 'child',
        'info': {'id': 'child', 'parentID': 'a'},
      }),
      event('message.updated', {
        'sessionID': 'child',
        'info': {'id': 'child-answer', 'role': 'assistant', 'finish': 'stop'},
      }),
      event('session.error', {
        'error': {'message': 'Failed'},
      }),
      event('session.idle', {}),
      event('session.updated', {
        'info': {
          'id': 'a',
          'title': 'Renamed',
          'time': {
            'updated': start
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
          },
        },
      }),
    ];
    for (final update in events) {
      state = apply(state, update);
      expect(order(state), ['b', 'a'], reason: update.type);
      expect(state.groups.map((g) => g.project.worktree), ['/b', '/a']);
    }
    expect(
      state.lanes['a']!.lastActivityAt,
      start.add(const Duration(seconds: 30)),
    );
    expect(state.lanes['a']!.pendingPermission, 1);
    expect(state.lanes['a']!.pendingQuestion, 1);
  });

  test('final text promotes once; duplicate, stale replay and reload cannot promote again', () {
    var state = initial();
    final completed = start.add(const Duration(seconds: 40));
    final info = {
      'id': 'final',
      'role': 'assistant',
      'finish': 'stop',
      'time': {'completed': completed.millisecondsSinceEpoch},
    };
    state = apply(state, event('message.updated', {'info': info}));
    expect(order(state), ['b', 'a']); // Metadata alone has no visible text.
    state = apply(
      state,
      event('message.part.updated', {
        'part': {
          'id': 'answer',
          'messageID': 'final',
          'type': 'text',
          'text': 'Done',
        },
      }),
    );
    expect(order(state), ['a', 'b']);
    state = laneSnapshot(
      projects: [],
      sessions: [session('a', 10), session('b', 50)],
      statuses: {},
      permissions: [],
      questions: [],
      previous: state,
    );
    expect(order(state), ['b', 'a']);
    for (final update in [
      event('message.updated', {
        'info': {
          ...info,
          'time': {
            'completed': start
                .add(const Duration(seconds: 90))
                .millisecondsSinceEpoch,
          },
        },
      }, 100),
      event('message.part.delta', {
        'messageID': 'final',
        'partID': 'answer',
        'field': 'text',
        'delta': 'Done',
      }, 100),
      event('session.idle', {}, 100),
    ]) {
      state = apply(state, update);
      expect(order(state), ['b', 'a']);
    }
  });

  test('unknown response and creation times use stable IDs despite changing activity', () {
    final a = Lane(
      id: 'a',
      title: 'A',
      directory: '/a',
      projectId: '',
      updatedAt: start,
    );
    final b = Lane(
      id: 'b',
      title: 'B',
      directory: '/b',
      projectId: '',
      updatedAt: start.add(const Duration(days: 1)),
    );
    expect(compareLanes(a, b), lessThan(0));
    expect(
      compareLanes(
        a.copyWith(status: LaneStatus.busy, pendingPermission: 1),
        b,
      ),
      lessThan(0),
    );
    expect(
      compareLanes(a, b.copyWith(status: LaneStatus.error, pendingQuestion: 1)),
      lessThan(0),
    );
  });
}
