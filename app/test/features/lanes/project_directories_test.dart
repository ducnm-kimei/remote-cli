import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/backend_lanes.dart';
import 'package:remote_cli/features/lanes/project_group_preferences.dart';
import 'package:remote_cli/features/lanes/project_directories.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

const _root = '/workspace/shop';
const _external = '/outside/feature';
const _otherExternal = '/outside/other';

class _ProjectBridge extends RcBridgeClient {
  _ProjectBridge()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  bool rootsAvailable = true;
  final creations = <({String backend, String directory})>[];

  @override
  Stream<BridgeEvent> get events => const Stream.empty();

  BridgeSession row(String backend, String id, String directory) =>
      BridgeSession.fromJson({
        'id': id,
        'backend': backend,
        'title': id,
        'directory': directory,
        'createdAt': '2026-12-07T00:00:00Z',
        'updatedAt': '2026-12-07T00:00:00Z',
        'status': 'idle',
      });

  @override
  Future<BridgeSessionPage> sessionPage({
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
    bool archived = false,
    bool refresh = false,
  }) async {
    if (archived || backend == 'opencode') {
      return const BridgeSessionPage([], null);
    }
    return BridgeSessionPage([
      row(
        backend!,
        before == null ? 'seed' : 'older',
        before == null ? '$_root/.claude/worktrees/seed' : _external,
      ),
    ], before == null && backend == 'claude' ? 'next' : null);
  }

  @override
  Future<List<BridgePermission>> permissions() async => [];

  @override
  Future<BridgeSession> createSession({
    required String backend,
    required String directory,
    String? model,
    String? title,
    String? account,
    String? handoffPacketId,
    String? idempotencyKey,
    Map<String, dynamic>? permissions,
  }) async {
    creations.add((backend: backend, directory: directory));
    return row(backend, 'new', directory);
  }

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    expect((method, path), ('POST', '/projects/resolve'));
    if (!rootsAvailable) {
      throw const RcBridgeException('not_found', 'Older bridge', status: 404);
    }
    final directories = (body!['directories'] as List).cast<String>();
    return [
      if (directories.any([_root, _external, _otherExternal].contains))
        {
          'id': 'project-root:$_root',
          'worktree': _root,
          'sandboxes': directories
              .where([_external, _otherExternal].contains)
              .toList(),
        },
    ];
  }
}

void main() {
  Future<
    ({
      ProviderContainer container,
      FakeChatClient native,
      _ProjectBridge bridge,
    })
  >
  start() async {
    final native = FakeChatClient()
      ..projectList = [OpencodeProject(id: 'repo', worktree: _root)]
      ..sessionLists = {
        _root: const [
          OpencodeSession(id: 'main', projectId: 'repo', directory: _root),
        ],
      };
    final bridge = _ProjectBridge();
    final shared = MultiAgentClient(
      opencode: native,
      bridge: bridge,
      backends: {
        for (final backend in [
          AgentBackendId.claude,
          AgentBackendId.antigravity,
        ])
          backend: BridgeSessionClient(
            bridge,
            backend,
            BridgeBackendInfo.fromJson({
              'id': backend.name,
              'installed': true,
              'capabilities': {'sessions': true, 'prompt': true},
            }),
          ),
      },
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(shared),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
        sessionCompletionSchedulerProvider.overrideWithValue((_) {}),
        staleLaneClockProvider.overrideWithValue(
          () => DateTime.utc(2026, 12, 7),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await bridge.close();
    });
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(id: 'server').withBackends(AgentBackendId.values.toSet()),
          secret: testPasswordSecret,
        );
    container.read(lanesControllerProvider('server'));
    await Future<void>.delayed(Duration.zero);
    await container.read(lanesControllerProvider('server').notifier).refresh();
    return (container: container, native: native, bridge: bridge);
  }

  test('new external sessions received live resolve their project without changing cwd', () async {
    final fixture = await start();
    final controller = fixture.container.read(
      lanesControllerProvider('server').notifier,
    );
    controller.updateBridgeSession(
      const OpencodeSession(
        id: 'antigravity:live',
        backend: AgentBackendId.antigravity,
        directory: _external,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    controller.updateBridgeSession(
      const OpencodeSession(
        id: 'claude:live',
        backend: AgentBackendId.claude,
        directory: _otherExternal,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await controller.createLane(_root, backend: AgentBackendId.claude);
    final state = fixture.container.read(allBackendLanesProvider('server'));
    expect(state.groups.single.project.worktree, _root);
    expect(state.lanes['antigravity:live']!.directory, _external);
    expect(state.lanes['claude:live']!.directory, _otherExternal);
  });

  test(
    'new sessions in every CLI use the root for each supported worktree layout',
    () async {
      final fixture = await start();
      final controller = fixture.container.read(
        lanesControllerProvider('server').notifier,
      );
      for (final backend in [
        AgentBackendId.opencode,
        AgentBackendId.claude,
        AgentBackendId.antigravity,
      ]) {
        for (final directory in [
          '$_root/.worktrees/task',
          '$_root/.claude/worktrees/task',
          _external,
        ]) {
          final created = await controller.createLane(
            directory,
            backend: backend,
          );
          expect(created.directory, _root);
        }
      }
      expect(
        fixture.native.creations.map((request) => request.directory),
        everyElement(_root),
      );
      expect(
        fixture.bridge.creations.map((request) => request.directory),
        everyElement(_root),
      );
      final state = fixture.container.read(lanesControllerProvider('server'));
      expect(
        state.lanes['claude:seed']!.directory,
        '$_root/.claude/worktrees/seed',
      );
      expect(state.groups.single.project.worktree, _root);
    },
  );

  test(
    'older bridge cursors never expose more sessions or reset collapse',
    () async {
      final fixture = await start();
      final container = fixture.container;
      const key = (serverId: 'server', directory: _root);
      await container
          .read(projectGroupPreferencesProvider.notifier)
          .setCollapsed(key, true);
      final before = container
          .read(lanesControllerProvider('server'))
          .lanes
          .length;
      await container
          .read(lanesControllerProvider('server').notifier)
          .loadMoreClaude();
      final state = container.read(lanesControllerProvider('server'));
      expect(state.lanes.length, before);
      expect(state.lanes.containsKey('claude:older'), false);
      expect(state.groups.single.project.worktree, _root);
      expect(state.creationProjects.map((project) => project.worktree), [
        _root,
      ]);
      expect(container.read(projectGroupPreferencesProvider).requireValue, {
        projectGroupStorageKey(key),
      });
    },
  );

  test('unknown external roots remain separate when an older bridge cannot resolve them', () async {
    final fixture = await start();
    fixture.bridge.rootsAvailable = false;
    final controller = fixture.container.read(
      lanesControllerProvider('server').notifier,
    );
    controller.updateBridgeSession(
      const OpencodeSession(
        id: 'claude:older',
        backend: AgentBackendId.claude,
        directory: _external,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final state = fixture.container.read(lanesControllerProvider('server'));
    expect(state.error, isNull);
    expect(
      state.groups.map((group) => group.project.worktree),
      unorderedEquals([_root, _external]),
    );
    expect(state.lanes['claude:older']!.directory, _external);
  });

  test(
    'known OpenCode sandbox mappings survive restart and missing metadata',
    () async {
      final store = FakeSecureStore();
      final native = FakeChatClient();
      final first = await resolveProjectDirectories(
        native,
        [_external],
        store: store,
        serverId: 'server',
        knownProjects: [
          OpencodeProject(id: 'repo', worktree: _root, sandboxes: [_external]),
        ],
      );
      final restored = await resolveProjectDirectories(
        native,
        [_external],
        store: store,
        serverId: 'server',
      );
      for (final projects in [first, restored]) {
        final state = LaneState(
          projects: projects,
          lanes: {
            'external': Lane(
              id: 'external',
              title: 'External',
              directory: _external,
              projectId: 'repo',
              updatedAt: DateTime.utc(2026),
            ),
          },
        );
        expect(state.projectDirectory(state.lanes['external']!), _root);
        expect(state.creationProjects.single.worktree, _root);
      }
    },
  );
}
