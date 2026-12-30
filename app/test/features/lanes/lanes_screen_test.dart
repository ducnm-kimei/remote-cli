import 'dart:async';

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/recovery_notice.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_registry.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/lanes_screen.dart';
import 'package:remote_cli/features/lanes/project_group_preferences.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/opencode_idle_archive.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/router.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';
import 'refresh_bridge_fixture.dart';

void main() {
  final server = testServer();
  final projects = [
    OpencodeProject(id: 'p', worktree: '/workspace/backend'),
    OpencodeProject(id: 'q', worktree: '/workspace/web'),
  ];
  late ProviderContainer container;
  late FakeLanesController lanes;

  Future<void> showScreen(
    WidgetTester tester,
    LaneState state, {
    Size size = const Size(390, 1000),
    String? version,
    String operationLog = '',
  }) async {
    lanes = FakeLanesController(server.id, state);
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(
          () => FakeConnectionManager({
            server.id: ServerConnection(
              status: ConnectionStatus.ready,
              version: version,
              operationLog: operationLog,
            ),
          }),
        ),
        lanesControllerProvider(server.id).overrideWith(() => lanes),
        // These are component tests for the project-grouped lane view. App
        // navigation now lands on GlobalLanesScreen (covered separately).
        if (size.width < 768)
          routerProvider.overrideWith((ref) {
            final router = GoRouter(
              routes: [
                GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
                GoRoute(
                  path: '/chat',
                  builder: (_, _) => const SizedBox.shrink(),
                ),
                GoRoute(
                  path: '/servers/:id',
                  builder: (_, state) =>
                      LanesScreen(serverId: state.pathParameters['id']!),
                  routes: [
                    GoRoute(
                      path: 'lanes/:sessionId',
                      builder: (_, state) => LanesScreen(
                        serverId: state.pathParameters['id']!,
                        selectedSessionId: state.pathParameters['sessionId'],
                      ),
                    ),
                  ],
                ),
              ],
            );
            ref.onDispose(router.dispose);
            return router;
          }),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(server, secret: testPasswordSecret);
    await pumpTestApp(
      tester,
      container,
      location: '/servers/${server.id}',
      size: size,
    );
  }

  LaneState example() {
    final now = DateTime.now().toUtc();
    Lane lane(
      String id,
      String title, {
      int minutes = 1,
      LaneStatus status = LaneStatus.idle,
      int permission = 0,
      int question = 0,
      String project = 'p',
    }) => Lane(
      id: id,
      title: title,
      directory: project == 'p' ? '/workspace/backend' : '/workspace/web',
      projectId: project,
      updatedAt: now.subtract(Duration(minutes: minutes)),
      status: status,
      pendingPermission: permission,
      pendingQuestion: question,
    );
    final list = [
      lane('idle', 'Lane rảnh'),
      lane('busy', 'Lane đang chạy', status: LaneStatus.busy),
      lane('permission', 'Cần duyệt', permission: 2, minutes: 3),
      lane('question', 'Cần trả lời', question: 1, minutes: 2),
      lane('error', 'Lane lỗi', status: LaneStatus.error, project: 'q'),
    ];
    return LaneState(
      projects: projects,
      lanes: {for (final lane in list) lane.id: lane},
    );
  }

  Future<({FakeChatClient client, RefreshBridgeClient bridge})> showLiveScreen(
    WidgetTester tester, {
    Completer<List<OpencodeProject>>? initialLoad,
  }) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = FakeChatClient()
      ..projectList = projects
      ..nextProjects = initialLoad
      ..sessionLists = {
        '/workspace/backend': [
          const OpencodeSession(
            id: 'existing',
            title: 'Lane hiện tại',
            directory: '/workspace/backend',
            projectId: 'p',
          ),
        ],
      };
    final bridge = RefreshBridgeClient();
    final manager =
        FakeConnectionManager({
            server.id: const ServerConnection(status: ConnectionStatus.ready),
          })
          ..clients[server.id] = MultiAgentClient(
            opencode: client,
            backends: {},
            bridge: bridge,
          );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
        staleLaneTimerFactoryProvider.overrideWithValue(
          (_, _) => DormantRefreshTimer(),
        ),
        opencodeIdleArchiveTimerProvider.overrideWithValue(
          (_, _) => DormantRefreshTimer(),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await bridge.close();
    });
    await container
        .read(serverRepositoryProvider.notifier)
        .save(server, secret: testPasswordSecret);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: LanesScreen(serverId: server.id)),
      ),
    );
    await tester.pump();
    return (client: client, bridge: bridge);
  }

  testWidgets(
    'resume shows one neutral line, keeps lanes and later reveals errors',
    (tester) async {
      const error =
          'rc-bridge: luồng sự kiện của CLI bị gián đoạn. Đang thử lại…';
      await showScreen(tester, example().copyWith(error: error));
      expect(find.text(error), findsOneWidget);
      final before = container
          .read(lanesControllerProvider(server.id))
          .lanes
          .keys
          .toSet();
      container.read(resumeGraceProvider.notifier).start();
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('Đang nối lại…'), findsOneWidget);
      expect(find.text(error), findsNothing);
      final manager = container.read(
        connectionManagerProvider.notifier,
      ) as FakeConnectionManager;
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.reconnecting,
          reconnectAttempt: 2,
        ),
      );
      await tester.pump();
      expect(find.text('Đang kết nối lại… (lần 2)'), findsOneWidget);
      expect(find.text('Đang nối lại…'), findsNothing);
      expect(find.text(error), findsNothing);
      manager.emit(
        server.id,
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await tester.pump();
      expect(
        container.read(lanesControllerProvider(server.id)).lanes.keys.toSet(),
        before,
      );
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      expect(find.text(error), findsOneWidget);
      expect(find.text('Đang nối lại…'), findsNothing);
      container.read(resumeGraceProvider.notifier).start();
      lanes.emit(example().copyWith(error: 'Lỗi xác thực: đăng nhập lại.'));
      await tester.pump();
      expect(find.text('Lỗi xác thực: đăng nhập lại.'), findsOneWidget);
      expect(find.text('Đang nối lại…'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
    },
  );

  testWidgets('pull keeps one loader through scan, snapshot, error and retry', (
    tester,
  ) async {
    final fixture = await showLiveScreen(tester);
    await tester.pumpAndSettle();
    final scroll = find.byKey(const ValueKey('lane-list'));
    final loaders = find.byWidgetPredicate(
      (widget) =>
          widget is ProgressIndicator || widget is CupertinoActivityIndicator,
    );
    Future<void> pull() async {
      await tester.drag(scroll, const Offset(0, 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    for (final fail in [false, true, false]) {
      final scan = Completer<void>();
      final snapshot = Completer<List<OpencodeProject>>();
      fixture.bridge.nextScan = scan;
      fixture.client.nextProjects = snapshot;
      final scansBefore = fixture.bridge.scans;
      final snapshotsBefore = fixture.client.snapshots;
      await pull();
      expect(fixture.bridge.scans, scansBefore + 1);
      expect(fixture.client.snapshots, snapshotsBefore);
      expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      expect(loaders, findsOneWidget);
      expect(find.text('Lane hiện tại'), findsOneWidget);
      await pull();
      await tester
          .widget<RefreshIndicator>(find.byType(RefreshIndicator))
          .onRefresh();
      expect(fixture.bridge.scans, scansBefore + 1);
      scan.complete();
      await tester.pump();
      expect(fixture.client.snapshots, snapshotsBefore + 1);
      expect(
        container.read(lanesControllerProvider(server.id)).isLoading,
        isTrue,
      );
      expect(loaders, findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('Lane hiện tại'), findsOneWidget);
      if (fail) {
        snapshot.completeError(StateError('Fixture snapshot failed'));
      } else {
        snapshot.complete(projects);
      }
      await tester.pumpAndSettle();
      expect(loaders, findsNothing);
      expect(find.text('Lane hiện tại'), findsOneWidget);
      expect(
        find.text('Không tải được danh sách lane. Kéo xuống để thử lại.'),
        fail ? findsOneWidget : findsNothing,
      );
      expect(tester.takeException(), isNull);
    }
    expect(fixture.bridge.scans, 3);
  });

  testWidgets('initial load and independent refresh keep their loading bar', (
    tester,
  ) async {
    final initial = Completer<List<OpencodeProject>>();
    final fixture = await showLiveScreen(tester, initialLoad: initial);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    expect(find.text('Lane hiện tại'), findsNothing);
    initial.complete(projects);
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('Lane hiện tại'), findsOneWidget);

    final pending = Completer<List<OpencodeProject>>();
    fixture.client.nextProjects = pending;
    final refreshing = container
        .read(lanesControllerProvider(server.id).notifier)
        .refresh();
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    expect(find.text('Lane hiện tại'), findsOneWidget);
    pending.complete(projects);
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(fixture.bridge.scans, 0);
  });

  testWidgets(
    'worktree lanes join the repository group without a worktree label',
    (tester) async {
      const root = '/workspace/remote-cli';
      const sandbox = '$root/.worktrees/081';
      final lane = Lane(
        id: 'workflow',
        title: 'task 081: Workflow',
        directory: sandbox,
        projectId: 'repo',
        updatedAt: DateTime.utc(2026, 12, 7),
        status: LaneStatus.busy,
      );
      await showScreen(
        tester,
        LaneState(
          projects: [
            OpencodeProject(
              id: 'repo',
              worktree: '$root/.worktrees/001',
              sandboxes: [sandbox],
            ),
          ],
          lanes: {lane.id: lane},
        ),
      );
      expect(find.text('remote-cli'), findsOneWidget);
      expect(find.textContaining('Worktree'), findsNothing);
      expect(find.text('001'), findsNothing);
    },
  );

  testWidgets(
    'server project headers collapse, retain pins and create at the root',
    (tester) async {
      const root = '/workspace/shop';
      const worktree = '$root/.claude/worktrees/task';
      final lane = Lane(
        id: 'branch',
        title: 'Branch',
        directory: worktree,
        projectId: 'repo',
        updatedAt: DateTime.utc(2026),
      );
      await showScreen(
        tester,
        LaneState(
          projects: [OpencodeProject(id: 'repo', worktree: worktree)],
          lanes: {lane.id: lane},
        ),
      );
      await tester.tap(
        find.byKey(const ValueKey('project-toggle-/workspace/shop')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('lane-branch')), findsNothing);
      expect(
        container.read(projectGroupPreferencesProvider).requireValue,
        contains(
          projectGroupStorageKey((serverId: server.id, directory: root)),
        ),
      );
      await container.read(sessionPreferencesProvider.notifier).setFlags((
        serverId: server.id,
        sessionId: lane.key,
      ), pinned: true);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('lane-branch')), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('project-create-/workspace/shop')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tạo lane'));
      await tester.pumpAndSettle();
      expect(lanes.creations.single.directory, root);
      expect(lanes.initial.lanes['branch']!.directory, worktree);
    },
  );

  testWidgets(
    'ready screen groups projects, shows priority badges and sorted lanes',
    (tester) async {
      await showScreen(tester, example());
      expect(find.text('backend'), findsOneWidget);
      expect(find.text('web'), findsOneWidget);
      for (final badge in [
        '⚠️ Chờ duyệt (2)',
        '❓ Chờ trả lời (1)',
        '⏳ Đang chạy',
        '✅ Rảnh',
        '❌ Lỗi',
      ]) {
        expect(find.text(badge), findsOneWidget);
      }
      final ids = ['busy', 'idle', 'permission', 'question'];
      for (var index = 1; index < ids.length; index++) {
        expect(
          tester.getTopLeft(find.byKey(ValueKey('lane-${ids[index - 1]}'))).dy,
          lessThan(
            tester.getTopLeft(find.byKey(ValueKey('lane-${ids[index]}'))).dy,
          ),
        );
      }
      expect(find.text('2 phút trước'), findsOneWidget);
    },
  );

  testWidgets(
    'temporary titles and registered IDs stay hidden when transferred lanes are shown',
    (tester) async {
      final state = example();
      await showScreen(
        tester,
        state.copyWith(
          lanes: {
            'idle': state.lanes['idle']!,
            'registered': Lane(
              id: 'registered',
              title: 'Renamed temporary session',
              directory: '/workspace/backend',
              projectId: 'p',
              updatedAt: DateTime.now().toUtc(),
            ),
            for (final prefix in temporarySessionTitlePrefixes)
              prefix: Lane(
                id: prefix,
                title: '$prefix-123',
                directory: '/workspace/backend',
                projectId: 'p',
                updatedAt: DateTime.now().toUtc(),
              ),
          },
        ),
      );
      // Registering a title-independent ID must rebuild the visible list too.
      container
          .read(ephemeralSessionRegistryProvider(server.id))
          .register('registered');
      final repository = container.read(handoffRepositoryProvider.notifier);
      final data = await container.read(handoffRepositoryProvider.future);
      await repository.settings(data.settings.copyWith(hideTransferred: false));
      await tester.pumpAndSettle();
      expect(find.text('Lane rảnh'), findsOneWidget);
      expect(find.text('Renamed temporary session'), findsNothing);
      for (final prefix in temporarySessionTitlePrefixes) {
        expect(find.text('$prefix-123'), findsNothing);
      }
      expect(find.byType(ListTile), findsOneWidget);
    },
  );

  testWidgets(
    'transferred lanes default hidden, then fade and sort below active lanes',
    (tester) async {
      await showScreen(tester, example());
      final repository = container.read(handoffRepositoryProvider.notifier);
      await repository.link(
        LaneLink(
          serverId: server.id,
          oldId: 'permission',
          newId: 'idle',
          oldTitle: 'Cần duyệt',
          newTitle: 'Lane rảnh',
          directory: '/workspace/backend',
          messageId: 'm',
          summary: 'summary',
          reason: 'budget',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('lane-permission')), findsNothing);
      final settings = (await container.read(handoffRepositoryProvider.future))
          .settings;
      await repository.settings(settings.copyWith(hideTransferred: false));
      await tester.pumpAndSettle();
      final moved = find.byKey(const ValueKey('lane-permission'));
      await tester.ensureVisible(moved);
      expect(find.text('Đã chuyển ›'), findsOneWidget);
      expect(
        tester
            .widget<Opacity>(
              find.ancestor(of: moved, matching: find.byType(Opacity)).first,
            )
            .opacity,
        .5,
      );
      expect(
        tester.getTopLeft(moved).dy,
        greaterThan(
          tester.getTopLeft(find.byKey(const ValueKey('lane-idle'))).dy,
        ),
      );
    },
  );

  testWidgets('shows the minimum-version update card with the operation log', (
    tester,
  ) async {
    await showScreen(
      tester,
      example(),
      version: '1.18.9',
      operationLog: 'Fetching opencode update',
    );
    expect(find.text('opencode 1.18.9 cũ, cần ≥ 1.19.0'), findsOneWidget);
    expect(find.text('Cập nhật'), findsOneWidget);
    expect(find.text('Log thao tác'), findsOneWidget);
    await tester.tap(find.text('Log thao tác'));
    await tester.pumpAndSettle();
    expect(find.text('Fetching opencode update'), findsOneWidget);
  });

  testWidgets('empty state and pull-to-refresh work without any lane', (
    tester,
  ) async {
    await showScreen(tester, LaneState(projects: projects));
    expect(find.text('Chưa có lane nào'), findsOneWidget);
    await tester.drag(
      find.byKey(const ValueKey('lane-list')),
      const Offset(0, 350),
    );
    await tester.pumpAndSettle();
    expect(lanes.refreshCalls, 1);
  });

  testWidgets(
    'reconnect banner clears on recovery and snapshot errors can retry',
    (tester) async {
      await showScreen(tester, example().copyWith(reconnecting: true));
      expect(find.text('Đang kết nối lại luồng cập nhật…'), findsOneWidget);
      lanes.emit(
        example().copyWith(
          error: 'Không tải được danh sách lane. Kéo xuống để thử lại.',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Đang kết nối lại luồng cập nhật…'), findsNothing);
      await tester.tap(find.text('Thử lại'));
      await tester.pumpAndSettle();
      expect(lanes.refreshCalls, 1);
    },
  );

  testWidgets('tapping a lane opens its chat route and title', (tester) async {
    await showScreen(tester, example());
    await tester.tap(find.byKey(const ValueKey('lane-question')));
    await tester.pumpAndSettle();
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/servers/${server.id}/lanes/question',
    );
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.text('Cần trả lời'), findsOneWidget);
    expect(find.byKey(const ValueKey('lane-list')), findsNothing);
    await tester.tap(find.byTooltip('Về danh sách lane'));
    await tester.pumpAndSettle();
    final uri = container
        .read(routerProvider)
        .routeInformationProvider
        .value
        .uri;
    expect(uri.path, '/chat');
    expect(uri.queryParameters['serverId'], server.id);
    expect(find.byType(ChatScreen), findsNothing);
  });

  testWidgets(
    'iPad app shell keeps the global session list and selected chat side by side',
    (tester) async {
      await showScreen(tester, example(), size: const Size(900, 1000));
      expect(find.byKey(const ValueKey('ipad-sidebar')), findsOneWidget);
      expect(find.byKey(const ValueKey('ipad-chat-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('ipad-tabs')), findsOneWidget);
      expect(
        find.text('Chọn một session ở cột trái để trò chuyện.'),
        findsOneWidget,
      );
      final location = container
          .read(routerProvider)
          .routeInformationProvider
          .value
          .uri;
      await tester.tap(
        find.byKey(ValueKey('session-row-${server.id}/question')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ipad-sidebar')), findsOneWidget);
      expect(find.byKey(const ValueKey('ipad-chat-pane')), findsOneWidget);
      expect(find.text('Cần trả lời'), findsWidgets);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri,
        location,
      );
    },
  );

  for (final title in [' New lane ', '']) {
    testWidgets(
      'creates a lane in the selected project with optional title "$title"',
      (tester) async {
        await showScreen(tester, LaneState(projects: projects));
        await tester.tap(find.widgetWithText(FloatingActionButton, 'Lane mới'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('new-lane-project')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('web').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('new-lane-title')),
          title,
        );
        await tester.tap(find.text('Tạo lane'));
        await tester.pumpAndSettle();
        expect(lanes.creations, [
          (
            directory: '/workspace/web',
            title: title.trim().isEmpty ? null : title.trim(),
          ),
        ]);
        expect(find.byType(AlertDialog), findsNothing);
        expect(
          find.text(title.trim().isEmpty ? 'Default title' : title.trim()),
          findsOneWidget,
        );
      },
    );
  }

  testWidgets('create failure allows retry without losing the title', (
    tester,
  ) async {
    await showScreen(tester, LaneState(projects: projects));
    lanes.failCreate = true;
    await tester.tap(find.widgetWithText(FloatingActionButton, 'Lane mới'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('new-lane-title')),
      'Retry title',
    );
    await tester.tap(find.text('Tạo lane'));
    await tester.pumpAndSettle();
    expect(find.text('Không tạo được lane. Vui lòng thử lại.'), findsOneWidget);
    lanes.failCreate = false;
    await tester.tap(find.text('Tạo lane'));
    await tester.pumpAndSettle();
    expect(find.text('Retry title'), findsOneWidget);
  });

  test('relative times handle future timestamps and minutes/hours/days', () {
    final now = DateTime.utc(2026, 12, 4, 12);
    expect(
      relativeUpdatedAt(now.add(const Duration(seconds: 5)), now),
      'Vừa xong',
    );
    expect(
      relativeUpdatedAt(now.subtract(const Duration(minutes: 5)), now),
      '5 phút trước',
    );
    expect(
      relativeUpdatedAt(now.subtract(const Duration(hours: 2)), now),
      '2 giờ trước',
    );
    expect(
      relativeUpdatedAt(now.subtract(const Duration(days: 3)), now),
      '3 ngày trước',
    );
  });
}
