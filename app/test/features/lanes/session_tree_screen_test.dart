import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/sheet_test_support.dart';
import 'refresh_bridge_fixture.dart';

void main() {
  setUpAll(loadSheetTestFonts);

  final now = DateTime.utc(2026, 12, 10, 12);
  Lane lane(
    String id, {
    String? title,
    String? parentSessionId,
    String? treeParentId,
    int pendingQuestion = 0,
    AgentSessionState? state,
    SessionOrigin? origin,
    int days = 0,
  }) => Lane(
    id: 'claude:$id',
    backend: AgentBackendId.claude,
    accountId: 'main',
    title: title ?? id,
    directory: '/fixture',
    projectId: 'p',
    updatedAt: now.subtract(Duration(days: days)),
    createdAt: now.subtract(Duration(days: days + 1)),
    parentSessionId: parentSessionId,
    treeParentId: treeParentId,
    pendingQuestion: pendingQuestion,
    sessionState: state,
    origin: origin,
  );

  Future<void> loadLogos(WidgetTester tester) async {
    final context = tester.element(
      find.byKey(const ValueKey('sheet-test-capture')),
    );
    await tester.runAsync(() async {
      for (final id in AgentBackendId.values) {
        if (id.asset case final asset?) {
          await precacheImage(AssetImage(asset), context);
        }
      }
    });
    await tester.pumpAndSettle();
  }

  OpencodeClient treeCapableClient() {
    final bridge = RefreshBridgeClient();
    addTearDown(bridge.close);
    final backend = BridgeSessionClient(
      bridge,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({
        'id': 'claude',
        'installed': true,
        'capabilities': {
          'sessions': true,
          'history': true,
          'prompt': true,
          'sessionTree': true,
        },
      }),
    );
    return MultiAgentClient(
      opencode: null,
      backends: {AgentBackendId.claude: backend},
      bridge: bridge,
    );
  }

  Future<ProviderContainer> setup(
    WidgetTester tester, {
    required List<Lane> lanes,
    bool sessionTree = false,
    bool allServers = false,
    Map<String, String> displayParents = const {},
    Size size = const Size(430, 1400),
  }) async {
    usePhoneViewport(tester);
    tester.view.physicalSize = size;
    final client = FakeChatClient();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    })..clients['server'] = client;
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        laneClientProvider('server')
            .overrideWithValue(sessionTree ? treeCapableClient() : client),
        staleLaneClockProvider.overrideWithValue(() => now),
        lanesControllerProvider('server').overrideWith(
          () => FakeLanesController(
            'server',
            LaneState(
              projects: [OpencodeProject(id: 'p', worktree: '/fixture')],
              lanes: {for (final lane in lanes) lane.key: lane},
              displayParents: displayParents,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: 'server',
            name: 'Mac',
          ).withBackends(AgentBackendId.values.toSet()),
          secret: testPasswordSecret,
        );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: SheetTestApp(
          home: GlobalLanesScreen(
            initialServerId: allServers ? null : 'server',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  Finder row(String id) =>
      find.byKey(ValueKey('session-row-server/claude:$id'));

  testWidgets('renders leader, task and phase with indentation', (
    tester,
  ) async {
    await setup(
      tester,
      lanes: [
        lane('leader', title: 'Leader S10'),
        lane('task', title: 'Task S10-01', parentSessionId: 'claude:leader'),
        lane('phase', title: 'Phase build', parentSessionId: 'claude:task'),
      ],
    );

    expect(row('leader'), findsOneWidget);
    expect(row('task'), findsOneWidget);
    expect(row('phase'), findsOneWidget);
    expect(find.text('└'), findsNWidgets(2));
    expect(find.textContaining('con của'), findsNothing);

    final leaderY = tester.getTopLeft(row('leader')).dy;
    final taskY = tester.getTopLeft(row('task')).dy;
    final phaseY = tester.getTopLeft(row('phase')).dy;
    expect(leaderY, lessThan(taskY));
    expect(taskY, lessThan(phaseY));
    expect(
      tester.getTopLeft(find.text('Task S10-01')).dx,
      greaterThan(tester.getTopLeft(find.text('Leader S10')).dx),
    );
  });

  testWidgets('keeps an archived OpenCode S15 leader as live task context', (
    tester,
  ) async {
    final leader = Lane(
      id: 'ses_leader',
      title: 'OpenCode S15',
      directory: '/workspace/spamkt-cook2-s15',
      projectId: 'spamkt',
      updatedAt: now,
      archivedAt: now,
    );
    final task = Lane(
      id: 'ses_active',
      title: 'OpenCode S15-22',
      directory: '/workspace/spamkt-cook2-s15-22',
      projectId: 'spamkt',
      updatedAt: now,
      status: LaneStatus.busy,
    );
    await setup(
      tester,
      lanes: [
        task,
        leader,
        lane('unrelated', title: 'Claude S15'),
      ],
      displayParents: {'opencode:ses_active': 'opencode:ses_leader'},
    );

    final leaderRow = find.byKey(
      const ValueKey('session-row-server/ses_leader'),
    );
    final taskRow = find.byKey(const ValueKey('session-row-server/ses_active'));
    expect(leaderRow, findsOneWidget);
    expect(taskRow, findsOneWidget);
    expect(
      tester.getTopLeft(leaderRow).dy,
      lessThan(tester.getTopLeft(taskRow).dy),
    );
    expect(find.text('Claude S15'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('session-toggle-server/ses_leader')),
    );
    await tester.pumpAndSettle();
    expect(taskRow, findsNothing);
    expect(find.text('Claude S15'), findsOneWidget);
  });

  testWidgets('collapsing a parent hides children and surfaces attention', (
    tester,
  ) async {
    await setup(
      tester,
      lanes: [
        lane('leader', title: 'Leader S10'),
        lane('task', title: 'Task', parentSessionId: 'claude:leader'),
        lane(
          'phase',
          title: 'Phase',
          parentSessionId: 'claude:task',
          pendingQuestion: 1,
        ),
      ],
    );

    expect(row('task'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('session-toggle-server/claude:leader')),
    );
    await tester.pumpAndSettle();

    expect(row('task'), findsNothing);
    expect(row('phase'), findsNothing);
    expect(find.text('1 phiên con · cần chú ý'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('session-toggle-server/claude:leader')),
    );
    await tester.pumpAndSettle();
    expect(row('task'), findsOneWidget);
    expect(row('phase'), findsOneWidget);
  });

  testWidgets(
    'OpenCode child hangs under its available parent instead of becoming an orphan',
    (tester) async {
      final parent = Lane(
        id: 'ses_parent',
        backend: AgentBackendId.opencode,
        title: 'cook2-S18',
        directory: '/fixture/spamkt-cook2-s18',
        projectId: 'spamkt',
        updatedAt: now.subtract(const Duration(hours: 3)),
      );
      final archived = Lane(
        id: 'ses_old',
        backend: AgentBackendId.opencode,
        title: 'cook2-S18',
        directory: '/fixture/spamkt-cook2-s18',
        projectId: 'spamkt',
        updatedAt: now.subtract(const Duration(days: 1)),
        archivedAt: now.subtract(const Duration(days: 1)),
      );
      final child = Lane(
        id: 'ses_child',
        backend: AgentBackendId.opencode,
        title: 'cook2-S18-22',
        directory: '/fixture/spamkt-cook2-s18-22',
        projectId: 'spamkt',
        updatedAt: now.subtract(const Duration(minutes: 1)),
        treeParentId: 'ses_old',
        parentSessionId: 'ses_parent',
        treeParentVerified: true,
      );
      await setup(tester, lanes: [child, archived, parent]);

      expect(
        find.byKey(const ValueKey('session-row-server/ses_parent')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('session-row-server/ses_child')),
        findsOneWidget,
      );
      expect(find.textContaining('con của'), findsNothing);
      expect(
        tester.getTopLeft(find.text('cook2-S18')).dy,
        lessThan(tester.getTopLeft(find.text('cook2-S18-22')).dy),
      );
      expect(
        tester.getTopLeft(find.text('cook2-S18-22')).dx,
        greaterThan(tester.getTopLeft(find.text('cook2-S18')).dx),
      );
    },
  );

  testWidgets('missing parent keeps the child visible with a label', (
    tester,
  ) async {
    await setup(
      tester,
      lanes: [
        lane('orphan', title: 'Orphan phase', parentSessionId: 'claude:gone'),
      ],
    );

    expect(row('orphan'), findsOneWidget);
    expect(find.textContaining('con của'), findsOneWidget);
  });

  testWidgets('tree capability prefers treeParentId over parentSessionId', (
    tester,
  ) async {
    await setup(
      tester,
      sessionTree: true,
      lanes: [
        lane('leader', title: 'Leader'),
        lane('old-parent', title: 'Old parent'),
        lane(
          'task',
          title: 'Task',
          parentSessionId: 'claude:old-parent',
          treeParentId: 'claude:leader',
        ),
      ],
    );

    expect(
      tester.getTopLeft(find.text('Task')).dx,
      greaterThan(tester.getTopLeft(find.text('Leader')).dx),
    );
    expect(
      find.byKey(const ValueKey('session-toggle-server/claude:leader')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('session-toggle-server/claude:old-parent')),
      findsNothing,
    );
  });

  testWidgets('legacy server still nests through parentSessionId', (
    tester,
  ) async {
    await setup(
      tester,
      lanes: [
        lane('leader', title: 'Leader'),
        lane('task', title: 'Task', parentSessionId: 'claude:leader'),
      ],
    );

    expect(row('task'), findsOneWidget);
    expect(find.text('└'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('session-toggle-server/claude:leader')),
      findsOneWidget,
    );
  });

  testWidgets('completed children collapse into a row under the parent', (
    tester,
  ) async {
    await setup(
      tester,
      lanes: [
        lane('leader', title: 'Leader'),
        lane(
          'old-child',
          title: 'Done phase',
          parentSessionId: 'claude:leader',
          origin: SessionOrigin.background,
          state: AgentSessionState.finished,
          days: 3,
        ),
      ],
    );

    expect(
      find.byKey(const ValueKey('completed-children-server/claude:leader')),
      findsOneWidget,
    );
    expect(row('old-child'), findsNothing);
    expect(find.text('đã xong (1)'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('completed-children-server/claude:leader')),
    );
    await tester.pumpAndSettle();
    expect(row('old-child'), findsOneWidget);
  });

  for (final allServers in [false, true]) {
    testWidgets('two Codex exec children nest in scope all=$allServers', (
      tester,
    ) async {
      final parent = lane('orchestrator', title: 'Điều phối');
      Lane child(String id) => Lane(
        id: 'cdx:$id',
        backend: AgentBackendId.codex,
        title: 'Task $id',
        directory: '/fixture/.worktrees/$id',
        projectId: 'p',
        updatedAt: now,
        status: LaneStatus.busy,
        sessionState: AgentSessionState.running,
        origin: SessionOrigin.workflow,
        parentSessionId: 'claude:orchestrator',
        treeParentId: 'claude:orchestrator',
      );
      await setup(
        tester,
        allServers: allServers,
        lanes: [child('166'), child('167'), parent],
      );
      expect(find.text('Task 166'), findsOneWidget);
      expect(find.text('Task 167'), findsOneWidget);
      final parentX = tester.getTopLeft(find.text('Điều phối')).dx;
      for (final id in ['166', '167']) {
        expect(
          tester.getTopLeft(find.text('Task $id')).dx,
          greaterThan(parentX),
        );
      }
      expect(find.text('└'), findsNWidgets(2));
      await tester.tap(
        find.byKey(const ValueKey('session-toggle-server/claude:orchestrator')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Task 166'), findsNothing);
      expect(find.text('Task 167'), findsNothing);
      expect(find.textContaining('2 phiên con'), findsOneWidget);
    });
  }

  testWidgets('golden: three-level session tree', (tester) async {
    await setup(
      tester,
      lanes: [
        lane('leader', title: 'Leader S10'),
        lane('task', title: 'Task S10-01', parentSessionId: 'claude:leader'),
        lane('phase', title: 'Phase build', parentSessionId: 'claude:task'),
      ],
    );
    await loadLogos(tester);
    await expectLater(
      find.byKey(const ValueKey('sheet-test-capture')),
      matchesGoldenFile('goldens/session_tree.png'),
    );
  });
}
