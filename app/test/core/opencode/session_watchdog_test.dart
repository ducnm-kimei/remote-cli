import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/session_watchdog.dart';

const _busy = OpencodeSessionStatus(type: 'busy');
const _idle = OpencodeSessionStatus();
const _oc = AgentBackendId.opencode;

class _Clock {
  DateTime now = DateTime.utc(2026, 12, 7);
  void advance(Duration duration) => now = now.add(duration);
}

OpencodeSession _session(
  String id, {
  String? parent,
  String? directory,
  AgentBackendId backend = _oc,
  DateTime? updatedAt,
}) => OpencodeSession(
  id: id,
  parentId: parent,
  directory: directory ?? '/projects/$id',
  backend: backend,
  title: 'Session $id',
  projectId: 'project-$id',
  updatedAt: updatedAt,
);

PendingRequest _request(String id, String owner) => PendingRequest(
  id: id,
  sessionId: owner,
  data: {'permission': 'bash', 'description': 'Request $id'},
);

void _update(
  SessionWatchdog watchdog,
  _Clock clock, {
  String? serverId,
  AgentBackendId backend = _oc,
  List<OpencodeSession> sessions = const [],
  Map<String, OpencodeSessionStatus> statuses = const {},
  Map<String, int> progress = const {},
  Map<String, List<WatchdogTool>> tools = const {},
  List<PendingRequest>? permissions,
  List<PendingRequest>? questions,
  List<String> deleted = const [],
}) => watchdog.update(
  serverId: serverId ?? watchdog.serverId,
  backend: backend,
  now: clock.now,
  sessions: sessions,
  statuses: statuses,
  progressRevisions: progress,
  runningTools: tools,
  permissions: permissions,
  questions: questions,
  deletedSessionIds: deleted,
);

SessionWatchdogReport _evaluate(
  SessionWatchdog watchdog,
  _Clock clock, {
  String id = 'parent',
  AgentBackendId backend = _oc,
}) => watchdog.evaluate(backend: backend, sessionId: id, now: clock.now);

void _tree(SessionWatchdog watchdog, _Clock clock) => _update(
  watchdog,
  clock,
  sessions: [
    _session('parent'),
    _session('child', parent: 'parent'),
    _session('grandchild', parent: 'child'),
    _session('unrelated'),
  ],
  statuses: {
    'parent': _busy,
    'child': _busy,
    'grandchild': _busy,
    'unrelated': _busy,
  },
);

void main() {
  late _Clock clock;
  late SessionWatchdog watchdog;

  setUp(() {
    clock = _Clock();
    watchdog = SessionWatchdog(serverId: 'server-a');
  });

  test('aggregates requests with their original owner, kind and routing', () {
    _tree(watchdog, clock);
    final permission = _request('permission-grandchild', 'grandchild');
    _update(
      watchdog,
      clock,
      permissions: [
        _request('same-id', 'parent'),
        permission,
        permission,
        _request('other-tree', 'unrelated'),
      ],
      questions: [
        _request('same-id', 'parent'),
        _request('question-child', 'child'),
        _request('question-grandchild', 'grandchild'),
      ],
    );

    final report = _evaluate(watchdog, clock);
    expect(report.isStalled, false);
    expect(
      report.pendingRequests.map(
        (item) => (
          item.kind,
          item.request.id,
          item.request.sessionId,
          item.owner.serverId,
          item.owner.backend,
          item.owner.directory,
        ),
      ),
      unorderedEquals([
        (
          WatchdogAttentionKind.permission,
          'same-id',
          'parent',
          'server-a',
          _oc,
          '/projects/parent',
        ),
        (
          WatchdogAttentionKind.question,
          'same-id',
          'parent',
          'server-a',
          _oc,
          '/projects/parent',
        ),
        (
          WatchdogAttentionKind.permission,
          'permission-grandchild',
          'grandchild',
          'server-a',
          _oc,
          '/projects/grandchild',
        ),
        (
          WatchdogAttentionKind.question,
          'question-child',
          'child',
          'server-a',
          _oc,
          '/projects/child',
        ),
        (
          WatchdogAttentionKind.question,
          'question-grandchild',
          'grandchild',
          'server-a',
          _oc,
          '/projects/grandchild',
        ),
      ]),
    );
    final item = report.pendingRequests.singleWhere(
      (item) => item.request.id == permission.id,
    );
    expect(item.request, same(permission));
    expect(item.owner.session.title, 'Session grandchild');
    expect(item.owner.session.projectId, 'project-grandchild');
    expect(report.attentions, hasLength(5));
    expect(
      report.reasons.where((reason) => reason.pendingRequest != null),
      hasLength(5),
    );
  });

  test('isolates colliding IDs across servers and backends', () {
    _tree(watchdog, clock);
    _update(watchdog, clock, permissions: [_request('p', 'grandchild')]);
    _update(
      watchdog,
      clock,
      backend: AgentBackendId.claude,
      sessions: [
        _session('parent', backend: AgentBackendId.claude),
        _session(
          'grandchild',
          parent: 'parent',
          directory: '/claude/work',
          backend: AgentBackendId.claude,
        ),
      ],
      statuses: {'grandchild': _busy},
      permissions: [_request('p', 'grandchild')],
    );
    final otherServer = SessionWatchdog(serverId: 'server-b');
    _tree(otherServer, clock);
    _update(otherServer, clock, questions: [_request('p', 'parent')]);

    final oc = _evaluate(watchdog, clock).pendingRequests.single;
    final claude = _evaluate(
      watchdog,
      clock,
      backend: AgentBackendId.claude,
    ).pendingRequests.single;
    final other = _evaluate(otherServer, clock).pendingRequests.single;
    expect(oc.owner.directory, '/projects/grandchild');
    expect(claude.owner.backend, AgentBackendId.claude);
    expect(claude.owner.directory, '/claude/work');
    expect(other.owner.serverId, 'server-b');
    expect(other.kind, WatchdogAttentionKind.question);
    expect(oc.attention.id, isNot(other.attention.id));

    expect(
      () => _update(watchdog, clock, serverId: 'server-b', deleted: ['parent']),
      throwsArgumentError,
    );
    expect(
      () => _update(
        watchdog,
        clock,
        sessions: [
          _session('injected'),
          _session('bad', backend: AgentBackendId.claude),
        ],
      ),
      throwsArgumentError,
    );
    expect(_evaluate(watchdog, clock).sessions, hasLength(3));
    expect(_evaluate(watchdog, clock, id: 'injected').sessions, isEmpty);
  });

  test('a missing parent can arrive after its children and their requests', () {
    _update(
      watchdog,
      clock,
      sessions: [
        _session('grandchild', parent: 'child'),
        _session('child', parent: 'parent'),
      ],
      statuses: {'child': _busy, 'grandchild': _busy},
      questions: [_request('q', 'grandchild')],
    );
    final before = _evaluate(watchdog, clock);
    expect(before.sessions.map((target) => target.sessionId), [
      'child',
      'grandchild',
    ]);
    expect(before.pendingRequests.single.owner.sessionId, 'grandchild');
    expect(
      before.reasons.any(
        (reason) =>
            reason.session.sessionId == 'parent' &&
            reason.dataGap == WatchdogDataGap.metadata,
      ),
      true,
    );

    clock.advance(const Duration(minutes: 1));
    _update(watchdog, clock, sessions: [_session('parent')]);
    final after = _evaluate(watchdog, clock);
    expect(after.sessions, hasLength(3));
    expect(
      after.pendingRequests.single.attention.id,
      before.pendingRequests.single.attention.id,
    );
    expect(after.quietFor, const Duration(minutes: 1));
  });

  test(
    'unknown requests wait for metadata without being assigned to a chat',
    () {
      _update(
        watchdog,
        clock,
        sessions: [_session('parent'), _session('unrelated')],
        permissions: [_request('p', 'unknown')],
      );
      expect(_evaluate(watchdog, clock).pendingRequests, isEmpty);
      expect(
        _evaluate(watchdog, clock, id: 'unrelated').pendingRequests,
        isEmpty,
      );
      final unknown = _evaluate(watchdog, clock, id: 'unknown');
      expect(unknown.pendingRequests, isEmpty);
      expect(
        unknown.reasons.any(
          (reason) => reason.dataGap == WatchdogDataGap.metadata,
        ),
        true,
      );
      clock.advance(const Duration(minutes: 2));
      _update(
        watchdog,
        clock,
        sessions: [_session('unknown', parent: 'parent')],
      );
      final item = _evaluate(watchdog, clock).pendingRequests.single;
      expect(item.owner.sessionId, 'unknown');
      expect(item.owner.directory, '/projects/unknown');
      expect(
        item.attention.since,
        clock.now.subtract(const Duration(minutes: 2)),
      );
    },
  );

  test('never borrows a parent directory for requests or stop targets', () {
    _update(
      watchdog,
      clock,
      sessions: [
        _session('parent'),
        _session('child', parent: 'parent', directory: ''),
      ],
      statuses: {'child': _busy},
      questions: [_request('q', 'child')],
    );
    final incomplete = _evaluate(watchdog, clock);
    expect(incomplete.isRunning, true);
    expect(incomplete.pendingRequests, isEmpty);
    expect(incomplete.stopTargets, isEmpty);
    expect(
      incomplete.reasons.any(
        (reason) =>
            reason.session.sessionId == 'child' &&
            reason.dataGap == WatchdogDataGap.directory,
      ),
      true,
    );
    _update(watchdog, clock, sessions: [_session('child', parent: 'parent')]);
    final complete = _evaluate(watchdog, clock);
    expect(complete.pendingRequests.single.owner.directory, '/projects/child');
    expect(complete.stopTargets.single.directory, '/projects/child');
  });

  test(
    'snapshot omission retains metadata; pending lists replace only their kind',
    () {
      _tree(watchdog, clock);
      _update(
        watchdog,
        clock,
        permissions: [_request('p', 'child')],
        questions: [_request('q', 'grandchild')],
      );
      _update(watchdog, clock);
      expect(_evaluate(watchdog, clock).sessions, hasLength(3));
      expect(_evaluate(watchdog, clock).pendingRequests, hasLength(2));
      _update(watchdog, clock, permissions: []);
      expect(
        _evaluate(watchdog, clock).pendingRequests.single.kind,
        WatchdogAttentionKind.question,
      );
    },
  );

  test(
    'confirmed deletion/404 purges data and rejects late snapshot replays',
    () {
      _tree(watchdog, clock);
      _update(watchdog, clock, permissions: [_request('p', 'grandchild')]);
      _update(watchdog, clock, deleted: ['grandchild', 'not-yet-known']);
      _update(
        watchdog,
        clock,
        sessions: [
          _session('grandchild', parent: 'child'),
          _session('not-yet-known', parent: 'parent'),
        ],
        statuses: {'grandchild': _busy, 'not-yet-known': _busy},
        progress: {'grandchild': 100},
        permissions: [
          _request('p', 'grandchild'),
          _request('late', 'not-yet-known'),
        ],
      );
      final report = _evaluate(watchdog, clock);
      expect(report.sessions.map((target) => target.sessionId), [
        'parent',
        'child',
      ]);
      expect(report.pendingRequests, isEmpty);
      expect(_evaluate(watchdog, clock, id: 'grandchild').reasons, isEmpty);
      _update(watchdog, clock, deleted: ['parent']);
      expect(_evaluate(watchdog, clock).sessions, isEmpty);
      expect(_evaluate(watchdog, clock).stopTargets, isEmpty);
      expect(_evaluate(watchdog, clock).isRunning, false);
    },
  );

  test('deleting an intermediate node detaches descendants from that tree', () {
    _tree(watchdog, clock);
    _update(watchdog, clock, deleted: ['child']);
    expect(_evaluate(watchdog, clock).sessions.single.sessionId, 'parent');
    expect(
      _evaluate(watchdog, clock, id: 'grandchild').stopTargets.single.sessionId,
      'grandchild',
    );
  });

  test(
    'cycles, self parents and duplicate lists are bounded and deduplicated',
    () {
      final parent = _session('parent', parent: 'grandchild');
      _update(
        watchdog,
        clock,
        sessions: [
          parent,
          _session('child', parent: 'parent'),
          _session('grandchild', parent: 'child'),
          parent,
          _session('self', parent: 'self'),
        ],
        statuses: {
          'parent': _busy,
          'child': _busy,
          'grandchild': _busy,
          'self': _busy,
        },
        permissions: [_request('p', 'grandchild'), _request('p', 'grandchild')],
      );
      final report = _evaluate(watchdog, clock);
      expect(report.sessions, hasLength(3));
      expect(report.pendingRequests, hasLength(1));
      expect(
        report.stopTargets.map((target) => target.key).toSet(),
        hasLength(3),
      );
      expect(
        report.reasons.any(
          (reason) => reason.dataGap == WatchdogDataGap.parentCycle,
        ),
        true,
      );
      expect(_evaluate(watchdog, clock, id: 'self').sessions, hasLength(1));
    },
  );

  test('reparenting moves an entire branch without refreshing progress', () {
    _tree(watchdog, clock);
    clock.advance(const Duration(minutes: 10));
    _update(
      watchdog,
      clock,
      sessions: [_session('child', parent: 'unrelated')],
    );
    expect(_evaluate(watchdog, clock).sessions.single.sessionId, 'parent');
    final moved = _evaluate(watchdog, clock, id: 'unrelated');
    expect(moved.sessions, hasLength(3));
    expect(moved.isStalled, true);
  });

  test('deep ancestry uses iterative traversal', () {
    const count = 2500;
    _update(
      watchdog,
      clock,
      sessions: [
        for (var index = count - 1; index >= 0; index--)
          _session('$index', parent: index == 0 ? null : '${index - 1}'),
      ],
      statuses: {for (var index = 0; index < count; index++) '$index': _busy},
      questions: [_request('deep', '${count - 1}')],
    );
    final report = _evaluate(watchdog, clock, id: '0');
    expect(report.sessions, hasLength(count));
    expect(report.stopTargets, hasLength(count));
    expect(report.pendingRequests.single.request.sessionId, '${count - 1}');
  });

  for (final (elapsed, stalled) in [
    (const Duration(minutes: 9, seconds: 59), false),
    (const Duration(minutes: 10), true),
    (const Duration(minutes: 10, seconds: 1), true),
  ]) {
    test('default threshold at $elapsed is stalled=$stalled', () {
      _tree(watchdog, clock);
      clock.advance(elapsed);
      final report = _evaluate(watchdog, clock);
      expect(report.isStalled, stalled);
      expect(report.inactivityAttention != null, stalled);
      expect(report.quietFor, elapsed);
    });
  }

  test('custom threshold and invalid thresholds', () {
    final short = SessionWatchdog(
      serverId: 'short',
      inactivityThreshold: const Duration(seconds: 30),
    );
    _tree(short, clock);
    clock.advance(const Duration(seconds: 29));
    expect(_evaluate(short, clock).isStalled, false);
    clock.advance(const Duration(seconds: 1));
    expect(_evaluate(short, clock).isStalled, true);
    for (final duration in [Duration.zero, const Duration(seconds: -1)]) {
      expect(
        () => SessionWatchdog(serverId: 'bad', inactivityThreshold: duration),
        throwsArgumentError,
      );
    }
  });

  test(
    'first busy observation starts now even with old transcript metadata',
    () {
      _update(
        watchdog,
        clock,
        sessions: [
          _session(
            'parent',
            updatedAt: clock.now.subtract(const Duration(days: 365)),
          ),
        ],
      );
      clock.advance(const Duration(hours: 1));
      _update(
        watchdog,
        clock,
        statuses: {'parent': _busy},
        progress: {'parent': 0},
      );
      final report = _evaluate(watchdog, clock);
      expect(report.lastProgressAt, clock.now);
      expect(report.isStalled, false);
      expect(
        report.reasons.any(
          (reason) => reason.dataGap == WatchdogDataGap.activityDetails,
        ),
        true,
      );
    },
  );

  test(
    'heartbeat, repeated status and snapshot replay cannot conceal silence',
    () {
      _tree(watchdog, clock);
      _update(watchdog, clock, progress: {'parent': 0, 'child': 0});
      clock.advance(const Duration(minutes: 9));
      // Heartbeat is an update with no semantic signal. Metadata timestamps and
      // changing status message text are deliberately not activity signals.
      _update(
        watchdog,
        clock,
        sessions: [_session('parent', updatedAt: clock.now)],
        statuses: {
          'parent': const OpencodeSessionStatus(
            type: 'busy',
            message: 'heartbeat',
          ),
          'child': _busy,
        },
        progress: {'parent': 0, 'child': 0},
      );
      clock.advance(const Duration(minutes: 1));
      expect(_evaluate(watchdog, clock).isStalled, true);
      _update(watchdog, clock);
      expect(_evaluate(watchdog, clock).quietFor, const Duration(minutes: 10));
    },
  );

  test(
    'grandchild progress clears the parent and older/equal revisions do not',
    () {
      _tree(watchdog, clock);
      _update(watchdog, clock, progress: {'grandchild': 0});
      clock.advance(const Duration(minutes: 10));
      final first = _evaluate(watchdog, clock).inactivityAttention!;
      _update(watchdog, clock, progress: {'grandchild': 1});
      expect(_evaluate(watchdog, clock).isStalled, false);
      clock.advance(const Duration(minutes: 9));
      _update(watchdog, clock, progress: {'grandchild': 1});
      clock.advance(const Duration(minutes: 1));
      _update(watchdog, clock, progress: {'grandchild': 0});
      final next = _evaluate(watchdog, clock);
      expect(next.isStalled, true);
      expect(next.inactivityAttention!.id, isNot(first.id));
      expect(
        next.reasons.any(
          (reason) =>
              reason.kind == WatchdogReasonKind.silentChild &&
              reason.session.sessionId == 'grandchild',
        ),
        true,
      );
    },
  );

  test('normalized new message, part, delta and tool-result revisions advance activity', () {
    _tree(watchdog, clock);
    var revision = 0;
    for (final change in ['message', 'part', 'delta', 'tool-result']) {
      clock.advance(const Duration(minutes: 10));
      expect(_evaluate(watchdog, clock).isStalled, true, reason: change);
      _update(watchdog, clock, progress: {'child': ++revision});
      expect(
        _evaluate(watchdog, clock).quietFor,
        Duration.zero,
        reason: change,
      );
      expect(
        _evaluate(watchdog, clock).inactivityAttention,
        isNull,
        reason: change,
      );
    }
  });

  test('semantic status transitions count, repeated retry does not', () {
    _tree(watchdog, clock);
    clock.advance(const Duration(minutes: 10));
    _update(
      watchdog,
      clock,
      statuses: {'grandchild': const OpencodeSessionStatus(type: 'retry')},
    );
    expect(_evaluate(watchdog, clock).isStalled, false);
    clock.advance(const Duration(minutes: 10));
    _update(
      watchdog,
      clock,
      statuses: {
        'grandchild': const OpencodeSessionStatus(
          type: 'retry',
          message: 'same retry',
        ),
      },
    );
    expect(_evaluate(watchdog, clock).isStalled, true);
  });

  test('long tool duration is evidence, not a declared failure or old busy baseline', () {
    final tool = WatchdogTool(
      id: 'call-1',
      name: 'bash',
      startedAt: clock.now.subtract(const Duration(minutes: 30)),
    );
    _update(
      watchdog,
      clock,
      sessions: [_session('parent')],
      statuses: {'parent': _busy},
      tools: {
        'parent': [tool],
      },
    );
    final first = _evaluate(watchdog, clock);
    final reason = first.reasons.single;
    expect(reason.kind, WatchdogReasonKind.toolRunning);
    expect(reason.tool!.id, 'call-1');
    expect(reason.tool!.name, 'bash');
    expect(reason.elapsed, const Duration(minutes: 30));
    expect(first.isStalled, false);
    clock.advance(const Duration(minutes: 9));
    _update(
      watchdog,
      clock,
      tools: {
        'parent': [tool, tool],
      },
    );
    clock.advance(const Duration(minutes: 1));
    final quiet = _evaluate(watchdog, clock);
    expect(quiet.isStalled, true);
    expect(quiet.reasons.single.elapsed, const Duration(minutes: 40));
    _update(watchdog, clock, tools: {'parent': []});
    expect(_evaluate(watchdog, clock).isStalled, false);
  });

  test(
    'tool-only running evidence is usable; idle clears stale running tools',
    () {
      _update(
        watchdog,
        clock,
        sessions: [_session('parent')],
        tools: {
          'parent': [const WatchdogTool(id: 'call', name: 'read')],
        },
      );
      expect(_evaluate(watchdog, clock).isRunning, true);
      expect(_evaluate(watchdog, clock).stopTargets, hasLength(1));
      clock.advance(const Duration(minutes: 10));
      expect(_evaluate(watchdog, clock).isStalled, true);
      _update(
        watchdog,
        clock,
        statuses: {'parent': _idle},
        tools: {
          'parent': [const WatchdogTool(id: 'call', name: 'read')],
        },
      );
      expect(_evaluate(watchdog, clock).isRunning, false);
      expect(
        _evaluate(watchdog, clock).reasons.where((r) => r.tool != null),
        isEmpty,
      );
    },
  );

  for (final finished in ['idle', 'error', 'completed']) {
    test('$finished ends the warning when the whole tree has stopped', () {
      _tree(watchdog, clock);
      clock.advance(const Duration(minutes: 10));
      expect(_evaluate(watchdog, clock).inactivityAttention, isNotNull);
      _update(
        watchdog,
        clock,
        statuses: {
          'parent': OpencodeSessionStatus(type: finished),
          'child': _idle,
          'grandchild': _idle,
        },
      );
      clock.advance(const Duration(hours: 1));
      final report = _evaluate(watchdog, clock);
      expect(report.isRunning, false);
      expect(report.isStalled, false);
      expect(report.inactivityAttention, isNull);
      expect(report.stopTargets, isEmpty);
    });
  }

  test(
    'clock rollback and future/out-of-order tool timestamps stay nonnegative',
    () {
      final start = clock.now;
      _update(
        watchdog,
        clock,
        sessions: [_session('parent')],
        statuses: {'parent': _busy},
        tools: {
          'parent': [
            WatchdogTool(
              id: 'call',
              name: 'bash',
              startedAt: start.add(const Duration(minutes: 5)),
            ),
          ],
        },
      );
      clock.advance(const Duration(minutes: 2));
      expect(_evaluate(watchdog, clock).quietFor, const Duration(minutes: 2));
      clock.now = start.subtract(const Duration(minutes: 5));
      final backwards = _evaluate(watchdog, clock);
      expect(backwards.quietFor, const Duration(minutes: 2));
      expect(backwards.reasons.single.elapsed, Duration.zero);
      _update(
        watchdog,
        clock,
        progress: {'parent': 1},
        tools: {
          'parent': [
            WatchdogTool(
              id: 'call',
              name: 'bash',
              startedAt: start.subtract(const Duration(minutes: 3)),
            ),
          ],
        },
      );
      expect(_evaluate(watchdog, clock).quietFor, Duration.zero);
      expect(
        _evaluate(watchdog, clock).reasons.single.elapsed,
        const Duration(minutes: 5),
      );
      clock.now = start.add(const Duration(minutes: 12));
      expect(_evaluate(watchdog, clock).isStalled, true);
    },
  );

  test(
    'snooze defers one exact episode; expiry produces one new stable ID',
    () {
      _tree(watchdog, clock);
      clock.advance(const Duration(minutes: 10));
      final first = _evaluate(watchdog, clock).inactivityAttention!;
      clock.advance(const Duration(minutes: 1));
      expect(_evaluate(watchdog, clock).inactivityAttention!.id, first.id);
      expect(
        watchdog.snooze(
          backend: _oc,
          sessionId: 'parent',
          attentionId: first.id,
          now: clock.now,
        ),
        true,
      );
      final snoozed = _evaluate(watchdog, clock);
      expect(snoozed.isStalled, true);
      expect(snoozed.inactivityAttention, isNull);
      expect(snoozed.snooze!.attention.id, first.id);
      expect(snoozed.snooze!.until, clock.now.add(const Duration(minutes: 10)));
      expect(
        watchdog.snooze(
          backend: _oc,
          sessionId: 'parent',
          attentionId: first.id,
          now: clock.now,
        ),
        false,
      );
      clock.advance(const Duration(minutes: 9, seconds: 59));
      expect(_evaluate(watchdog, clock).attentions, isEmpty);
      clock.advance(const Duration(seconds: 1));
      final next = _evaluate(watchdog, clock);
      expect(next.inactivityAttention!.id, isNot(first.id));
      expect(next.snooze!.attention.id, first.id);
      for (var poll = 0; poll < 5; poll++) {
        expect(
          _evaluate(watchdog, clock).inactivityAttention!.id,
          next.inactivityAttention!.id,
        );
      }
    },
  );

  test(
    'new permission and question remain immediate during a snooze interval',
    () {
      _tree(watchdog, clock);
      clock.advance(const Duration(minutes: 10));
      final first = _evaluate(watchdog, clock).inactivityAttention!;
      watchdog.snooze(
        backend: _oc,
        sessionId: 'parent',
        attentionId: first.id,
        now: clock.now,
      );
      clock.advance(const Duration(minutes: 1));
      _update(
        watchdog,
        clock,
        permissions: [_request('p', 'grandchild')],
        questions: [_request('q', 'child')],
      );
      final report = _evaluate(watchdog, clock);
      expect(report.pendingRequests, hasLength(2));
      expect(
        report.attentions.map((attention) => attention.kind),
        unorderedEquals([
          WatchdogAttentionKind.permission,
          WatchdogAttentionKind.question,
        ]),
      );
      expect(report.inactivityAttention, isNull);
      expect(report.pendingRequests.first.owner.sessionId, 'child');
    },
  );

  test(
    'request replay keeps its episode; a newly opened wait gets a new ID',
    () {
      _tree(watchdog, clock);
      _update(watchdog, clock, permissions: [_request('p', 'child')]);
      final first = _evaluate(watchdog, clock).pendingRequests.single.attention;
      clock.advance(const Duration(minutes: 10));
      _update(
        watchdog,
        clock,
        permissions: [_request('p', 'child'), _request('p', 'child')],
      );
      final replay = _evaluate(watchdog, clock);
      expect(replay.pendingRequests.single.attention.id, first.id);
      expect(replay.isStalled, true);
      _update(watchdog, clock, permissions: []);
      _update(watchdog, clock, permissions: [_request('p', 'child')]);
      expect(
        _evaluate(watchdog, clock).pendingRequests.single.attention.id,
        isNot(first.id),
      );
    },
  );

  test(
    'progress rejects stale snooze actions, including before another evaluate',
    () {
      _tree(watchdog, clock);
      clock.advance(const Duration(minutes: 10));
      final first = _evaluate(watchdog, clock).inactivityAttention!;
      _update(watchdog, clock, progress: {'grandchild': 1});
      expect(
        watchdog.snooze(
          backend: _oc,
          sessionId: 'parent',
          attentionId: first.id,
          now: clock.now,
        ),
        false,
      );
      clock.advance(const Duration(minutes: 10));
      final next = _evaluate(watchdog, clock);
      expect(next.snooze, isNull);
      expect(next.inactivityAttention!.id, isNot(first.id));
    },
  );

  test('stop plan includes only routed running members of this tree', () {
    _tree(watchdog, clock);
    _update(
      watchdog,
      clock,
      sessions: [
        _session('missing-directory', parent: 'parent', directory: ''),
        _session('removed', parent: 'parent'),
      ],
      statuses: {
        'parent': _idle,
        'child': _busy,
        'grandchild': const OpencodeSessionStatus(type: 'retry'),
        'missing-directory': _busy,
        'removed': _busy,
      },
    );
    _update(watchdog, clock, deleted: ['removed']);
    final report = _evaluate(watchdog, clock);
    expect(
      report.stopTargets.map(
        (target) => (
          target.serverId,
          target.backend,
          target.sessionId,
          target.directory,
        ),
      ),
      unorderedEquals([
        ('server-a', _oc, 'child', '/projects/child'),
        ('server-a', _oc, 'grandchild', '/projects/grandchild'),
      ]),
    );
    expect(report.isRunning, true);
    expect(
      report.reasons.any(
        (reason) => reason.dataGap == WatchdogDataGap.directory,
      ),
      true,
    );
  });

  test('reset clears sessions, requests, tools, snooze and tombstones', () {
    _tree(watchdog, clock);
    _update(watchdog, clock, permissions: [_request('p', 'child')]);
    clock.advance(const Duration(minutes: 10));
    final first = _evaluate(watchdog, clock).inactivityAttention!;
    watchdog.snooze(
      backend: _oc,
      sessionId: 'parent',
      attentionId: first.id,
      now: clock.now,
    );
    _update(watchdog, clock, deleted: ['grandchild']);
    watchdog.reset();
    final empty = _evaluate(watchdog, clock);
    expect(empty.sessions, isEmpty);
    expect(empty.pendingRequests, isEmpty);
    expect(empty.stopTargets, isEmpty);
    expect(empty.snooze, isNull);
    _tree(watchdog, clock);
    expect(_evaluate(watchdog, clock).sessions, hasLength(3));
    clock.advance(const Duration(minutes: 10));
    expect(_evaluate(watchdog, clock).inactivityAttention!.id, isNot(first.id));
  });

  test('all operations are synchronous and create no background timer', () {
    final report = runZoned(
      () {
        _tree(watchdog, clock);
        clock.advance(const Duration(minutes: 10));
        final first = _evaluate(watchdog, clock).inactivityAttention!;
        watchdog.snooze(
          backend: _oc,
          sessionId: 'parent',
          attentionId: first.id,
          now: clock.now,
        );
        return _evaluate(watchdog, clock);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (_, _, _, _, _) => throw StateError('Unexpected timer'),
        createPeriodicTimer: (_, _, _, _, _) =>
            throw StateError('Unexpected periodic timer'),
      ),
    );
    expect(report.stopTargets, hasLength(3));
    expect(report.snooze, isNotNull);
  });
}
