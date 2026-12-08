import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/ui/shell/session_selection.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/sheet_test_support.dart';

void main() {
  final now = DateTime.utc(2026, 12, 6, 12);
  late ProviderContainer container;
  late FakeChatClient client;

  Lane lane(
    String id, {
    SessionOrigin? origin = SessionOrigin.background,
    AgentSessionState? state = AgentSessionState.finished,
    int days = 0,
    AgentBackendId backend = AgentBackendId.claude,
  }) => Lane(
    id: backend == AgentBackendId.opencode ? id : '${backend.name}:$id',
    backend: backend,
    title: id,
    directory: '/fixture',
    projectId: 'p',
    updatedAt: now.subtract(Duration(days: days)),
    origin: origin,
    sessionState: state,
  );

  Future<void> setup(WidgetTester tester, {bool split = false}) async {
    usePhoneViewport(tester);
    tester.view.physicalSize = Size(split ? 1000 : 430, 1400);
    client = FakeChatClient();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    })..clients['server'] = client;
    final lanes = [
      lane('background-done', days: 2),
      lane('background-stopped', state: AgentSessionState.stopped, days: 2),
      lane('terminal-old', origin: SessionOrigin.terminal, days: 8),
      lane(
        'agy-old',
        origin: SessionOrigin.terminal,
        days: 9,
        backend: AgentBackendId.antigravity,
      ),
      lane('background-running', state: AgentSessionState.running),
      lane('background-waiting', state: AgentSessionState.waiting),
      lane('terminal-new', origin: SessionOrigin.terminal),
      lane('desktop-new', origin: SessionOrigin.desktop),
      lane('app-new', origin: SessionOrigin.app),
      lane('old-daemon', origin: null, state: null, days: 30),
      lane('oc-old', backend: AgentBackendId.opencode, days: 30),
    ];
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        laneClientProvider('server').overrideWithValue(client),
        staleLaneClockProvider.overrideWithValue(() => now),
        lanesControllerProvider('server').overrideWith(
          () => FakeLanesController(
            'server',
            LaneState(
              projects: [OpencodeProject(id: 'p', worktree: '/fixture')],
              lanes: {for (final lane in lanes) lane.key: lane},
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
        child: const SheetTestApp(
          home: GlobalLanesScreen(initialServerId: 'server'),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder row(
    String id, {
    AgentBackendId backend = AgentBackendId.claude,
  }) => find.byKey(
    ValueKey(
      'session-row-server/${backend == AgentBackendId.opencode ? '' : '${backend.name}:'}$id',
    ),
  );

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('archived list keeps older archives and reveals search matches', (
    tester,
  ) async {
    await setup(tester);
    Lane archived(String id, Duration ago) => Lane(
      id: id,
      title: id,
      directory: '/fixture',
      projectId: 'p',
      updatedAt: now.subtract(const Duration(days: 2)),
      archivedAt: now.subtract(ago),
    );
    final controller = container.read(
      lanesControllerProvider('server').notifier,
    ) as FakeLanesController;
    controller.state = controller.state.copyWith(
      lanes: {
        for (final lane in [
          archived('ses_recent', const Duration(minutes: 59)),
          archived('ses_edge', const Duration(hours: 1)),
          archived('ses_old', const Duration(minutes: 61)),
        ])
          lane.key: lane,
      },
    );
    await tester.pumpAndSettle();
    expect(find.text('Đã lưu trữ (3)'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('archived-sessions')));
    await tester.pumpAndSettle();
    expect(find.text('ses_recent'), findsOneWidget);
    expect(find.text('ses_edge'), findsOneWidget);
    expect(find.text('ses_old'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('archived-sessions')));
    await tester.enterText(
      find.byKey(const ValueKey('session-search')),
      'ses_old',
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('session-row-server/ses_old')),
      findsOneWidget,
    );
  });

  testWidgets(
    'default folds completed and old sessions, keeps live and old-daemon/opencode rows, counts correctly',
    (tester) async {
      await setup(tester);
      expect(find.text('Đã xong · 4'), findsOneWidget);
      for (final id in [
        'background-done',
        'background-stopped',
        'terminal-old',
      ]) {
        expect(row(id), findsNothing);
      }
      for (final id in [
        'background-running',
        'background-waiting',
        'terminal-new',
        'desktop-new',
        'app-new',
        'old-daemon',
      ]) {
        expect(row(id), findsOneWidget);
      }
      expect(row('oc-old', backend: AgentBackendId.opencode), findsOneWidget);
      expect(
        find.text('● Đã kết nối · 7 session · 1 đang chạy · 1 chờ bạn'),
        findsOneWidget,
      );
      await tap(tester, find.byKey(const ValueKey('completed-sessions')));
      expect(row('background-done'), findsOneWidget);
      expect(find.text('Chạy nền'), findsWidgets);
      expect(find.text('Đã dừng'), findsWidgets);
      await tap(tester, find.byKey(const ValueKey('cli-filter-claude')));
      expect(find.text('Đã xong · 3'), findsOneWidget);
      expect(row('agy-old', backend: AgentBackendId.antigravity), findsNothing);
      await tap(tester, find.byKey(const ValueKey('cli-filter-opencode')));
      expect(find.byKey(const ValueKey('completed-sessions')), findsNothing);
      expect(row('oc-old', backend: AgentBackendId.opencode), findsOneWidget);
    },
  );

  testWidgets(
    'search reveals folded matches, pin restores main list, archive stays local',
    (tester) async {
      await setup(tester);
      final search = find.byKey(const ValueKey('session-search'));
      await tester.enterText(search, 'background-done');
      await tester.pumpAndSettle();
      expect(find.text('Đã xong · 1'), findsOneWidget);
      expect(row('background-done'), findsOneWidget);
      await tester.ensureVisible(row('background-done'));
      await tester.longPress(row('background-done'));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Ghim lên đầu'));
      expect(find.byKey(const ValueKey('completed-sessions')), findsNothing);
      expect(row('background-done'), findsOneWidget);
      expect(
        container.read(sessionPreferencesProvider).requireValue.flags((
          serverId: 'server',
          sessionId: 'claude:background-done',
        )).pinned,
        isTrue,
      );
      await tester.longPress(row('background-done'));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Lưu trữ'));
      expect(row('background-done'), findsOneWidget);
      await tap(tester, find.byKey(const ValueKey('archived-sessions')));
      expect(row('background-done'), findsOneWidget);
      expect(client.updates, isEmpty);
      expect(client.deletions, isEmpty);
    },
  );

  testWidgets(
    'official live idle, waiting and finished have separate labels and counts',
    (tester) async {
      await setup(tester);
      final controller = container.read(
        lanesControllerProvider('server').notifier,
      ) as FakeLanesController;
      final original = container.read(lanesControllerProvider('server'));
      final rows = [
        lane(
          'terminal-live',
          origin: SessionOrigin.terminal,
          state: AgentSessionState.running,
        ).copyWith(liveOnTerminal: true),
        lane(
          'terminal-resting',
          origin: SessionOrigin.terminal,
          state: AgentSessionState.idle,
        ).copyWith(liveOnTerminal: true),
        lane(
          'waiting',
          origin: SessionOrigin.terminal,
          state: AgentSessionState.waiting,
        ).copyWith(liveOnTerminal: false, waitingFor: 'Duyệt tác vụ'),
        lane(
          'finished',
          origin: SessionOrigin.terminal,
        ).copyWith(liveOnTerminal: false),
        lane(
          'stopped',
          origin: SessionOrigin.terminal,
          state: AgentSessionState.stopped,
        ).copyWith(liveOnTerminal: false),
        lane(
          'idle',
          origin: SessionOrigin.terminal,
          state: AgentSessionState.idle,
        ).copyWith(liveOnTerminal: false),
      ];
      controller.emit(
        original.copyWith(lanes: {for (final lane in rows) lane.key: lane}),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('● Đã kết nối · 6 session · 1 đang chạy · 1 chờ bạn'),
        findsOneWidget,
      );
      expect(find.text('Đang chạy ở terminal'), findsOneWidget);
      expect(find.text('Đang chạy ở terminal · Đang nghỉ'), findsOneWidget);
      expect(find.text('Chờ bạn: Duyệt tác vụ'), findsOneWidget);
      expect(find.text('Đã hoàn tất'), findsOneWidget);
      expect(find.text('Đang nghỉ'), findsOneWidget);
      expect(find.text('Đã dừng'), findsWidgets);
    },
  );

  testWidgets(
    'opening a completed session uses normal selection and persists recent interaction',
    (tester) async {
      await setup(tester, split: true);
      await tap(tester, find.byKey(const ValueKey('completed-sessions')));
      await tap(tester, row('background-done'));
      expect(container.read(selectedSessionProvider), (
        serverId: 'server',
        sessionId: 'claude:background-done',
      ));
      expect(
        container.read(sessionPreferencesProvider).requireValue.flags((
          serverId: 'server',
          sessionId: 'claude:background-done',
        )).lastInteractedAt,
        now,
      );
      expect(find.text('Đã xong · 3'), findsOneWidget);
      await tap(tester, find.byKey(const ValueKey('completed-sessions')));
      expect(row('background-done'), findsOneWidget);
      expect(row('background-stopped'), findsNothing);
    },
  );
}
