import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  final project = OpencodeProject(
    id: 'p',
    worktree: '/workspace/backend',
    sandboxes: ['/workspace/branch'],
  );
  final time = DateTime.utc(2026, 12, 4);
  OpencodeEvent event(
    String type,
    Map<String, dynamic> properties, {
    int seconds = 0,
  }) => OpencodeEvent.fromJson({
    'directory': '/workspace/backend',
    'payload': {'type': type, 'properties': properties},
  }, receivedAt: time.add(Duration(seconds: seconds)));
  OpencodeEvent created(String id, {String? parentId}) =>
      event('session.created', {
        'info': {
          'id': id,
          'projectID': 'p',
          'directory': '/workspace/backend',
          'title': 'Lane $id',
          'parentID': ?parentId,
          'time': {
            'created': time.millisecondsSinceEpoch,
            'updated': time.millisecondsSinceEpoch,
          },
        },
      });
  LaneState initial() =>
      apply(LaneState(projects: [project]), created('ses_1'));

  test('session.created adds each backend once and ignores duplicates', () {
    final cases = {
      'claude:6f1c2d3e-4a5b-6c7d-8e9f-0a1b2c3d4e5f': 'claude',
      'codex:6f1c2d3e-4a5b-6c7d-8e9f-0a1b2c3d4e5f': 'codex',
      'antigravity:agy:abc123': 'antigravity',
      'ses_opencode1': 'opencode',
    };
    var state = LaneState(projects: [project]);
    for (final entry in cases.entries) {
      final event = OpencodeEvent.fromJson({
        'directory': '/workspace/backend',
        'payload': {
          'type': 'session.created',
          'properties': {
            'sessionID': entry.key,
            'info': {
              'id': entry.key,
              'projectID': 'p',
              'directory': '/workspace/backend',
              'backend': entry.value,
              'title': 'Lane ${entry.key}',
              'time': {
                'created': time.millisecondsSinceEpoch,
                'updated': time.millisecondsSinceEpoch,
              },
            },
          },
        },
      }, receivedAt: time);
      state = apply(state, event);
      state = apply(state, event);
    }
    expect(state.lanes.keys.toSet(), cases.keys.toSet());
    expect(state.lanes.length, cases.length);
  });

  test('preserves task children and cross-CLI opener metadata across snapshot and SSE', () {
    final nativeChild = OpencodeSession.fromJson({
      'id': 'ses_task',
      'projectID': 'p',
      'directory': '/workspace/branch',
      'parentID': 'ses_1',
      'metadata': {
        'rcParent': {'backend': 'codex', 'id': 'abc'},
      },
    });
    var state = laneSnapshot(
      projects: [project],
      sessions: [
        const OpencodeSession(
          id: 'ses_1',
          projectId: 'p',
          directory: '/workspace/backend',
        ),
        const OpencodeSession(
          id: 'ses_worker',
          projectId: 'p',
          directory: '/workspace/backend/nested',
          parentId: 'ses_1',
        ),
        const OpencodeSession(
          id: 'ses_sibling_task',
          projectId: 'p',
          directory: '/workspace/backend-s15-22',
          parentId: 'ses_1',
        ),
        nativeChild,
      ],
      statuses: const {'ses_task': OpencodeSessionStatus(type: 'busy')},
      permissions: const [],
      questions: const [],
      previous: LaneState(),
    );

    expect(
      state.lanes.keys,
      containsAll(['ses_1', 'ses_task', 'ses_sibling_task']),
    );
    expect(state.lanes['ses_sibling_task']?.parentSessionId, 'ses_1');
    expect(state.lanes['ses_task']?.parentSessionId, 'codex:abc');
    expect(state.childSessionIds, {'ses_worker'});
    state = apply(
      state,
      event('session.updated', {
        'info': {'id': 'ses_task', 'title': 'Updated task'},
      }),
    );
    expect(state.lanes['ses_task']?.parentSessionId, 'codex:abc');
  });

  test('real lifecycle: created → busy → permission asked/replied → idle → deleted', () {
    final empty = LaneState(projects: [project]);
    var state = apply(empty, created('ses_1'));
    expect(empty.lanes, isEmpty);
    expect(state.lanes['ses_1']!.title, 'Lane ses_1');
    state = apply(
      state,
      event('session.status', {
        'sessionID': 'ses_1',
        'status': {'type': 'busy'},
      }, seconds: 1),
    );
    expect(state.lanes['ses_1']!.status, LaneStatus.busy);
    state = apply(
      state,
      event('permission.asked', {
        'id': 'per_1',
        'sessionID': 'ses_1',
        'permission': 'bash',
        'patterns': ['pwd'],
      }, seconds: 2),
    );
    expect(state.lanes['ses_1']!.pendingPermission, 1);
    expect(state.lanes['ses_1']!.needsAttention, isTrue);
    state = apply(
      state,
      event('permission.replied', {
        'requestID': 'per_1',
        'sessionID': 'ses_1',
        'reply': 'once',
      }, seconds: 3),
    );
    expect(state.lanes['ses_1']!.pendingPermission, 0);
    state = apply(
      state,
      event('session.idle', {'sessionID': 'ses_1'}, seconds: 4),
    );
    expect(state.lanes['ses_1']!.status, LaneStatus.idle);
    expect(
      state.lanes['ses_1']!.updatedAt,
      time.add(const Duration(seconds: 4)),
    );
    state = apply(
      state,
      event('session.deleted', {
        'info': {'id': 'ses_1'},
      }),
    );
    expect(state.lanes, isEmpty);
    expect(state.permissions, isEmpty);
  });

  test(
    'pending IDs are idempotent, independent and never decrement below zero',
    () {
      var state = initial();
      final request = event('permission.asked', {
        'id': 'per_1',
        'sessionID': 'ses_1',
      });
      state = apply(apply(state, request), request);
      state = apply(
        state,
        event('permission.asked', {'id': 'per_2', 'sessionID': 'ses_1'}),
      );
      state = apply(
        state,
        event('question.asked', {
          'id': 'que_1',
          'sessionID': 'ses_1',
          'questions': [],
        }),
      );
      expect(state.lanes['ses_1']!.pendingPermission, 2);
      expect(state.lanes['ses_1']!.pendingQuestion, 1);
      final reply = event('permission.replied', {
        'requestID': 'per_1',
        'sessionID': 'ses_1',
      });
      state = apply(apply(state, reply), reply);
      expect(state.lanes['ses_1']!.pendingPermission, 1);
      state = apply(
        state,
        event('question.replied', {'requestID': 'que_1', 'sessionID': 'ses_1'}),
      );
      expect(state.lanes['ses_1']!.pendingQuestion, 0);
      state = apply(
        state,
        event('question.asked', {'id': 'que_2', 'sessionID': 'ses_1'}),
      );
      state = apply(
        state,
        event('question.rejected', {
          'requestID': 'que_2',
          'sessionID': 'ses_1',
        }),
      );
      expect(state.lanes['ses_1']!.pendingQuestion, 0);
      state = apply(state, event('session.deleted', {'sessionID': 'ses_1'}));
      expect(state.permissions, isEmpty);
      expect(state.questions, isEmpty);
    },
  );

  test(
    'requests before session creation are counted when the lane arrives',
    () {
      var state = apply(
        LaneState(projects: [project]),
        event('permission.asked', {'id': 'per_1', 'sessionID': 'ses_1'}),
      );
      expect(state.lanes, isEmpty);
      state = apply(state, created('ses_1'));
      expect(state.lanes['ses_1']!.pendingPermission, 1);
    },
  );

  test('renames tolerate partial info and stale timestamps never move activity backwards', () {
    final state = apply(
      initial(),
      event('session.updated', {
        'info': {
          'id': 'ses_1',
          'title': 'Renamed',
          'time': {'updated': 1},
        },
      }),
    );
    final lane = state.lanes['ses_1']!;
    expect(lane.title, 'Renamed');
    expect(lane.directory, project.worktree);
    expect(lane.updatedAt, time);
    final partial = apply(
      state,
      event('session.updated', {
        'info': {'id': 'ses_1'},
      }),
    );
    expect(partial.lanes['ses_1']!.title, 'Renamed');
  });

  test('temporary titles never overwrite a real session name', () {
    var state = apply(
      initial(),
      event('session.updated', {
        'info': {'id': 'ses_1', 'title': 'S10-01'},
      }),
    );
    expect(state.lanes['ses_1']!.title, 'S10-01');
    for (final temp in [
      'Claude Code',
      'Claude Code · backend',
      'Antigravity',
    ]) {
      state = apply(
        state,
        event('session.updated', {
          'info': {'id': 'ses_1', 'title': temp},
        }),
      );
      expect(state.lanes['ses_1']!.title, 'S10-01');
    }
    state = apply(
      state,
      event('session.updated', {
        'info': {'id': 'ses_1', 'title': 'S10-02'},
      }),
    );
    expect(state.lanes['ses_1']!.title, 'S10-02');
  });

  test('child sessions stay hidden for creation and updates', () {
    var state = apply(initial(), created('ses_child', parentId: 'ses_1'));
    expect(state.lanes.keys, ['ses_1']);
    state = apply(
      state,
      event('session.updated', {
        'info': {'id': 'ses_child', 'title': 'Partial child update'},
      }),
    );
    expect(state.lanes.keys, ['ses_1']);
    state = apply(
      state,
      event('message.updated', {
        'info': {'id': 'msg_1', 'sessionID': 'ses_child'},
      }),
    );
    expect(state.lanes.keys, ['ses_1']);
    state = apply(state, created('ses_parent'));
    state = apply(
      state,
      event('session.updated', {
        'info': {'id': 'ses_1', 'parentID': 'ses_parent'},
      }),
    );
    expect(state.lanes.keys, ['ses_parent']);
  });

  test(
    'error survives idle/snapshot, retry starts a new run and clears it',
    () {
      var state = apply(
        initial(),
        event('session.error', {
          'sessionID': 'ses_1',
          'error': {
            'name': 'APIError',
            'data': {'message': 'Provider failed'},
          },
        }),
      );
      state = apply(state, event('session.idle', {'sessionID': 'ses_1'}));
      expect(state.lanes['ses_1']!.status, LaneStatus.error);
      expect(state.lanes['ses_1']!.lastError, 'Provider failed');
      state = laneSnapshot(
        projects: [project],
        sessions: [
          OpencodeSession(
            id: 'ses_1',
            projectId: 'p',
            directory: project.worktree,
          ),
        ],
        statuses: {},
        permissions: [],
        questions: [],
        previous: state,
      );
      expect(state.lanes['ses_1']!.lastError, 'Provider failed');
      state = apply(
        state,
        event('session.status', {
          'sessionID': 'ses_1',
          'status': {'type': 'retry', 'message': 'Trying again'},
        }),
      );
      expect(state.lanes['ses_1']!.status, LaneStatus.busy);
      expect(state.lanes['ses_1']!.lastError, isNull);
      state = apply(
        state,
        event('session.status', {
          'sessionID': 'ses_1',
          'status': {'type': 'idle'},
        }),
      );
      expect(state.lanes['ses_1']!.status, LaneStatus.idle);
    },
  );

  test(
    'message updates change only last activity and unknown events are ignored',
    () {
      final before = initial();
      final state = apply(
        before,
        event('message.updated', {
          'info': {
            'sessionID': 'ses_1',
            'title': 'Wrong title',
            'time': {
              'created': time
                  .add(const Duration(minutes: 2))
                  .millisecondsSinceEpoch,
            },
          },
        }),
      );
      expect(state.lanes['ses_1']!.title, before.lanes['ses_1']!.title);
      expect(state.lanes['ses_1']!.status, LaneStatus.idle);
      expect(
        state.lanes['ses_1']!.updatedAt,
        time.add(const Duration(minutes: 2)),
      );
      expect(
        identical(
          apply(state, event('future.event', {'sessionID': 'ses_1'})),
          state,
        ),
        isTrue,
      );
      expect(
        identical(apply(state, event('session.error', {})), state),
        isTrue,
      );
    },
  );

  test('snapshot groups worktrees, hides children and deduplicates pending requests', () {
    final state = laneSnapshot(
      projects: [project],
      sessions: [
        OpencodeSession(
          id: 'ses_1',
          projectId: 'p',
          directory: '/workspace/branch',
        ),
        OpencodeSession(id: 'ses_child', projectId: 'p', parentId: 'ses_1'),
      ],
      statuses: {'ses_1': const OpencodeSessionStatus(type: 'retry')},
      permissions: const [
        PendingRequest(id: 'per_1', sessionId: 'ses_1'),
        PendingRequest(id: 'per_1', sessionId: 'ses_1'),
      ],
      questions: const [PendingRequest(id: 'que_1', sessionId: 'ses_1')],
      previous: LaneState(),
    );
    expect(state.groups.single.project.name, 'backend');
    expect(state.lanes.keys, ['ses_1']);
    expect(state.lanes['ses_1']!.directory, '/workspace/branch');
    expect(state.lanes['ses_1']!.status, LaneStatus.busy);
    expect(state.lanes['ses_1']!.pendingPermission, 1);
    expect(state.lanes['ses_1']!.pendingQuestion, 1);
    expect(state.childSessionIds, {'ses_child'});
  });

  test('new projects from global events appear immediately', () {
    var state = apply(
      LaneState(),
      event('session.created', {
        'info': {
          'id': 'ses_1',
          'projectID': 'new',
          'directory': '/new/project',
        },
      }),
    );
    expect(state.groups.single.project.name, 'project');
    state = apply(
      state,
      event('project.updated', {
        'id': 'new',
        'worktree': '/new/renamed',
        'sandboxes': ['/new/project'],
      }),
    );
    expect(state.groups.single.project.name, 'renamed');
  });

  test('sorting uses only response/creation time and stable identity ties', () {
    Lane lane(
      String id,
      int minutes, {
      LaneStatus status = LaneStatus.idle,
      int permission = 0,
      int question = 0,
    }) => Lane(
      id: id,
      title: id,
      directory: '/workspace/backend',
      projectId: 'p',
      updatedAt: time.add(Duration(minutes: minutes)),
      createdAt: time,
      lastAssistantResponse: AssistantResponse(
        id: '$id-response',
        at: time.add(Duration(minutes: minutes)),
      ),
      status: status,
      pendingPermission: permission,
      pendingQuestion: question,
    );
    final lanes = [
      lane('idle-old', 0),
      lane('busy', 1, status: LaneStatus.busy),
      lane('permission', 2, permission: 1),
      lane('question', 3, question: 1),
      lane('idle-new', 10),
      lane('error', 5, status: LaneStatus.error),
    ];
    final state = LaneState(
      projects: [project],
      lanes: {for (final lane in lanes) lane.id: lane},
    );
    expect(state.sortedLanes.map((lane) => lane.id), [
      'idle-new',
      'error',
      'question',
      'permission',
      'busy',
      'idle-old',
    ]);
    expect(compareLanes(lane('a', 1), lane('b', 1)), lessThan(0));
    expect(() => state.lanes.clear(), throwsUnsupportedError);
    expect(() => state.projects.clear(), throwsUnsupportedError);
    expect(() => state.groups.single.lanes.clear(), throwsUnsupportedError);
  });

  test('treeParentId: strings apply, incremental null keeps, verified or list clears', () {
    Map<String, dynamic> info(Map<String, dynamic> extra) => {
      'id': 'ses_1',
      'projectID': 'p',
      'directory': '/workspace/backend',
      'time': {
        'created': time.millisecondsSinceEpoch,
        'updated': time.millisecondsSinceEpoch,
      },
      ...extra,
    };
    AccountSession account(String? treeParentId) => AccountSession(
      source: BridgeSession.fromJson({
        'id': 'ses_1',
        'backend': 'opencode',
        'title': 'Lane ses_1',
        'directory': '/workspace/backend',
        'createdAt': time.toIso8601String(),
        'updatedAt': time.toIso8601String(),
        'status': 'idle',
        'treeParentId': ?treeParentId,
      }),
      id: 'ses_1',
      backend: AgentBackendId.opencode,
      directory: '/workspace/backend',
      projectId: 'p',
      title: 'Lane ses_1',
      updatedAt: time,
    );

    var state = apply(LaneState(projects: [project]), created('ses_1'));
    state = apply(
      state,
      event('session.updated', {
        'info': info({'treeParentId': 'claude:leader'}),
      }),
    );
    expect(state.lanes['ses_1']!.treeParentId, 'claude:leader');

    // An ordinary event cannot erase a parent that is already known.
    state = apply(
      state,
      event('session.updated', {
        'info': info({'treeParentId': null}),
      }),
    );
    expect(state.lanes['ses_1']!.treeParentId, 'claude:leader');

    // A full list snapshot is authoritative and may return the lane to root.
    state = laneSnapshot(
      projects: [project],
      sessions: [account(null)],
      statuses: {},
      permissions: [],
      questions: [],
      previous: state,
    );
    expect(state.lanes['ses_1']!.treeParentId, isNull);

    // A marked (verified) event may also clear it explicitly.
    state = apply(
      state,
      event('session.updated', {
        'info': info({'treeParentId': 'claude:leader'}),
      }),
    );
    state = apply(
      state,
      event('session.updated', {
        'info': info({'treeParentId': null, 'treeParentVerified': true}),
      }),
    );
    expect(state.lanes['ses_1']!.treeParentId, isNull);
  });
}
