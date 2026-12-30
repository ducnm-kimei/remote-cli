import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart' show CupertinoButton, CupertinoIcons;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_logo.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/backend_lanes.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/lanes/session_cli_picker.dart';
import 'package:remote_cli/features/servers/connection_screen.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/sheet_test_support.dart';
import '../../support/widget_helpers.dart' show selectSessionOption;

void main() {
  setUpAll(loadSheetTestFonts);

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

  Future<ProviderContainer> setup(
    WidgetTester tester, {
    bool selecting = false,
    bool withAccounts = false,
    bool singleAccounts = false,
    bool withCodex = false,
    String? laneError,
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
                      AgentBackendId.codex: AgentBackendState(
                        availability: AgentAvailability.missing,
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
    // Keep relative labels in the current minute. Only completed replies sort.
    final fixtureNow = DateTime.now().toUtc();
    Lane lane(AgentBackendId backend, String title, int minute) => Lane(
      id: 'shared-id',
      backend: backend,
      title: title,
      directory: '/workspace/demo',
      projectId: '',
      updatedAt: fixtureNow.subtract(Duration(seconds: 30 - minute)),
      lastAssistantResponse: AssistantResponse(
        id: '${backend.name}-answer',
        at: fixtureNow.subtract(Duration(seconds: 30 - minute)),
      ),
    );
    final oc = lane(
      AgentBackendId.opencode,
      'Sửa API',
      10,
    ).copyWith(status: LaneStatus.busy);
    final cc = lane(AgentBackendId.claude, 'Rà soát đăng nhập', 20).copyWith(
      accountId: withAccounts ? 'a' : null,
      accountLabel: withAccounts ? 'claude3' : null,
      terminalActive: withAccounts,
    );
    final agy = lane(AgentBackendId.antigravity, 'Dựng giao diện', 30);
    final container = ProviderContainer(
      overrides: [
        if (withCodex)
          sessionReadyBackendsProvider(
            'one',
          ).overrideWithValue({AgentBackendId.opencode, AgentBackendId.codex}),
        if (withAccounts || singleAccounts) ...[
          for (final id in ['one', 'two']) ...[
            claudeAccountInfoProvider(id).overrideWith(
              (ref) async =>
                  ref.watch(claudeAccountsProvider(id)) ??
                  const <BridgeAccount>[],
            ),
            sessionReadyBackendsProvider(id).overrideWithValue({
              AgentBackendId.opencode,
              AgentBackendId.claude,
            }),
            laneClientProvider(id).overrideWithValue(manager.clients[id]),
          ],
          claudeAccountsProvider('two').overrideWithValue([
            BridgeAccount.fromJson({
              'id': 'default-b',
              'label': 'Server B default',
              'configDir': '/server-b/.claude',
              'loggedIn': true,
            }),
          ]),
          claudeAccountsProvider('one').overrideWithValue([
            BridgeAccount.fromJson({
              'id': 'a',
              'label': withAccounts ? 'claude3' : '.claude',
              'configDir': '/fixture/.claude-acc3',
              'loggedIn': true,
            }),
            if (withAccounts)
              BridgeAccount.fromJson({
                'id': 'b',
                'label': 'claude2',
                'configDir': '/fixture/.claude-acc2',
                'loggedIn': true,
              }),
          ]),
        ],
        staleLaneClockProvider.overrideWithValue(
          () => DateTime.utc(2026, 12, 5, 12),
        ),
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('one').overrideWith(
          () => FakeLanesController(
            'one',
            LaneState(
              projects: [
                if (withAccounts || singleAccounts || withCodex)
                  OpencodeProject(id: 'fixture', worktree: '/workspace/demo'),
              ],
              lanes: {oc.id: oc},
              error: laneError,
            ),
          ),
        ),
        lanesControllerProvider('two').overrideWith(
          () => FakeLanesController(
            'two',
            LaneState(
              projects: [
                if (withAccounts || singleAccounts)
                  OpencodeProject(
                    id: 'fixture-b',
                    worktree: '/workspace/server-b',
                  ),
              ],
            ),
          ),
        ),
        additionalBackendLanesProvider('one').overrideWithValue({
          AgentBackendId.claude: LaneState(lanes: {cc.id: cc}),
          if (withCodex)
            AgentBackendId.codex: LaneState(
              lanes: {
                'shared-id': lane(AgentBackendId.codex, 'Codex fixture', 15),
              },
            ),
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

  testWidgets('a broken OpenCode stream is named and hidden from other CLIs', (
    tester,
  ) async {
    final container = await setup(
      tester,
      laneError: 'OpenCode: luồng sự kiện bị gián đoạn. Đang thử lại…',
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: GlobalLanesScreen()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('Mac mini: OpenCode · Đang nối lại…'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('cli-filter-claude')));
    await tester.pump();
    expect(find.byKey(const ValueKey('chat-status-line')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('cli-filter-opencode')));
    await tester.pump();
    expect(find.byKey(const ValueKey('chat-status-line')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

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
      for (final backend in ['claude', 'codex']) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey('select-cli-$backend')),
            matching: find.text('Chưa cài'),
          ),
          findsOneWidget,
        );
      }
      expect(find.textContaining('1.19.6'), findsOneWidget);
      expect(find.byType(CliLogo), findsNWidgets(4));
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
    'merged sessions sort by completed response across servers, keep distinct IDs, show three logos and filter',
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

  testWidgets('new session offers all four CLIs for setup', (tester) async {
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
    await selectSessionOption(tester, 'new-session');
    await tester.pumpAndSettle();
    final sheet = find.byKey(const ValueKey('new-session-capture'));
    expect(
      find.descendant(of: sheet, matching: find.byType(CliLogo)),
      findsNWidgets(4),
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

  testWidgets(
    'Codex appears in the list and can be selected for a new session',
    (tester) async {
      final container = await setup(tester, withCodex: true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const SheetTestApp(
            home: GlobalLanesScreen(initialServerId: 'one'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('session-row-one/codex:shared-id'));
      expect(row, findsOneWidget);
      expect(
        tester
            .widget<CliLogo>(
              find.descendant(of: row, matching: find.byType(CliLogo)),
            )
            .backend,
        AgentBackendId.codex,
      );
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      final picker = find.byKey(const ValueKey('session-cli-codex'));
      await tester.ensureVisible(picker);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: picker, matching: find.byIcon(Icons.check)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('first-session-message')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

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

  testWidgets(
    'Claude account labels and terminal activity are visible without account filter row',
    (tester) async {
      final container = await setup(tester, withAccounts: true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const SheetTestApp(home: GlobalLanesScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('claude-account-filters')),
        findsNothing,
      );
      expect(find.text('Rà soát đăng nhập'), findsOneWidget);
      expect(find.text('Đang chạy ở terminal'), findsOneWidget);
      expect(find.text('claude3'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('filter-two')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('claude-account-filters')),
        findsNothing,
      );
      expect(find.textContaining('claude3'), findsNothing);
      expect(find.textContaining('claude2'), findsNothing);
    },
  );

  testWidgets(
    'one account has no account filter and is visible in the new session picker',
    (tester) async {
      final container = await setup(tester, singleAccounts: true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const SheetTestApp(
            home: GlobalLanesScreen(initialServerId: 'one'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('claude-account-filters')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('filter-all')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('claude-account-filters')),
        findsNothing,
      );
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('session-cli-claude')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('PROJECT'),
        180,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('new-session-scroll')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(find.text('TÀI KHOẢN CLAUDE'), findsOneWidget);
      expect(find.text('Server B default'), findsNothing);
    },
  );

  testWidgets(
    'new Claude session selects the last account on that server and hides other servers accounts',
    (tester) async {
      final container = await setup(tester, withAccounts: true);
      await container.read(recentClaudeAccountProvider.future);
      await container
          .read(recentClaudeAccountProvider.notifier)
          .remember('one', 'b');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const SheetTestApp(
            home: GlobalLanesScreen(initialServerId: 'one'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('session-cli-claude')));
      await tester.pumpAndSettle();
      expect(container.read(claudeAccountsProvider('one')), hasLength(2));
      final sheet = find.byKey(const ValueKey('new-session-capture'));
      Finder sheetText(String text) =>
          find.descendant(of: sheet, matching: find.text(text));
      final scroll = find
          .descendant(
            of: find.byKey(const ValueKey('new-session-scroll')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        sheetText('claude2'),
        180,
        scrollable: scroll,
      );
      expect(sheetText('TÀI KHOẢN CLAUDE'), findsOneWidget);
      expect(sheetText('Server B default'), findsNothing);
      final chosen = find
          .ancestor(
            of: sheetText('claude2'),
            matching: find.byType(CupertinoButton),
          )
          .first;
      expect(
        find.descendant(
          of: chosen,
          matching: find.byIcon(CupertinoIcons.check_mark),
        ),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        sheetText('Linux'),
        -180,
        scrollable: scroll,
      );
      await tester.tap(sheetText('Linux'));
      await tester.pumpAndSettle();
      expect(sheetText('TÀI KHOẢN CLAUDE'), findsOneWidget);
      expect(sheetText('claude2'), findsNothing);
      expect(sheetText('claude3'), findsNothing);
    },
  );
}
