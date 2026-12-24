import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_v2_adapter.dart';
import 'package:remote_cli/core/opencode/semver.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/opencode_idle_archive.dart';
import 'package:remote_cli/features/lanes/session_completion.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

final _at = DateTime.utc(2026, 12, 6, 12);

BridgeSession _generatedSource() => BridgeSession.fromJson({
  'id': 'ses_done',
  'backend': 'opencode',
  'title': 'Workflow',
  'directory': '/fixture',
  'createdAt': _at.toIso8601String(),
  'updatedAt': _at.toIso8601String(),
  'status': 'idle',
  'origin': 'workflow',
  'autoArchiveEligible': true,
});

ChatMessage _answer({String reason = 'stop', String? error}) =>
    ChatMessage.fromJson({
      'info': {
        'id': 'answer',
        'sessionID': 'ses_done',
        'role': 'assistant',
        'time': {
          'created': _at.millisecondsSinceEpoch,
          'completed': _at
              .add(const Duration(seconds: 1))
              .millisecondsSinceEpoch,
        },
        if (error != null)
          'error': {
            'name': 'Error',
            'data': {'message': error},
          },
      },
      'parts': [
        {'id': 'text', 'type': 'text', 'text': 'Đã xử lý yêu cầu.'},
        {'id': 'finish', 'type': 'step-finish', 'reason': reason},
      ],
    });

ChatMessage _user() => ChatMessage(
  info: MessageInfo(
    id: 'new-user',
    sessionId: 'ses_done',
    role: 'user',
    createdAt: _at.add(const Duration(seconds: 2)),
  ),
);

class _TestTimer implements Timer {
  _TestTimer(this.callback);
  final void Function() callback;
  bool _active = true;
  @override
  bool get isActive => _active;
  @override
  int get tick => _active ? 0 : 1;
  @override
  void cancel() => _active = false;
  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }
}

class _CompletionClient extends FakeLaneClient {
  _CompletionClient(this.wireProtocol, {bool automated = true}) {
    projectList = [OpencodeProject(id: 'p', worktree: '/fixture')];
    sessionLists['/fixture'] = [
      if (automated)
        AccountSession(
          source: _generatedSource(),
          id: 'ses_done',
          backend: AgentBackendId.opencode,
          directory: '/fixture',
          projectId: 'p',
          title: 'Phiên tự sinh đã xong',
          updatedAt: _at,
        )
      else
        OpencodeSession(
          id: 'ses_done',
          directory: '/fixture',
          projectId: 'p',
          title: 'Phiên đã xong',
          updatedAt: _at,
        ),
    ];
  }
  final OpencodeProtocol wireProtocol;
  List<ChatMessage> history = [_answer()];
  void Function()? duringArchive;
  bool failAfterArchive = false;
  @override
  OpencodeProtocol get protocol => wireProtocol;
  @override
  Future<List<OpencodeSession>> sessions(String directory) async =>
      sessionLists[directory.isEmpty ? '/fixture' : directory] ?? [];
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    if (failAfterArchive && updates.any((row) => row.archivedAt != null)) {
      throw StateError('Transport lost after PATCH');
    }
    return MessagePage(messages: limit == 1 ? history.takeLast(1) : history);
  }

  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    final value = await super.updateSession(
      id,
      directory: directory,
      title: title,
      archivedAt: archivedAt,
      restore: restore,
    );
    sessionLists[directory] = [value];
    if (archivedAt != null) duringArchive?.call();
    return value;
  }
}

extension on List<ChatMessage> {
  List<ChatMessage> takeLast(int count) =>
      skip(length > count ? length - count : 0).toList();
}

class _CompletionWire extends RcBridgeClient {
  _CompletionWire(this.backend)
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final AgentBackendId backend;
  final stream = StreamController<BridgeEvent>.broadcast();
  final patches = <Map<String, dynamic>>[];
  final interactiveClaims = <String>[];
  bool archived = false;
  bool automated = true;
  String origin = 'workflow';
  Map<String, dynamic> get row => {
    'id': 'done',
    'backend': backend.name,
    'title': 'CLI đã hoàn tất',
    'directory': '/fixture',
    'createdAt': _at.toIso8601String(),
    'updatedAt': _at.add(const Duration(seconds: 1)).toIso8601String(),
    'status': 'idle',
    'state': 'finished',
    'origin': origin,
    'autoArchiveEligible': automated,
    'archived': archived,
    if (archived) ...{
      'archivedBy': 'auto',
      'archivedAt': _at.add(const Duration(seconds: 2)).toIso8601String(),
    },
  };
  @override
  Stream<BridgeEvent> get events => stream.stream;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (path == '/session-links') {
      return {'edges': <Object>[], 'degraded': false};
    }
    if (path == '/session-links/check') {
      return {'blocked': false, 'readyAt': null};
    }
    if (path.endsWith('/view') && body?['interactive'] == true) {
      interactiveClaims.add(path);
      automated = false;
      return {'ok': true};
    }
    if (method == 'PATCH') {
      patches.add(body!);
      archived = body['archived'] == true;
      return row;
    }
    if (path == '/sessions') {
      return archived == (query['archived'] == '1') ? [row] : <Object>[];
    }
    if (path == '/sessions/${row['id']}') return row;
    return <Object>[];
  }

  @override
  Future<void> close() async {
    await stream.close();
    await super.close();
  }
}

class _ProcessWire extends _CompletionWire {
  _ProcessWire() : super(AgentBackendId.opencode) {
    processSignals = true;
  }
  String? kind = 'headless';
  @override
  Map<String, dynamic> get row => {
    ...super.row,
    'id': 'ses_done',
    'status': kind == null ? 'idle' : 'active',
    'state': kind == null ? 'idle' : 'running',
    'liveKind': kind,
    'liveOnTerminal': kind == 'interactive',
    'origin': kind == 'interactive' ? 'terminal' : 'workflow',
    'autoArchiveEligible': automated && kind != 'interactive',
  };
}

class _Harness {
  _Harness(OpencodeClient client, {bool autoArchive = false}) {
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        sseClientFactoryProvider.overrideWithValue((uri) => sse),
        autoSessionArchiveEnabledProvider.overrideWithValue(autoArchive),
        staleLaneClockProvider.overrideWithValue(() => clock),
        opencodeIdleArchiveTimerProvider.overrideWithValue((_, callback) {
          final timer = _TestTimer(callback);
          idleTimers.add(timer);
          return timer;
        }),
        sessionCompletionSchedulerProvider.overrideWithValue((callback) {
          final timer = _TestTimer(callback);
          timers.add(timer);
        }),
      ],
    );
    addTearDown(container.dispose);
  }
  final sse = FakeSseClient(Uri.parse('http://127.0.0.1:1'));
  final timers = <_TestTimer>[];
  final idleTimers = <_TestTimer>[];
  DateTime clock = _at.add(const Duration(minutes: 6));
  late final ProviderContainer container;
  LanesController get controller =>
      container.read(lanesControllerProvider('server').notifier);
  Lane get lane =>
      container.read(lanesControllerProvider('server')).lanes.values.single;
  Future<void> start() async {
    await container.read(sessionPreferencesProvider.future);
    container.read(lanesControllerProvider('server'));
    await Future<void>.delayed(Duration.zero);
    await controller.refresh();
  }

  Future<void> complete() async {
    await Future<void>.delayed(Duration.zero);
    for (var i = 0; i < 8; i++) {
      final pending = timers.where((timer) => timer.isActive).toList();
      if (pending.isEmpty) break;
      for (final timer in pending) {
        timer.fire();
      }
      for (var j = 0; j < 8; j++) {
        await Future<void>.delayed(Duration.zero);
      }
    }
  }
}

void main() {
  test(
    'all CLI use the same completion gate and keep unfinished work visible',
    () {
      for (final backend in AgentBackendId.values) {
        final lane = Lane(
          id: backend == AgentBackendId.opencode
              ? 'ses_done'
              : '${backend.name}:done',
          title: 'Phiên',
          directory: '/fixture',
          projectId: 'p',
          updatedAt: _at,
          backend: backend,
          autoArchiveEligible: true,
          origin: SessionOrigin.workflow,
          sessionState: backend == AgentBackendId.opencode
              ? null
              : AgentSessionState.finished,
        );
        expect(canAutoCompleteSession(lane, const SessionFlags()), true);
        for (final blocked in [
          lane.copyWith(status: LaneStatus.busy),
          lane.copyWith(pendingPermission: 1),
          lane.copyWith(pendingQuestion: 1),
          lane.copyWith(sessionState: AgentSessionState.stopped),
          lane.copyWith(lastError: 'CLI failed'),
          lane.copyWith(todos: [const OpencodeTodo(content: 'Còn việc')]),
          lane.copyWith(remoteArchived: true),
          lane.copyWith(autoArchiveEligible: false),
          lane.copyWith(origin: SessionOrigin.app),
          lane.copyWith(origin: SessionOrigin.terminal),
          lane.copyWith(origin: SessionOrigin.desktop),
        ]) {
          expect(canAutoCompleteSession(blocked, const SessionFlags()), false);
        }
        expect(
          canAutoCompleteSession(lane, const SessionFlags(pinned: true)),
          false,
        );
        expect(
          canAutoCompleteSession(lane, SessionFlags(completionHoldAt: _at)),
          false,
        );
      }
    },
  );

  test('success requires final protocol stop, not text, idle or message completion alone', () {
    expect(successfulSessionTurn([_answer()]), isNotNull);
    for (final reason in [
      'tool-calls',
      'length',
      'max_tokens',
      'error',
      'cancelled',
      'other',
    ]) {
      expect(successfulSessionTurn([_answer(reason: reason)]), isNull);
    }
    expect(successfulSessionTurn([_answer(error: 'Provider failed')]), isNull);
    expect(successfulSessionTurn([_answer(), _user()]), isNull);
    final tool = ChatMessage(
      info: MessageInfo(id: 'tool', sessionId: 'ses_done', role: 'assistant'),
      parts: [
        ChatPart({
          'type': 'tool',
          'state': {'status': 'running'},
        }),
      ],
    );
    expect(successfulSessionTurn([tool, _answer()]), isNull);
    final nativeV2 = ChatMessage.fromJson(
      v2MessageJson({
        'id': 'v2-answer',
        'type': 'assistant',
        'time': {
          'created': _at.millisecondsSinceEpoch,
          'completed': _at
              .add(const Duration(seconds: 1))
              .millisecondsSinceEpoch,
        },
        'content': [
          {'type': 'text', 'text': 'Xong'},
        ],
        'finish': 'stop',
      }, 'ses_done'),
    );
    expect(successfulSessionTurn([nativeV2])?.info.id, 'v2-answer');
    const parents = {'child': 'root', 'grandchild': 'child', 'loop': 'loop'};
    expect(belongsToSession('root', 'grandchild', parents), true);
    expect(belongsToSession('root', 'unrelated', parents), false);
    expect(belongsToSession('root', 'loop', parents), false);
  });

  test('captured v2 idle outcomes retain the successful turn and reject interruption', () {
    final fixture = jsonDecode(
      File('test/fixtures/opencode_v2/all_messages.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final messages = (fixture['data'] as List)
        .map(
          (row) => ChatMessage.fromJson(
            v2MessageJson(row as Map<String, dynamic>, 'ses_done'),
          ),
        )
        .toList();
    expect(successfulSessionTurn(messages)?.text, 'pong');
    final interrupted = ChatMessage.fromJson(
      v2MessageJson({
        'id': 'interrupted',
        'type': 'idle',
        'outcome': 'interrupted',
        'time': {'created': _at.millisecondsSinceEpoch},
      }, 'ses_done'),
    );
    expect(successfulSessionTurn([_answer(), interrupted]), isNull);
  });

  for (final protocol in OpencodeProtocol.values) {
    test(
      'OpenCode $protocol allows explicit disabling of the idle sweeper',
      () async {
        final client = _CompletionClient(protocol, automated: false)
          ..statuses['ses_done'] = const OpencodeSessionStatus(type: 'busy');
        final harness = _Harness(client, autoArchive: false);
        await harness.start();
        client.statuses.clear();
        harness.sse.emit(
          const OpencodeEvent(
            type: 'session.idle',
            directory: '/fixture',
            properties: {'sessionID': 'ses_done'},
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await harness.complete();
        harness.clock = harness.clock.add(const Duration(hours: 1));
        await harness.controller.refresh();
        await harness.complete();
        expect(
          harness.container.read(autoSessionArchiveEnabledProvider),
          false,
        );
        expect(harness.timers, isEmpty);
        expect(harness.idleTimers, isEmpty);
        expect(client.updates, isEmpty);
        expect(harness.lane.isRunning, false);
        expect(harness.lane.archivedAt, isNull);
        expect(
          harness.container
              .read(activeSessionsProvider('server'))
              .map((lane) => lane.id),
          ['ses_done'],
        );
        await harness.controller.archiveLane(harness.lane);
        expect(harness.lane.archivedAt, isNotNull);
        await harness.controller.archiveLane(harness.lane, restore: true);
        expect(harness.lane.archivedAt, isNull);
      },
    );
    test(
      'OpenCode $protocol archives a verified generated session and preserves restore',
      () async {
        final client = _CompletionClient(protocol);
        final harness = _Harness(client);
        await harness.start();
        await harness.complete();
        expect(
          client.updates.where((row) => row.archivedAt != null),
          hasLength(1),
        );
        expect(harness.lane.archivedBy, 'auto');
        expect(harness.lane.archivedAt, isNotNull);
        await harness.controller.refresh();
        expect(harness.lane.archivedBy, 'auto');
        await harness.controller.archiveLane(harness.lane, restore: true);
        await harness.complete();
        expect(
          client.updates.where((row) => row.archivedAt != null),
          hasLength(1),
        );
        expect(harness.lane.archivedAt, isNull);
      },
    );
  }

  test('sandbox workflow stays visible while running and auto-archives after success', () async {
    const root = '/workspace/remote-cli';
    const sandbox = '$root/.worktrees/081';
    final client = _CompletionClient(OpencodeProtocol.v1)
      ..projectList = [
        OpencodeProject(
          id: 'p',
          worktree: '$root/.worktrees/001',
          sandboxes: [sandbox],
        ),
      ]
      ..sessionLists = {
        sandbox: [
          AccountSession(
            source: _generatedSource(),
            backend: AgentBackendId.opencode,
            id: 'ses_done',
            projectId: 'p',
            directory: sandbox,
            title: 'task 081: Workflow',
            updatedAt: _at,
          ),
        ],
      }
      ..statuses = {'ses_done': const OpencodeSessionStatus(type: 'busy')};
    final harness = _Harness(client);
    await harness.start();
    await harness.complete();
    expect(harness.lane.isRunning, isTrue);
    expect(harness.lane.archivedAt, isNull);
    expect(client.updates, isEmpty);
    client.statuses.clear();
    harness.sse.emit(
      const OpencodeEvent(
        type: 'session.idle',
        directory: sandbox,
        properties: {'sessionID': 'ses_done'},
      ),
    );
    harness.clock = harness.clock.add(const Duration(minutes: 6));
    await harness.controller.refresh();
    await harness.complete();
    expect(harness.lane.archivedAt, isNotNull);
    expect(harness.lane.archivedBy, 'auto');
    expect(client.updates.single.directory, sandbox);
    await harness.controller.refresh();
    expect(harness.lane.archivedBy, 'auto');
    expect(harness.lane.directory, sandbox);
  });

  test(
    'OpenCode headless exit reaches the shared completion controller',
    () async {
      final native = _CompletionClient(OpencodeProtocol.v1);
      final wire = _ProcessWire();
      addTearDown(wire.close);
      final harness = _Harness(
        MultiAgentClient(opencode: native, backends: {}, bridge: wire),
      );
      await harness.start();
      await harness.complete();
      expect(native.updates, isEmpty);
      expect(harness.lane.isRunning, true);
      wire.kind = null;
      wire.stream.add(
        BridgeEvent.fromJson({
          'id': 'process-exit',
          'type': 'session.status',
          'backend': 'opencode',
          'sessionId': 'ses_done',
          'at': _at.add(const Duration(seconds: 2)).toIso8601String(),
          'data': {'status': 'idle', 'state': 'idle'},
        }),
      );
      await Future<void>.delayed(Duration.zero);
      await harness.complete();
      expect(
        native.updates.where((row) => row.archivedAt != null),
        hasLength(1),
      );
    },
  );

  test('OpenCode resident TUI keeps its finished chat visible', () async {
    final native = _CompletionClient(OpencodeProtocol.v1);
    final wire = _ProcessWire()..kind = 'interactive';
    addTearDown(wire.close);
    final harness = _Harness(
      MultiAgentClient(opencode: native, backends: {}, bridge: wire),
    );
    await harness.start();
    await harness.complete();
    expect(native.updates.where((row) => row.archivedAt != null), isEmpty);
  });

  test(
    'app prompt claims a generated OpenCode session before sending',
    () async {
      final native = _CompletionClient(OpencodeProtocol.v1);
      final wire = _ProcessWire()..kind = null;
      addTearDown(wire.close);
      final client = MultiAgentClient(
        opencode: native,
        backends: {},
        bridge: wire,
      );
      await client.promptAsync(
        'ses_done',
        directory: '/fixture',
        text: 'Tiếp tục',
      );
      expect(wire.interactiveClaims, ['/sessions/ses_done/view']);
      expect(wire.row['autoArchiveEligible'], false);
      final harness = _Harness(client);
      await harness.start();
      await harness.complete();
      expect(native.updates, isEmpty);
    },
  );

  test(
    'native idle after a busy TUI turn releases process overlay state',
    () async {
      final native = _CompletionClient(OpencodeProtocol.v1);
      native.statuses['ses_done'] = const OpencodeSessionStatus(type: 'busy');
      final wire = _ProcessWire()..kind = 'interactive';
      addTearDown(wire.close);
      final harness = _Harness(
        MultiAgentClient(opencode: native, backends: {}, bridge: wire),
      );
      await harness.start();
      await harness.complete();
      expect(native.updates, isEmpty);
      native.statuses.clear();
      harness.sse.emit(
        OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': 'ses_done'},
        ),
      );
      await harness.complete();
      expect(native.updates.where((row) => row.archivedAt != null), isEmpty);
    },
  );

  for (final backend in [AgentBackendId.claude, AgentBackendId.antigravity]) {
    test(
      '$backend relies on the bridge inactivity policy for app sessions',
      () async {
        final wire = _CompletionWire(backend)
          ..automated = false
          ..origin = 'app';
        addTearDown(wire.close);
        final client = BridgeSessionClient(
          wire,
          backend,
          BridgeBackendInfo.fromJson({
            'id': backend.name,
            'installed': true,
            'capabilities': {
              'sessions': true,
              'archive': true,
              'complete': true,
            },
          }),
        );
        final harness = _Harness(
          MultiAgentClient(
            opencode: null,
            backends: {backend: client},
            bridge: wire,
          ),
          autoArchive: false,
        );
        await harness.container
            .read(serverRepositoryProvider.notifier)
            .save(
              testServer(id: 'server').withBackends({backend}),
              secret: testPasswordSecret,
            );
        await harness.start();
        await harness.complete();
        harness.clock = harness.clock.add(const Duration(hours: 1));
        await harness.controller.refresh();
        await harness.complete();
        expect(wire.patches, isEmpty);
        expect(harness.timers, isEmpty);
        expect(harness.lane.sessionState, AgentSessionState.finished);
        expect(harness.lane.remoteArchived, false);
        expect(
          harness.container
              .read(activeSessionsProvider('server'))
              .map((lane) => lane.id),
          [harness.lane.id],
        );
      },
    );
    test(
      '$backend uses guarded automatic archive instead of manual archive',
      () async {
        final wire = _CompletionWire(backend);
        addTearDown(wire.close);
        final client = BridgeSessionClient(
          wire,
          backend,
          BridgeBackendInfo.fromJson({
            'id': backend.name,
            'installed': true,
            'capabilities': {
              'sessions': true,
              'archive': true,
              'complete': true,
            },
          }),
        );
        final harness = _Harness(
          MultiAgentClient(
            opencode: null,
            backends: {backend: client},
            bridge: wire,
          ),
        );
        await harness.start();
        await harness.complete();
        expect(wire.patches, hasLength(1));
        expect(wire.patches.single['reason'], 'completed');
        expect(wire.patches.single['expectedUpdatedAt'], wire.row['updatedAt']);
        expect(harness.lane.remoteArchived, true);
        expect(harness.lane.archivedBy, 'auto');
      },
    );
  }

  test(
    'new prompt racing native PATCH restores instead of hiding active work',
    () async {
      final client = _CompletionClient(OpencodeProtocol.v1);
      client.duringArchive = () {
        client.history = [_answer(), _user()];
        client.statuses['ses_done'] = const OpencodeSessionStatus(type: 'busy');
      };
      final harness = _Harness(client);
      await harness.start();
      await harness.complete();
      expect(client.updates.map((row) => row.restore), [false, true]);
      expect(harness.lane.archivedAt, isNull);
    },
  );

  test('a running grandchild keeps the root session open', () async {
    final client = _CompletionClient(OpencodeProtocol.v1);
    client.sessionLists['/fixture']!.addAll([
      OpencodeSession(
        id: 'child',
        parentId: 'ses_done',
        projectId: 'p',
        directory: '/fixture',
        title: 'Agent con',
      ),
      OpencodeSession(
        id: 'grandchild',
        parentId: 'child',
        projectId: 'p',
        directory: '/fixture',
        title: 'Agent cháu',
      ),
    ]);
    client.statuses['grandchild'] = const OpencodeSessionStatus(type: 'busy');
    final harness = _Harness(client);
    await harness.start();
    await harness.complete();
    expect(client.updates, isEmpty);
  });

  test(
    'native archive SSE is accepted; a later user turn restores it',
    () async {
      final client = _CompletionClient(OpencodeProtocol.v1);
      final harness = _Harness(client);
      client.duringArchive = () => harness.sse.emit(
        OpencodeEvent(
          type: 'session.updated',
          properties: {
            'info': client.sessionLists['/fixture']!.single.toJson(),
          },
        ),
      );
      await harness.start();
      await harness.complete();
      expect(client.updates, hasLength(1));
      client.history = [_answer(), _user()];
      harness.sse.emit(
        OpencodeEvent(
          type: 'message.updated',
          properties: {
            'info': {'id': 'new-user', 'sessionID': 'ses_done', 'role': 'user'},
          },
        ),
      );
      await harness.complete();
      expect(client.updates.last.restore, true);
      expect(harness.lane.archivedAt, isNull);
    },
  );

  test(
    'failed confirmation after native PATCH rolls back the archive',
    () async {
      final client = _CompletionClient(OpencodeProtocol.v1)
        ..failAfterArchive = true;
      final harness = _Harness(client);
      await harness.start();
      await harness.complete();
      expect(client.updates.map((row) => row.restore), [false, true]);
      expect(harness.lane.archivedAt, isNull);
    },
  );
}
