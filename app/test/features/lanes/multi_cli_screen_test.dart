import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_logo.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/backend_lanes.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/connection_screen.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/sheet_test_support.dart';

void main() {
  setUpAll(loadSheetTestFonts);

  Future<void> loadLogos(WidgetTester tester) async {
    final context = tester.element(
      find.byKey(const ValueKey('sheet-test-capture')),
    );
    await tester.runAsync(() async {
      for (final id in AgentBackendId.values) {
        await precacheImage(AssetImage(id.asset), context);
      }
    });
    await tester.pumpAndSettle();
  }

  Future<ProviderContainer> setup(
    WidgetTester tester, {
    bool selecting = false,
  }) async {
    usePhoneViewport(tester);
    tester.view.physicalSize = const Size(430, 1100);
    final profiles = [
      testServer(id: 'one', name: 'Mac mini').withBackends(
        selecting ? {AgentBackendId.opencode} : AgentBackendId.values.toSet(),
      ),
      testServer(
        id: 'two',
        name: 'Linux',
      ).withBackends(AgentBackendId.values.toSet()),
    ];
    final manager =
        FakeConnectionManager({
            'one': selecting
                ? const ServerConnection(
                    status: ConnectionStatus.locatingOpencode,
                    cliSetup: CliSetupPhase.choosing,
                    backends: {
                      AgentBackendId.opencode: AgentBackendState(
                        availability: AgentAvailability.installed,
                        binary: '/remote/bin/opencode',
                        version: '1.19.6',
                      ),
                      AgentBackendId.claude: AgentBackendState(
                        availability: AgentAvailability.missing,
                      ),
                      AgentBackendId.antigravity: AgentBackendState(
                        availability: AgentAvailability.installed,
                        binary: '/remote/bin/agy',
                        version: '1.0.0',
                      ),
                    },
                  )
                : const ServerConnection(
                    status: ConnectionStatus.ready,
                    enabledBackends: {
                      AgentBackendId.opencode,
                      AgentBackendId.claude,
                      AgentBackendId.antigravity,
                    },
                    backends: {
                      AgentBackendId.opencode: AgentBackendState(
                        availability: AgentAvailability.ready,
                      ),
                      AgentBackendId.claude: AgentBackendState(
                        availability: AgentAvailability.installed,
                        binary: '/remote/bin/claude',
                      ),
                    },
                  ),
            'two': const ServerConnection(status: ConnectionStatus.ready),
          })
          ..clients['one'] = FakeChatClient()
          ..clients['two'] = FakeChatClient();
    // Keep the golden's relative labels in the current minute, with stable order.
    final fixtureNow = DateTime.now().toUtc();
    Lane lane(AgentBackendId backend, String title, int minute) => Lane(
      id: 'shared-id',
      backend: backend,
      title: title,
      directory: '/workspace/demo',
      projectId: '',
      updatedAt: fixtureNow.subtract(Duration(seconds: 30 - minute)),
    );
    final oc = lane(
      AgentBackendId.opencode,
      'Sửa API',
      10,
    ).copyWith(status: LaneStatus.busy);
    final cc = lane(AgentBackendId.claude, 'Rà soát đăng nhập', 20);
    final agy = lane(AgentBackendId.antigravity, 'Dựng giao diện', 30);
    final container = ProviderContainer(
      overrides: [
        staleLaneClockProvider.overrideWithValue(
          () => DateTime.utc(2026, 12, 5, 12),
        ),
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('one').overrideWith(
          () => FakeLanesController('one', LaneState(lanes: {oc.id: oc})),
        ),
        lanesControllerProvider('two')
            .overrideWith(() => FakeLanesController('two', LaneState())),
        additionalBackendLanesProvider('one').overrideWithValue({
          AgentBackendId.claude: LaneState(lanes: {cc.id: cc}),
        }),
        additionalBackendLanesProvider('two').overrideWithValue({
          AgentBackendId.antigravity: LaneState(lanes: {agy.id: agy}),
        }),
      ],
    );
    addTearDown(container.dispose);
    for (final profile in profiles) {
      await container
          .read(serverRepositoryProvider.notifier)
          .save(profile, secret: testPasswordSecret);
    }
    return container;
  }

  testWidgets(
    'CLI selection shows detection, multi-select and installer consent',
    (tester) async {
      final container = await setup(tester, selecting: true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const SheetTestApp(
            home: ConnectionScreen(serverId: 'one', autoLeaveOnReady: false),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Chọn CLI'), findsOneWidget);
      expect(find.text('Chưa cài'), findsOneWidget);
      expect(find.textContaining('1.19.6'), findsOneWidget);
      expect(find.byType(CliLogo), findsNWidgets(3));
      await loadLogos(tester);
      await tester.tap(find.byKey(const ValueKey('select-cli-claude')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CheckboxListTile>(
              find.byKey(const ValueKey('select-cli-claude')),
            )
            .value,
        isTrue,
      );
      await expectLater(
        find.byKey(const ValueKey('sheet-test-capture')),
        matchesGoldenFile('goldens/cli_selection.png'),
      );
    },
  );

  testWidgets(
    'merged sessions sort by recency across servers, keep distinct IDs, show three logos and filter',
    (tester) async {
      final container = await setup(tester);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const SheetTestApp(home: GlobalLanesScreen()),
        ),
      );
      await tester.pumpAndSettle();
      final rows = [
        find.byKey(const ValueKey('session-row-two/antigravity:shared-id')),
        find.byKey(const ValueKey('session-row-one/claude:shared-id')),
        find.byKey(const ValueKey('session-row-one/shared-id')),
      ];
      await loadLogos(tester);
      expect(
        container.read(allBackendLanesProvider('one')).lanes,
        hasLength(2),
      );
      for (var i = 0; i < rows.length - 1; i++) {
        expect(
          tester.getTopLeft(rows[i]).dy,
          lessThan(tester.getTopLeft(rows[i + 1]).dy),
        );
      }
      for (var i = 0; i < rows.length; i++) {
        final logo = tester.widget<CliLogo>(
          find.descendant(of: rows[i], matching: find.byType(CliLogo)),
        );
        expect(
          logo.backend,
          [
            AgentBackendId.antigravity,
            AgentBackendId.claude,
            AgentBackendId.opencode,
          ][i],
        );
      }
      await expectLater(
        find.byKey(const ValueKey('sheet-test-capture')),
        matchesGoldenFile('goldens/multi_cli_sessions.png'),
      );
      await tester.tap(find.byKey(const ValueKey('cli-filter-claude')));
      await tester.pumpAndSettle();
      expect(find.text('Rà soát đăng nhập'), findsOneWidget);
      expect(find.text('Sửa API'), findsNothing);
      expect(find.text('Dựng giao diện'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('filter-two')));
      await tester.pumpAndSettle();
      expect(find.text('Rà soát đăng nhập'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('cli-filter-all')));
      await tester.pumpAndSettle();
      expect(find.text('Dựng giao diện'), findsOneWidget);
    },
  );

  testWidgets('new session offers all three CLI with their status', (
    tester,
  ) async {
    final container = await setup(tester);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const SheetTestApp(
          home: GlobalLanesScreen(initialServerId: 'one'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('new-session')));
    await tester.pumpAndSettle();
    final sheet = find.byKey(const ValueKey('new-session-capture'));
    expect(
      find.descendant(of: sheet, matching: find.byType(CliLogo)),
      findsNWidgets(3),
    );
    expect(
      find.descendant(of: sheet, matching: find.text('opencode')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sheet, matching: find.text('Claude Code')),
      findsOneWidget,
    );
  });

  testWidgets('notification banner uses the CLI logo from its payload', (
    tester,
  ) async {
    const target = NotificationPayload(
      serverId: 'one',
      sessionId: 'same',
      backend: AgentBackendId.claude,
    );
    expect(
      NotificationPayload.decode(target.encode())!.backend,
      AgentBackendId.claude,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NotificationBanner(
            notice: const InAppNotice(title: 'Agent cần bạn', target: target),
            onTap: () {},
            onDismiss: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<CliLogo>(find.byType(CliLogo)).backend,
      AgentBackendId.claude,
    );
  });
}
