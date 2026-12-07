import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/project_label.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/project_group_preferences.dart';

import '../../support/fake_secure_store.dart';

void main() {
  test('shared native project IDs cannot merge unrelated checkout paths', () {
    final state = LaneState(
      projects: [OpencodeProject(id: 'same-id', worktree: '/one/shop')],
      lanes: {
        for (final path in ['/one/shop', '/two/shop'])
          path: Lane(
            id: path,
            title: path,
            directory: path,
            projectId: 'same-id',
            updatedAt: DateTime.utc(2026),
          ),
      },
    );
    expect(
      state.groups.map((group) => group.project.worktree),
      unorderedEquals(['/one/shop', '/two/shop']),
    );
  });

  test(
    'one normalizer supports conventional and reported external worktrees',
    () {
      const root = '/workspace/shop';
      for (final path in [
        '$root/.worktrees/task',
        '$root/.claude/worktrees/task',
        '/external/task',
        '/external/task/src',
      ]) {
        expect(
          normalizeProjectDirectory(
            path,
            worktreeRoots: {'/external/task': root},
          ),
          root,
        );
        expect(
          sessionProjectLabel(
            normalizeProjectDirectory(
              path,
              worktreeRoots: {'/external/task': root},
            ),
          ),
          'shop',
        );
      }
      expect(normalizeProjectDirectory('/other/task'), '/other/task');
      expect(
        normalizeProjectDirectory(
          '/external/task-other',
          worktreeRoots: {'/external/task': root},
        ),
        '/external/task-other',
      );
      expect(
        normalizeProjectDirectory(
          '/workspace/shop//.claude/worktrees/x/./src/../',
        ),
        root,
      );
      expect(
        normalizeProjectDirectory(r'C:\projects\shop\.claude\worktrees\x'),
        'C:/projects/shop',
      );
      expect(
        normalizeProjectDirectory('/elsewhere/x', projectRoot: root),
        root,
      );
      expect(
        OpencodeProject(
          id: 'repo',
          worktree: '$root/.claude/worktrees/x',
        ).rootDirectory,
        root,
      );
    },
  );

  test('all CLIs share root groups while equal names and unknown roots stay separate', () {
    const root = '/workspace/shop';
    final lanes = <Lane>[];
    for (final backend in AgentBackendId.values) {
      for (final directory in [
        root,
        '$root/.worktrees/a',
        '$root/.claude/worktrees/b',
        '/external/feature',
      ]) {
        lanes.add(
          Lane(
            id: '${backend.name}-$directory',
            backend: backend,
            title: 'Session',
            directory: directory,
            projectId: '',
            updatedAt: DateTime.utc(2026),
          ),
        );
      }
    }
    for (final path in ['/other/shop', '/unknown/feature']) {
      lanes.add(
        Lane(
          id: path,
          title: path,
          directory: path,
          projectId: '',
          updatedAt: DateTime.utc(2026),
        ),
      );
    }
    final state = LaneState(
      projects: [
        OpencodeProject(
          id: 'repo',
          worktree: root,
          sandboxes: ['/external/feature'],
        ),
      ],
      lanes: {for (final lane in lanes) lane.key: lane},
    );
    expect(state.groups, hasLength(3));
    expect(
      state.groups.singleWhere((group) => group.project.worktree == root).lanes,
      hasLength(12),
    );
    expect(
      state.groups.where((group) => group.project.name == 'shop'),
      hasLength(2),
    );
    expect(
      state.creationProjects.map((project) => project.worktree),
      unorderedEquals([root, '/other/shop', '/unknown/feature']),
    );
    expect(
      state.lanes.values.map((lane) => lane.directory),
      lanes.map((lane) => lane.directory),
    );
    for (final lane in lanes.where(
      (lane) => lane.directory == '/external/feature',
    )) {
      expect(state.worktreeLabel(lane), 'feature');
    }
  });

  test('project order uses the latest response while badges retain state', () {
    Lane lane(
      String id,
      String directory,
      int minute, {
      LaneStatus status = LaneStatus.idle,
      int questions = 0,
    }) => Lane(
      id: id,
      title: id,
      directory: directory,
      projectId: '',
      updatedAt: DateTime.utc(2026, 12, 7, 1, minute),
      lastAssistantResponse: AssistantResponse(
        id: id,
        at: DateTime.utc(2026, 12, 7, 1, minute),
      ),
      status: status,
      pendingQuestion: questions,
    );
    final lanes = [
      lane('old-waiting', '/old', 1, questions: 1),
      lane('new-idle', '/new', 30),
      lane('busy', '/busy', 2, status: LaneStatus.busy),
      lane('recent', '/busy', 40),
    ];
    final groups = LaneState(lanes: {for (final lane in lanes) lane.id: lane})
        .groups;
    expect(groups.map((group) => group.project.worktree), [
      '/busy',
      '/new',
      '/old',
    ]);
    expect(groups.last.waitingCount, 1);
    expect(groups.first.runningCount, 1);
  });

  test(
    'explicit root metadata survives snapshots, partial SSE and serialization',
    () {
      final session = OpencodeSession.fromJson({
        'id': 'external',
        'directory': '/outside/feature',
        'projectRoot': '/repo/shop',
      });
      expect(
        OpencodeSession.fromJson(session.toJson()).projectRoot,
        '/repo/shop',
      );
      var state = laneSnapshot(
        projects: const [],
        sessions: [session],
        statuses: const {},
        permissions: const [],
        questions: const [],
        previous: LaneState(),
      );
      state = apply(
        state,
        const OpencodeEvent(
          type: 'session.updated',
          properties: {
            'info': {'id': 'external', 'title': 'Changed'},
          },
        ),
      );
      final lane = state.lanes['external']!;
      expect(state.projectDirectory(lane), '/repo/shop');
      expect(lane.directory, '/outside/feature');
      expect(
        state.creationProjects.map((project) => project.worktree).toSet(),
        {'/repo/shop'},
      );
    },
  );

  test(
    'collapsed groups survive restart and are isolated by server and full path',
    () async {
      final store = FakeSecureStore();
      ProviderContainer start() => ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      const a = (serverId: 'one', directory: '/workspace/shop');
      const b = (serverId: 'two', directory: '/workspace/shop');
      const c = (serverId: 'one', directory: '/other/shop');
      final first = start();
      await Future.wait([
        first
            .read(projectGroupPreferencesProvider.notifier)
            .setCollapsed(a, true),
        first
            .read(projectGroupPreferencesProvider.notifier)
            .setCollapsed(c, true),
      ]);
      first.dispose();
      final restarted = start();
      addTearDown(restarted.dispose);
      final collapsed = await restarted.read(
        projectGroupPreferencesProvider.future,
      );
      expect(collapsed, {projectGroupStorageKey(a), projectGroupStorageKey(c)});
      expect(collapsed.contains(projectGroupStorageKey(b)), isFalse);
      await restarted
          .read(projectGroupPreferencesProvider.notifier)
          .setCollapsed(a, false);
      expect(
        jsonDecode(store.values[ProjectGroupPreferencesController.storageKey]!),
        [projectGroupStorageKey(c)],
      );
    },
  );
}
