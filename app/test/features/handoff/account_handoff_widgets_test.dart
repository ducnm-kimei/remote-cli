import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/core/agents/agent_backend.dart'
    show AgentAvailability, AgentBackendState;
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/handoff/account_handoff_controller.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/handoff/account_handoff_widgets.dart';
import 'package:remote_cli/features/handoff/handoff_transcript.dart';
import 'package:remote_cli/features/handoff/handoff_widgets.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/connection_screen.dart';
import 'package:remote_cli/ui/widgets/grouped_row.dart';
import 'package:remote_cli/ui/widgets/grouped_section.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import 'fake_account_handoff.dart';

const accountChatKey = (serverId: 'server', sessionId: 'claude:source');

class AccountHandoffSnapshotFixture extends AccountHandoffController {
  AccountHandoffSnapshotFixture(this.snapshot, this.wire)
    : super(accountChatKey);
  final AccountHandoffSnapshot snapshot;
  final AccountHandoffWire wire;
  final retriedGroups = <AgentBackendId>[];
  AccountHandoffSnapshot? refreshedSnapshot;
  @override
  AccountHandoffSnapshot build() => snapshot;
  @override
  AccountHandoffWire get bridge => wire;
  @override
  Future<void> refresh() async {}
  @override
  Future<void> refreshGroup(AgentBackendId backend) async {
    retriedGroups.add(backend);
    if (refreshedSnapshot case final refreshed?) state = refreshed;
  }
}

class AccountHandoffChatFixture extends ChatController {
  AccountHandoffChatFixture({
    this.waiting = false,
    this.busy = false,
    this.connected = true,
  }) : super(accountChatKey);
  final bool waiting, busy, connected;
  @override
  ChatState build() => ChatState(
    sessionId: key.sessionId,
    connected: connected,
    status: busy ? 'busy' : 'idle',
    requests: waiting
        ? [
            PermissionRequest(
              id: 'p',
              sessionId: key.sessionId,
              permission: 'bash',
            ),
          ]
        : [],
  );
}

void main() {
  late AccountHandoffWire wire;
  final reset = DateTime.now().toUtc().add(const Duration(hours: 2));
  setUp(() {
    wire = AccountHandoffWire();
  });
  tearDown(() async {
    await wire.bus.close();
    await wire.close();
  });

  AccountHandoffSnapshot snapshot({bool blocked = false}) {
    final accounts = [
      for (final row in wire.accountsFixture)
        BridgeAccount.fromJson({
          ...row,
          if (row['id'] == 'claude1' || blocked)
            'limit': {'blocked': true, 'until': reset.toIso8601String()},
        }),
      BridgeAccount.fromJson({
        'id': 'missing',
        'label': 'Chưa đăng nhập',
        'configDir': '/fixture/missing',
        'loggedIn': false,
      }),
    ];
    return AccountHandoffSnapshot(
      source: BridgeSession.fromJson({
        ...wire.rows['source']!,
        'error': {'code': 'usage_limit', 'resetsAt': reset.toIso8601String()},
      }),
      accounts: accounts,
      targets: handoffTargets(
        accounts: accounts,
        otherBackends: const [
          HandoffTarget(
            backend: AgentBackendId.opencode,
            label: 'opencode',
            model: accountHandoffModel,
          ),
        ],
        visited: {},
        sourceIdentity: 'claude:claude1',
        now: DateTime.now(),
      ),
    );
  }

  Future<ProviderContainer> show(
    WidgetTester tester,
    AccountHandoffSnapshot data, {
    bool waiting = false,
    bool busy = false,
    bool connected = true,
    double textScale = 1,
  }) async {
    final lane = Lane(
      id: 'claude:source',
      title: 'Task',
      directory: '/project',
      projectId: 'project',
      backend: AgentBackendId.claude,
      updatedAt: DateTime.now(),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(
          () => FakeConnectionManager({
            'server': const ServerConnection(
              status: ConnectionStatus.ready,
              enabledBackends: {AgentBackendId.claude},
              backends: {
                AgentBackendId.claude: AgentBackendState(
                  availability: AgentAvailability.installed,
                  binary: '/fixture/claude',
                ),
              },
            ),
          }),
        ),
        claudeAccountInfoProvider('server')
            .overrideWith((ref) async => data.accounts),
        laneClientProvider('server').overrideWithValue(
          accountHandoffClient(wire, AccountHandoffNativeClient(wire)),
        ),
        lanesControllerProvider('server').overrideWith(
          () =>
              FakeLanesController('server', LaneState(lanes: {lane.id: lane})),
        ),
        accountHandoffProvider(accountChatKey)
            .overrideWith(() => AccountHandoffSnapshotFixture(data, wire)),
        chatControllerProvider(accountChatKey).overrideWith(
          () => AccountHandoffChatFixture(
            waiting: waiting,
            busy: busy,
            connected: connected,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: AccountHandoffChoices(chatKey: accountChatKey),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  testWidgets(
    'usage limit shows current account/local reset, target backend/model and provider notice',
    (tester) async {
      await show(tester, snapshot());
      expect(find.text('claude1'), findsOneWidget);
      expect(
        find.text('Hết limit · reset ${handoffTime(reset)}'),
        findsOneWidget,
      );
      expect(find.text('Chưa đăng nhập'), findsWidgets);
      expect(
        find.byKey(const ValueKey('handoff-target-claude:claude2')),
        findsOneWidget,
      );
      expect(find.byType(GroupedSection), findsNWidgets(3));
      expect(find.byKey(const ValueKey('handoff-model')), findsNothing);
      expect(find.textContaining('Ngữ cảnh code sẽ gửi sang'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('handoff-target-opencode:')));
      await tester.pumpAndSettle();
      expect(wire.creates, 0);
      expect(find.byKey(const ValueKey('handoff-model')), findsOneWidget);
      expect(find.textContaining('paid/recent-model'), findsOneWidget);
      expect(find.textContaining('Ngữ cảnh code sẽ gửi sang'), findsOneWidget);
      expect(find.textContaining('10.000 token'), findsWidgets);
      await tester.ensureVisible(find.byType(DropdownButton<HandoffDepth>));
      await tester.tap(find.byType(DropdownButton<HandoffDepth>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Gọn').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('5.000 token'), findsWidgets);
    },
  );
  testWidgets(
    'all Claude accounts blocked disables them and keeps another CLI plus wait reset',
    (tester) async {
      await show(tester, snapshot(blocked: true));
      expect(
        find.textContaining('Tất cả tài khoản Claude đã hết limit'),
        findsOneWidget,
      );
      final target = tester.widget<GroupedRow>(
        find.byKey(const ValueKey('handoff-target-claude:claude2')),
      );
      expect(target.onTap, isNull);
      expect(
        find.textContaining('limit đến ${handoffTime(reset)}'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<GroupedRow>(
              find.byKey(const ValueKey('handoff-target-opencode:')),
            )
            .onTap,
        isNotNull,
      );
      expect(find.text('Chờ reset rồi tự tiếp tục'), findsOneWidget);
    },
  );
  testWidgets(
    'usage limit ignores stale pending permission when selecting a destination',
    (tester) async {
      await show(tester, snapshot(), waiting: true);
      expect(
        find.text('Đang chờ quyền/câu hỏi. Hãy trả lời trước khi chuyển.'),
        findsNothing,
      );
      expect(
        tester
            .widget<GroupedRow>(
              find.byKey(const ValueKey('handoff-target-claude:claude2')),
            )
            .onTap,
        isNotNull,
      );
      expect(wire.creates, 0);
    },
  );
  testWidgets('non-limited pending permission keeps the transfer blocked', (
    tester,
  ) async {
    final data = snapshot().copyWith(
      source: BridgeSession.fromJson(wire.rows['source']!),
    );
    await show(tester, data, waiting: true);
    expect(
      find.text('Đang chờ quyền/câu hỏi. Hãy trả lời trước khi chuyển.'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<GroupedRow>(
            find.byKey(const ValueKey('handoff-target-claude:claude2')),
          )
          .onTap,
      isNull,
    );
  });
  testWidgets(
    'source limit keeps targets selectable through busy/loading/error and a lost chat stream',
    (tester) async {
      await show(
        tester,
        snapshot().copyWith(loading: true, error: 'Lỗi nguồn khác'),
        waiting: true,
        busy: true,
        connected: false,
      );
      final target = find.byKey(const ValueKey('handoff-target-opencode:'));
      expect(tester.widget<GroupedRow>(target).onTap, isNotNull);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('handoff-transfer')),
            )
            .onPressed,
        isNotNull,
      );
      expect(find.text('Dừng trước khi chuyển'), findsNothing);
    },
  );
  testWidgets(
    'failed CLI shows its retry while Claude and OpenCode remain selectable',
    (tester) async {
      final container = await show(
        tester,
        snapshot().copyWith(
          groupErrors: {
            AgentBackendId.antigravity: 'Không tải được Antigravity.',
          },
        ),
      );
      expect(find.text('Không tải được Antigravity.'), findsOneWidget);
      expect(
        tester
            .widget<GroupedRow>(
              find.byKey(const ValueKey('handoff-target-claude:claude2')),
            )
            .onTap,
        isNotNull,
      );
      expect(
        tester
            .widget<GroupedRow>(
              find.byKey(const ValueKey('handoff-target-opencode:')),
            )
            .onTap,
        isNotNull,
      );
      final retry = find.byKey(const ValueKey('handoff-retry-antigravity'));
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      final fixture = container.read(
        accountHandoffProvider(accountChatKey).notifier,
      ) as AccountHandoffSnapshotFixture;
      expect(fixture.retriedGroups, [AgentBackendId.antigravity]);
    },
  );
  test('hidden and logged-out accounts stay visible with reasons; busy account is usable', () {
    final accounts = [
      BridgeAccount.fromJson({...wire.accountsFixture[0], 'hidden': true}),
      BridgeAccount.fromJson({...wire.accountsFixture[1], 'loggedIn': false}),
      BridgeAccount.fromJson({
        ...wire.accountsFixture[1],
        'id': 'busy',
        'busy': true,
      }),
    ];
    final targets = handoffTargets(
      accounts: accounts,
      otherBackends: const [],
      visited: {},
      sourceIdentity: 'claude:source',
      now: DateTime.now(),
    );
    expect(targets, hasLength(3));
    expect(targets[0].disabledReason, contains('ẩn'));
    expect(targets[1].disabledReason, contains('đăng nhập'));
    expect(targets[2].enabled, isTrue);
  });
  for (final rootSession in [false, true]) {
    for (final hidden in [false, true]) {
      testWidgets(
        '${hidden ? 'restore' : 'login'} opens account management above the sheet and refreshes on return (rootSession=$rootSession)',
        (tester) async {
          final available = snapshot();
          final accounts = [
            for (final row in wire.accountsFixture)
              BridgeAccount.fromJson({
                ...row,
                if (row['id'] == 'claude2') ...{
                  'hidden': hidden,
                  'loggedIn': hidden,
                },
              }),
          ];
          final data = available.copyWith(
            accounts: accounts,
            targets: handoffTargets(
              accounts: accounts,
              otherBackends: available.targets
                  .where((target) => target.backend != AgentBackendId.claude)
                  .toList(),
              visited: {},
              sourceIdentity: 'claude:claude1',
              now: DateTime.now(),
            ),
          );
          final container = await show(tester, data);
          final root = GlobalKey<NavigatorState>();
          final router = GoRouter(
            navigatorKey: root,
            initialLocation: rootSession
                ? '/chat/session/server/claude%3Asource'
                : '/chat',
            routes: [
              StatefulShellRoute.indexedStack(
                builder: (_, _, shell) => shell,
                branches: [
                  StatefulShellBranch(
                    routes: [
                      GoRoute(
                        path: '/chat',
                        builder: (_, _) => const Scaffold(
                          body: HandoffChatPanel(chatKey: accountChatKey),
                        ),
                        routes: [
                          GoRoute(
                            path: 'session/:server/:session',
                            parentNavigatorKey: root,
                            builder: (_, _) => const Scaffold(
                              body: HandoffChatPanel(chatKey: accountChatKey),
                            ),
                          ),
                        ],
                      ),
                      GoRoute(
                        path: '/servers/:id',
                        builder: (_, state) => ConnectionScreen(
                          serverId: state.pathParameters['id']!,
                          autoLeaveOnReady:
                              state.uri.queryParameters['details'] != '1',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          );
          addTearDown(router.dispose);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp.router(routerConfig: router),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Chuyển').last);
          await tester.pumpAndSettle();
          final target = find.byKey(
            const ValueKey('handoff-target-claude:claude2'),
          );
          expect(tester.widget<GroupedRow>(target).onTap, isNull);
          final recovery = find.byKey(
            const ValueKey('handoff-recover-claude:claude2'),
          );
          await tester.ensureVisible(recovery);
          await tester.tap(recovery);
          await tester.pumpAndSettle();
          final management = find.byType(ConnectionScreen);
          expect(management, findsOneWidget);
          final screen = tester.widget<ConnectionScreen>(management);
          expect(screen.serverId, 'server');
          expect(screen.autoLeaveOnReady, isFalse);
          if (hidden) {
            final hiddenAccounts = find.byKey(
              const ValueKey('hidden-claude-accounts'),
            );
            await tester.ensureVisible(hiddenAccounts);
            await tester.tap(hiddenAccounts);
            await tester.pumpAndSettle();
            final restore = find.descendant(
              of: hiddenAccounts,
              matching: find.text('Khôi phục'),
            );
            await tester.ensureVisible(restore);
            expect(restore.hitTestable(), findsOneWidget);
          } else {
            final login = find.descendant(
              of: find.byKey(const ValueKey('claude-account-claude2')),
              matching: find.text('Đăng nhập'),
            );
            await tester.ensureVisible(login);
            expect(login.hitTestable(), findsOneWidget);
          }
          final fixture = container.read(
            accountHandoffProvider(accountChatKey).notifier,
          ) as AccountHandoffSnapshotFixture;
          fixture.refreshedSnapshot = available;
          Navigator.of(tester.element(management)).pop();
          await tester.pumpAndSettle();
          expect(find.byType(AccountHandoffChoices), findsOneWidget);
          expect(fixture.retriedGroups, [AgentBackendId.claude]);
          expect(tester.widget<GroupedRow>(target).onTap, isNotNull);
          expect(recovery, findsNothing);
          expect(wire.creates, 0);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
  testWidgets('chat limit is a compact banner that opens choices in a sheet', (
    tester,
  ) async {
    final container = await show(tester, snapshot());
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(body: HandoffChatPanel(chatKey: accountChatKey)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AccountHandoffChoices), findsNothing);
    expect(
      find.textContaining('Hết limit · reset ${handoffTime(reset)}'),
      findsOneWidget,
    );
    await tester.tap(find.text('Chuyển'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountHandoffChoices), findsOneWidget);
  });
  testWidgets(
    'iPhone small screen and large text can select a target and configure without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final container = await show(tester, snapshot(), textScale: 2);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(2)),
              child: child!,
            ),
            home: const Scaffold(
              body: HandoffChatPanel(chatKey: accountChatKey),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .getSize(find.byKey(const ValueKey('handoff-limit-banner')))
            .height,
        lessThan(100),
      );
      await tester.tap(find.text('Chuyển'));
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('handoff-target-opencode:'));
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('handoff-transfer')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(wire.creates, 0);
    },
  );
  testWidgets(
    'reset action posts once, displays scheduled time and can cancel',
    (tester) async {
      await show(tester, snapshot());
      final wait = find.text('Chờ reset rồi tự tiếp tục');
      await tester.ensureVisible(wait);
      await tester.tap(wait);
      await tester.pumpAndSettle();
      expect(wire.resumePosts, 1);
      expect(
        find.text('Sẽ tiếp tục lúc ${handoffTime(reset)}'),
        findsOneWidget,
      );
      final body = wire.bodies['/sessions/source/resume-at']!.single;
      expect(body['prompt'], resetContinuationPrompt);
      expect(DateTime.parse(body['at'] as String), reset);
      final cancel = find.text('Huỷ chờ reset');
      await tester.ensureVisible(cancel);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(find.text('Chờ reset rồi tự tiếp tục'), findsOneWidget);
      expect(wire.calls, contains('DELETE /sessions/source/resume-at'));
      expect(wire.resumePosts, 1);
    },
  );
  testWidgets(
    'new handoff message stays collapsed; acknowledgement starts open and Stop is immediate',
    (tester) async {
      const prompt =
          'Bạn đang TIẾP TỤC công việc dở từ phiên trước (source)\n## Bản tóm tắt\nlong body';
      final messages = [
        ChatMessage(
          info: MessageInfo(id: 'handoff', sessionId: 'dest', role: 'user'),
          parts: [
            ChatPart({'type': 'text', 'text': prompt}),
          ],
        ),
        ChatMessage(
          info: MessageInfo(id: 'agent', sessionId: 'dest', role: 'assistant'),
          parts: [
            ChatPart({
              'type': 'text',
              'text': 'XÁC NHẬN HIỂU\nSẽ kiểm tra file và làm tiếp.',
            }),
          ],
        ),
      ];
      expect(isHandoffMessage(messages.first), isTrue);
      final acknowledgement = handoffAcknowledgement(messages)!;
      var stopped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const HandoffContextCard(text: prompt),
                HandoffAcknowledgementCard(
                  text: acknowledgement,
                  onStop: () => stopped = true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(prompt), findsNothing);
      expect(find.text('📋 Bản bàn giao'), findsOneWidget);
      expect(find.text(acknowledgement), findsOneWidget);
      await tester.tap(find.text('Dừng'));
      expect(stopped, isTrue);
      await tester.tap(find.text('XÁC NHẬN HIỂU'));
      await tester.pumpAndSettle();
      expect(find.text(acknowledgement), findsNothing);
    },
  );
  test('visited and locked destinations cannot be selected; expired limit becomes available', () {
    final accounts = snapshot(blocked: true).accounts;
    final targets = handoffTargets(
      accounts: accounts,
      otherBackends: const [],
      visited: {'claude:claude2'},
      sourceIdentity: 'claude:claude1',
      now: reset.add(const Duration(minutes: 1)),
    );
    expect(targets.first.enabled, isFalse);
    expect(targets.first.disabledReason, contains('Đã đi qua'));
    expect(
      handoffTargets(
        accounts: accounts,
        otherBackends: const [],
        visited: {},
        sourceIdentity: 'claude:claude1',
        now: reset.add(const Duration(minutes: 1)),
      ).first.enabled,
      isTrue,
    );
  });
  test('both usage-limit API forms are recognized while network and authentication errors stay distinct', () {
    for (final error in [
      {'code': 'usage_limit'},
      {'apiError': 'usage_limit_reached'},
      {
        'error': 'rate_limit',
        'apiErrorParams': {
          'rate_limit_info': {'status': 'rejected'},
        },
      },
      {'code': 'rate_limit', 'message': "You've hit your 5-hour limit"},
    ]) {
      expect(isHandoffUsageLimit(error), isTrue);
    }
    for (final error in [
      {'code': 'auth_required'},
      {'code': 'connection_failed'},
      {'code': 'rate_limit'},
      {
        'error': 'rate_limit',
        'apiErrorParams': {
          'rate_limit_info': {'status': 'allowed_warning'},
        },
      },
    ]) {
      expect(isHandoffUsageLimit(error), isFalse);
    }
  });
}
