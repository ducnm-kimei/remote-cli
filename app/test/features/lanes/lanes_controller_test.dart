import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/reconnect_history.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lane_transition.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _PartialArchiveClient extends FakeLaneClient {
  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    throw BridgeArchiveException(
      OpencodeSession(
        id: id,
        directory: directory,
        title: 'Original',
        archivedAt: archivedAt,
      ),
      'Codex child: Giao thức Codex chưa được hỗ trợ',
    );
  }
}

Future<void> flushAsync() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late ProviderContainer container;
  late FakeConnectionManager manager;
  late FakeLaneClient client;
  late List<FakeSseClient> streams;
  final project = OpencodeProject(
    id: 'p',
    worktree: '/backend',
    sandboxes: ['/branch'],
  );

  LaneState state() => container.read(lanesControllerProvider('server'));
  LanesController controller() =>
      container.read(lanesControllerProvider('server').notifier);
  void ready([String id = 'server']) =>
      manager.emit(id, const ServerConnection(status: ConnectionStatus.ready));

  setUp(() {
    manager = FakeConnectionManager();
    client = FakeLaneClient()
      ..projectList = [project]
      ..sessionLists = {
        '/backend': const [
          OpencodeSession(
            id: 'ses_1',
            projectId: 'p',
            directory: '/other-worktree',
            title: 'Original',
          ),
          OpencodeSession(id: 'ses_child', parentId: 'ses_1'),
        ],
      }
      ..statuses = {'ses_1': const OpencodeSessionStatus(type: 'busy')}
      ..permissions = const [PendingRequest(id: 'per_1', sessionId: 'ses_1')]
      ..questions = const [PendingRequest(id: 'que_1', sessionId: 'ses_1')];
    manager.clients['server'] = client;
    streams = [];
    container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final stream = FakeSseClient(uri);
          streams.add(stream);
          return stream;
        }),
      ],
    );
    addTearDown(container.dispose);
    state();
  });

  test(
    'partial archive applies parent state before reporting child failure',
    () async {
      final partial = _PartialArchiveClient()
        ..projectList = [project]
        ..sessionLists = client.sessionLists;
      manager.clients['server'] = partial;
      ready();
      await flushAsync();
      await expectLater(
        controller().archiveLane(state().lanes['ses_1']!),
        throwsA(
          isA<BridgeArchiveException>().having(
            (error) => error.message,
            'message',
            contains('Codex child'),
          ),
        ),
      );
      expect(state().lanes['ses_1']!.archivedAt, isNotNull);
    },
  );

  test('explicit bridge archive flag clears an old OpenCode archive', () async {
    ready();
    await flushAsync();
    controller().updateBridgeSession(
      OpencodeSession(
        id: 'ses_1',
        directory: '/other-worktree',
        archivedAt: DateTime.utc(2026),
      ),
      archived: true,
    );
    expect(state().lanes['ses_1']!.archivedAt, isNotNull);
    controller().updateBridgeSession(
      const OpencodeSession(id: 'ses_1', directory: '/other-worktree'),
      archived: false,
    );
    expect(state().lanes['ses_1']!.archivedAt, isNull);
  });

  test(
    'v1 initial snapshot finds workflow sessions in sandboxes without SSE',
    () async {
      const root = '/workspace/remote-cli';
      const sandbox = '$root/.worktrees/081';
      client
        ..projectList = [
          OpencodeProject(
            id: 'repo',
            worktree: '$root/.worktrees/001',
            sandboxes: [sandbox],
          ),
        ]
        ..sessionLists = {
          sandbox: const [
            OpencodeSession(
              id: 'ses_task_081',
              projectId: 'repo',
              directory: sandbox,
              title: 'task 081: Workflow',
            ),
          ],
        }
        ..statuses = {'ses_task_081': const OpencodeSessionStatus(type: 'busy')}
        ..permissions = []
        ..questions = [];
      ready();
      await flushAsync();

      expect(state().hasSnapshot, isTrue);
      expect(state().lanes.keys, ['ses_task_081']);
      expect(state().lanes['ses_task_081']!.directory, sandbox);
      expect(state().lanes['ses_task_081']!.status, LaneStatus.busy);
    },
  );

  test(
    'waits for ready, snapshots all directories and retains one SSE per server',
    () async {
      await flushAsync();
      expect(client.snapshots, 0);
      ready();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!state().hasSnapshot && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(state().hasSnapshot, isTrue);
      expect(client.snapshots, 1);
      expect(state().lanes.keys, ['ses_1']);
      final lane = state().lanes['ses_1']!;
      expect(lane.status, LaneStatus.busy);
      expect(lane.pendingPermission, 1);
      expect(lane.pendingQuestion, 1);
      for (final directories in [
        client.statusDirectories,
        client.permissionDirectories,
        client.questionDirectories,
      ]) {
        expect(directories.toSet(), {'/other-worktree'});
      }
      final subscription = container.listen(
        lanesControllerProvider('server'),
        (_, _) {},
      );
      subscription.close();
      await flushAsync();
      expect(streams, hasLength(1));
      expect(streams.single.closed, isFalse);
    },
  );

  test(
    'SSE recovery repairs pending state without reloading the session list',
    () async {
      ready();
      await flushAsync();
      streams.single.emit(const OpencodeEvent(type: 'server.connected'));
      await flushAsync();
      expect(client.snapshots, 2);
      streams.single.emit(const OpencodeEvent(type: 'reconnecting'));
      expect(state().reconnecting, isFalse);
      expect(state().error, contains('OpenCode'));
      client.sessionLists = {
        '/backend': const [
          OpencodeSession(id: 'ses_new', projectId: 'p', directory: '/backend'),
        ],
      };
      client.permissions = [];
      client.questions = [];
      streams.single.emit(const OpencodeEvent(type: 'reconnected'));
      await flushAsync();
      expect(state().reconnecting, isFalse);
      expect(state().lanes.keys, ['ses_1']);
      expect(state().permissions, isEmpty);
      expect(state().questions, isEmpty);
      expect(client.snapshots, 2);
    },
  );

  test(
    'one outage of the event stream takes one history line each way',
    () async {
      ready();
      await flushAsync();
      streams.single.emit(const OpencodeEvent(type: 'server.connected'));
      await flushAsync();
      streams.single.emit(const OpencodeEvent(type: 'reconnecting'));
      streams.single.emit(const OpencodeEvent(type: 'reconnecting'));
      streams.single.emit(const OpencodeEvent(type: 'reconnected'));
      streams.single.emit(const OpencodeEvent(type: 'server.connected'));
      await flushAsync();
      expect(
        [
          for (final event in container.read(
            reconnectHistoryProvider('server'),
          ))
            if (event.reason.startsWith('opencode_'))
              (event.reason, event.trigger),
        ],
        [('opencode_lost', 'stream_closed'), ('opencode_back', null)],
      );
    },
  );

  test(
    'events during refresh are replayed over snapshot and requests deduplicate',
    () async {
      ready();
      await flushAsync();
      final pending = Completer<List<OpencodeProject>>();
      client.nextProjects = pending;
      final refresh = controller().refresh();
      streams.single.emit(
        const OpencodeEvent(
          type: 'session.updated',
          properties: {
            'info': {'id': 'ses_1', 'title': 'Realtime rename'},
          },
        ),
      );
      streams.single.emit(
        const OpencodeEvent(
          type: 'permission.asked',
          properties: {'id': 'per_1', 'sessionID': 'ses_1'},
        ),
      );
      streams.single.emit(
        const OpencodeEvent(
          type: 'session.created',
          directory: '/backend',
          properties: {
            'info': {'id': 'ses_new', 'projectID': 'p', 'title': 'New lane'},
          },
        ),
      );
      pending.complete([project]);
      await refresh;
      expect(state().lanes['ses_1']!.title, 'Realtime rename');
      expect(state().lanes['ses_1']!.pendingPermission, 1);
      expect(state().lanes['ses_new']!.title, 'New lane');
    },
  );

  test('failed initial snapshot can recover over SSE; create is visible immediately', () async {
    client.failSnapshot = true;
    ready();
    await flushAsync();
    expect(state().error, isNotNull);
    expect(streams, hasLength(1));
    client.failSnapshot = false;
    streams.single.emit(const OpencodeEvent(type: 'server.connected'));
    await flushAsync();
    expect(state().error, isNull);
    final created = await controller().createLane('/backend', title: 'Created');
    expect(state().lanes[created.id]!.title, 'Created');
  });

  test('disconnect closes SSE and late snapshots cannot overwrite a new connection', () async {
    ready();
    await flushAsync();
    final pending = Completer<List<OpencodeProject>>();
    client.nextProjects = pending;
    final oldRefresh = controller().refresh();
    await manager.disconnect('server');
    await flushAsync();
    expect(streams.first.closed, isTrue);
    final replacement = FakeLaneClient()
      ..projectList = [OpencodeProject(id: 'new', worktree: '/new')]
      ..sessionLists = {
        '/new': const [
          OpencodeSession(
            id: 'ses_replacement',
            projectId: 'new',
            directory: '/new',
          ),
        ],
      };
    manager.clients['server'] = replacement;
    ready();
    await flushAsync();
    pending.complete([project]);
    await oldRefresh;
    expect(state().lanes.keys, ['ses_replacement']);
    expect(streams, hasLength(2));
  });

  test('servers have isolated state and separate SSE streams', () async {
    final other = FakeLaneClient()
      ..projectList = [OpencodeProject(id: 'q', worktree: '/web')];
    manager.clients['other'] = other;
    container.read(lanesControllerProvider('other'));
    ready();
    ready('other');
    await flushAsync();
    expect(streams, hasLength(2));
    expect(state().lanes.keys, ['ses_1']);
    expect(container.read(lanesControllerProvider('other')).lanes, isEmpty);
  });

  test('reconnect snapshot emits missed transitions once and preserves pre-loss lane state', () async {
    ready();
    await flushAsync();
    final transitions = <LaneTransition>[];
    final subscription = controller().transitions.listen(transitions.add);
    addTearDown(subscription.cancel);
    manager.emit(
      'server',
      const ServerConnection(
        status: ConnectionStatus.reconnecting,
        reconnectAttempt: 1,
      ),
    );
    await flushAsync();
    expect(state().lanes['ses_1']!.status, LaneStatus.busy);
    expect(streams.first.closed, isTrue);
    final replacement = FakeLaneClient()
      ..projectList = [project]
      ..sessionLists = {
        '/backend': const [
          OpencodeSession(id: 'ses_1', projectId: 'p', directory: '/backend'),
          OpencodeSession(id: 'ses_new', projectId: 'p', directory: '/backend'),
        ],
      }
      ..permissions = const [PendingRequest(id: 'per_new', sessionId: 'ses_1')];
    manager.clients['server'] = replacement;
    ready();
    await flushAsync();
    expect(state().lanes['ses_1']!.status, LaneStatus.idle);
    expect(
      transitions.map((transition) => transition.event.type),
      containsAll(['session.created', 'session.status', 'permission.asked']),
    );
    final count = transitions.length;
    streams.last.emit(const OpencodeEvent(type: 'server.connected'));
    await flushAsync();
    expect(transitions.length, count);
    expect(replacement.snapshots, 2);
  });
}
