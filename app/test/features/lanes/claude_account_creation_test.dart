import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/lanes_screen.dart';
import 'package:remote_cli/features/lanes/session_cli_picker.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/lanes/opencode_idle_archive.dart';
import 'package:remote_cli/features/handoff/account_handoff_controller.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/ui/widgets/grouped_row.dart';
import 'package:remote_cli/router.dart';
import 'package:flutter/material.dart' show FilledButton, Icons, MaterialApp;
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';
import '../handoff/fake_account_handoff.dart';

class _PickerTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

class _AccountPickerWire extends AccountHandoffWire {
  Completer<void>? accountsGate;
  bool failAccounts = false;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (path == '/accounts') {
      await accountsGate?.future;
      if (failAccounts) {
        throw const RcBridgeException(
          'offline',
          'Fixture offline',
          status: 503,
        );
      }
    }
    if (path == '/projects/resolve') return [];
    return super.request(
      method,
      path,
      query: query,
      body: body,
      onResponse: onResponse,
    );
  }
}

void main() {
  late ProviderContainer container;
  late Map<String, _AccountPickerWire> wires;

  Future<void> show(
    WidgetTester tester, {
    bool delayed = false,
    bool failed = false,
    bool empty = false,
    bool single = false,
    bool busy = false,
  }) async {
    wires = {
      for (final id in ['one', 'two']) id: _AccountPickerWire(),
    };
    final clients = <String, MultiAgentClient>{};
    for (final entry in wires.entries) {
      final wire = entry.value;
      wire.rows.clear();
      wire.accountsFixture.clear();
      for (final suffix in single ? ['a'] : ['a', 'b']) {
        final id = '${entry.key}-$suffix';
        wire.accountsFixture.add({
          'id': id,
          'label': id,
          'configDir': '/fixture/$id',
          'loggedIn': true,
          'plan': 'Max',
          'busy': busy,
        });
      }
      final native = FakeChatClient()
        ..projectList = [
          OpencodeProject(id: 'p', worktree: '/project/.worktrees/task'),
        ];
      clients[entry.key] = MultiAgentClient(
        opencode: native,
        bridge: wire,
        backends: {
          AgentBackendId.claude: BridgeSessionClient(
            wire,
            AgentBackendId.claude,
            BridgeBackendInfo.fromJson({
              'id': 'claude',
              'installed': true,
              'loggedIn': true,
              'capabilities': {
                'sessions': true,
                'history': true,
                'prompt': true,
                'interrupt': true,
                'models': true,
                'permissions': true,
                'archive': true,
              },
            }),
          ),
        },
      );
    }
    if (delayed) wires['one']!.accountsGate = Completer<void>();
    wires['one']!.failAccounts = failed;
    if (empty) wires['one']!.accountsFixture.clear();
    final manager = FakeConnectionManager({
      for (final id in wires.keys)
        id: const ServerConnection(status: ConnectionStatus.ready),
    })..clients.addAll(clients);
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        sseClientFactoryProvider.overrideWithValue(FakeSseClient.new),
        staleLaneTimerFactoryProvider.overrideWithValue(
          (_, _) => _PickerTimer(),
        ),
        opencodeIdleArchiveTimerProvider.overrideWithValue(
          (_, _) => _PickerTimer(),
        ),
        for (final id in wires.keys) ...[
          laneClientProvider(id).overrideWithValue(clients[id]),
          claudeAccountApiProvider(id).overrideWith((ref) async => wires[id]),
          sessionReadyBackendsProvider(id)
              .overrideWithValue({AgentBackendId.claude}),
        ],
      ],
    );
    addTearDown(() async {
      container.dispose();
      for (final wire in wires.values) {
        await wire.bus.close();
        await wire.close();
      }
    });
    for (final id in wires.keys) {
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(
              id: id,
              name: 'Máy $id',
            ).withBackends({AgentBackendId.claude}),
            secret: testPasswordSecret,
          );
    }
    await container
        .read(recentClaudeAccountProvider.notifier)
        .remember('one', 'one-b');
    await pumpTestApp(
      tester,
      container,
      location: '/chat?serverId=one',
      size: const Size(430, 1100),
    );
    await tester.tap(find.byKey(const ValueKey('new-session')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  CupertinoButton create(WidgetTester tester) =>
      tester.widget(find.byKey(const ValueKey('create-session')));
  Finder row(String id) => find.byKey(ValueKey('new-session-account-$id'));
  Future<void> reveal(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
  }

  testWidgets(
    'one account remains visible and creation sends its exact ID at the project root',
    (tester) async {
      await show(tester, single: true);
      await tester.pumpAndSettle();
      await reveal(tester, row('one-a'));
      expect(row('one-a'), findsOneWidget);
      expect(
        find.descendant(
          of: row('one-a'),
          matching: find.byIcon(CupertinoIcons.check_mark),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      final request = wires['one']!.bodies['/sessions']!.single;
      expect(request['account'], 'one-a');
      expect(request['directory'], '/project');
      expect(wires['two']!.creates, 0);
      expect(
        container.read(recentClaudeAccountProvider).requireValue['one'],
        'one-a',
      );
      expect(find.byKey(const ValueKey('chat-claude-account')), findsOneWidget);
      expect(find.textContaining('Claude · one-a'), findsOneWidget);
    },
  );

  testWidgets(
    'an account with running sessions can still create a new session',
    (tester) async {
      await show(tester, single: true, busy: true);
      await tester.pumpAndSettle();
      await reveal(tester, row('one-a'));
      expect(create(tester).onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(wires['one']!.bodies['/sessions']!.single['account'], 'one-a');
    },
  );

  testWidgets(
    'two accounts arriving late select the valid recent ID and allow an explicit different choice',
    (tester) async {
      await show(tester, delayed: true);
      expect(create(tester).onPressed, isNull);
      expect(find.text('Đang tải tài khoản Claude…'), findsOneWidget);
      wires['one']!.accountsGate!.complete();
      await tester.pumpAndSettle();
      await reveal(tester, row('one-b'));
      expect(
        find.descendant(
          of: row('one-b'),
          matching: find.byIcon(CupertinoIcons.check_mark),
        ),
        findsOneWidget,
      );
      await tester.tap(row('one-a'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(wires['one']!.bodies['/sessions']!.single['account'], 'one-a');
    },
  );

  for (final failed in [false, true]) {
    testWidgets(
      'empty/error accounts block create until API retry succeeds (failed=$failed)',
      (tester) async {
        await show(tester, failed: failed, empty: !failed);
        await tester.pumpAndSettle();
        expect(create(tester).onPressed, isNull);
        expect(
          find.textContaining(
            failed
                ? 'Không tải được tài khoản Claude'
                : 'Chưa có tài khoản Claude',
          ),
          findsOneWidget,
        );
        wires['one']!.failAccounts = false;
        if (!failed) {
          wires['one']!.accountsFixture.add({
            'id': 'restored',
            'label': 'restored',
            'configDir': '/fixture/restored',
            'loggedIn': true,
          });
        }
        final retry = find.byKey(const ValueKey('retry-claude-accounts'));
        await reveal(tester, retry);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(create(tester).onPressed, isNotNull);
        await tester.tap(find.byKey(const ValueKey('create-session')));
        await tester.pumpAndSettle();
        expect(
          wires['one']!.bodies['/sessions']!.single['account'],
          failed ? 'one-b' : 'restored',
        );
      },
    );
  }

  testWidgets(
    'switching server while accounts load cannot reuse the old server ID or response',
    (tester) async {
      await show(tester, delayed: true);
      await tester.tap(find.text('Máy two').last);
      await tester.pumpAndSettle();
      wires['one']!.accountsGate!.complete();
      await tester.pumpAndSettle();
      await reveal(tester, row('two-b'));
      await tester.tap(row('two-b'));
      await tester.pump();
      expect(row('one-a'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(wires['two']!.bodies['/sessions']!.single['account'], 'two-b');
      expect(wires['one']!.creates, 0);
    },
  );

  testWidgets(
    'hidden, logged-out and limited accounts are never submitted; reset makes an account selectable',
    (tester) async {
      await show(tester);
      await tester.pumpAndSettle();
      final wire = wires['one']!;
      wire.accountsFixture[0]['hidden'] = true;
      wire.accountsFixture[1]['limit'] = {
        'blocked': true,
        'until': DateTime.now()
            .toUtc()
            .add(const Duration(hours: 1))
            .toIso8601String(),
      };
      wire.accountsFixture.add({
        'id': 'out',
        'label': 'out',
        'configDir': '/fixture/out',
        'loggedIn': false,
      });
      container.invalidate(claudeAccountInfoProvider('one'));
      await tester.pumpAndSettle();
      expect(create(tester).onPressed, isNull);
      expect(row('one-a'), findsNothing);
      await reveal(tester, row('one-b'));
      expect(tester.widget<CupertinoButton>(row('one-b')).onPressed, isNull);
      expect(tester.widget<CupertinoButton>(row('out')).onPressed, isNull);
      wire.accountsFixture[1]['limit'] = {
        'blocked': true,
        'until': DateTime.now()
            .toUtc()
            .subtract(const Duration(minutes: 1))
            .toIso8601String(),
      };
      container.invalidate(claudeAccountInfoProvider('one'));
      await tester.pumpAndSettle();
      expect(create(tester).onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(wire.bodies['/sessions']!.single['account'], 'one-b');
    },
  );

  testWidgets(
    'account hidden between selection and create is rejected without a default fallback',
    (tester) async {
      await show(tester, single: true);
      await tester.pumpAndSettle();
      wires['one']!.accountsFixture.single['hidden'] = true;
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(wires['one']!.creates, 0);
      expect(
        find.textContaining('Tài khoản đã chọn không còn sẵn sàng'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'chat exposes the account menu and a persisted limit reopens choices before one accepted transfer',
    (tester) async {
      await show(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(find.text('Claude · one-b'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.more_horiz_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chuyển tài khoản/CLI…'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('handoff-target-claude:one-a')),
        findsOneWidget,
      );
      expect(wires['one']!.creates, 1);
      Navigator.of(tester.element(find.text('Chuyển tài khoản/CLI…').last))
          .pop();
      await tester.pumpAndSettle();
      final wire = wires['one']!;
      final reset = DateTime.now().toUtc().add(const Duration(hours: 1));
      wire.rows['destination-1']!['error'] = {
        'code': 'usage_limit',
        'resetsAt': reset.toIso8601String(),
      };
      wire.rows['destination-1']!['status'] = 'error';
      wire.accountsFixture[1]['limit'] = {
        'blocked': true,
        'until': reset.toIso8601String(),
      };
      container.read(routerProvider).go('/chat?serverId=one');
      await tester.pumpAndSettle();
      container
          .read(routerProvider)
          .go('/chat/session/one/claude%3Adestination-1');
      await tester.pumpAndSettle();
      await container
          .read(
            accountHandoffProvider((
              serverId: 'one',
              sessionId: 'claude:destination-1',
            )).notifier,
          )
          .refresh();
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Hết limit · reset ${handoffTime(reset)}'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('handoff-target-claude:one-a')),
        findsNothing,
      );
      await tester.tap(find.text('Chuyển'));
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('handoff-target-claude:one-a'));
      expect(target, findsOneWidget);
      expect(tester.widget<GroupedRow>(target).onTap, isNotNull);
      expect(wire.creates, 1);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(wire.creates, 1);
      final send = find.byKey(const ValueKey('handoff-transfer'));
      await tester.ensureVisible(send);
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(wire.creates, 2);
      expect(wire.promptPosts, 1);
      expect(wire.archivePosts, 1);
      expect(wire.rows['destination-1']!['archived'], isTrue);
      expect(wire.bodies['/sessions']!.last['account'], 'one-a');
      expect(
        wire.bodies['/sessions/destination-1/handoff-packet']!.single['depth'],
        'standard',
      );
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        contains('destination-2'),
      );
      expect(find.text('Claude · one-a'), findsOneWidget);
      expect(
        container.read(notificationBannerProvider)?.title,
        contains('đang chạy tiếp'),
      );
      container.read(notificationBannerProvider.notifier).dismiss();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'manual chat menu requires interrupt and never creates a destination before selection',
    (tester) async {
      await show(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      final wire = wires['one']!;
      wire.rows['destination-1']!['status'] = 'busy';
      await tester.tap(find.byIcon(Icons.more_horiz_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chuyển tài khoản/CLI…'));
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('handoff-target-claude:one-a'));
      expect(tester.widget<GroupedRow>(target).onTap, isNull);
      final stop = find.text('Dừng trước khi chuyển');
      await tester.ensureVisible(stop);
      await tester.tap(stop);
      await tester.pumpAndSettle();
      expect(wire.calls, contains('POST /sessions/destination-1/interrupt'));
      expect(tester.widget<GroupedRow>(target).onTap, isNotNull);
      expect(wire.creates, 1);
      expect(wire.promptPosts, 0);
    },
  );

  testWidgets(
    'the server lane dialog uses the same explicit Claude account and root',
    (tester) async {
      await show(tester, single: true);
      await tester.pumpAndSettle();
      Navigator.of(
        tester.element(find.byKey(const ValueKey('new-session-capture'))),
      ).pop();
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: LanesScreen(serverId: 'one')),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lane mới'));
      await tester.pumpAndSettle();
      expect(find.text('Tài khoản Claude'), findsOneWidget);
      expect(row('one-a'), findsOneWidget);
      await tester.tap(find.text('Tạo lane'));
      await tester.pumpAndSettle();
      expect(wires['one']!.bodies['/sessions']!.single['account'], 'one-a');
      expect(
        wires['one']!.bodies['/sessions']!.single['directory'],
        '/project',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  for (final dialog in [false, true]) {
    for (final invalid in ['unknown', 'logout', 'hidden', 'limit', 'removed']) {
      testWidgets(
        'selected B remains invalid while A is ready: dialog=$dialog invalid=$invalid',
        (tester) async {
          await show(tester, busy: true);
          await tester.pumpAndSettle();
          if (dialog) {
            Navigator.of(
              tester.element(find.byKey(const ValueKey('new-session-capture'))),
            ).pop();
            await tester.pumpAndSettle();
            await tester.pumpWidget(
              UncontrolledProviderScope(
                container: container,
                child: const MaterialApp(home: LanesScreen(serverId: 'one')),
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('Lane mới'));
            await tester.pumpAndSettle();
          }
          await reveal(tester, row('one-b'));
          await tester.tap(row('one-b'));
          await tester.pump();
          final wire = wires['one']!;
          switch (invalid) {
            case 'unknown':
              wire.accountsFixture[1]['loggedIn'] = null;
              wire.accountsFixture[1]['authReason'] = 'checking';
            case 'logout':
              wire.accountsFixture[1]['loggedIn'] = false;
            case 'hidden':
              wire.accountsFixture[1]['hidden'] = true;
            case 'limit':
              wire.accountsFixture[1]['limit'] = {'blocked': true};
            case 'removed':
              wire.accountsFixture.removeAt(1);
          }
          container.invalidate(claudeAccountInfoProvider('one'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('invalid-claude-account')),
            findsOneWidget,
          );
          expect(
            dialog
                ? tester
                      .widget<FilledButton>(find.byType(FilledButton))
                      .onPressed
                : create(tester).onPressed,
            isNull,
          );
          expect(wire.creates, 0);
          expect(
            find.descendant(
              of: row('one-a'),
              matching: find.byIcon(CupertinoIcons.check_mark),
            ),
            findsNothing,
          );
          if (invalid == 'unknown') {
            expect(
              find.textContaining('Chưa xác minh đăng nhập'),
              findsOneWidget,
            );
            expect(
              tester.widget<CupertinoButton>(row('one-b')).onPressed,
              isNull,
            );
            wire.accountsFixture[1]['loggedIn'] = true;
            wire.accountsFixture[1].remove('authReason');
            final retry = find.byKey(const ValueKey('retry-claude-accounts'));
            await reveal(tester, retry);
            await tester.tap(retry);
            await tester.pumpAndSettle();
            expect(
              find.descendant(
                of: row('one-b'),
                matching: find.byIcon(CupertinoIcons.check_mark),
              ),
              findsOneWidget,
            );
          } else {
            await reveal(tester, row('one-a'));
            await tester.tap(row('one-a'));
            await tester.pump();
          }
          await tester.tap(
            dialog
                ? find.text('Tạo lane')
                : find.byKey(const ValueKey('create-session')),
          );
          await tester.pumpAndSettle();
          final expectedAccount = invalid == 'unknown' ? 'one-b' : 'one-a';
          expect(wire.bodies['/sessions']!.single['account'], expectedAccount);
          expect(wire.creates, 1);
          expect(wires['two']!.creates, 0);
          expect(
            container.read(recentClaudeAccountProvider).requireValue['one'],
            expectedAccount,
          );
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
        },
      );
    }

    testWidgets(
      'the initially displayed account is pinned across recent/account refresh: dialog=$dialog',
      (tester) async {
        await show(tester);
        await tester.pumpAndSettle();
        if (dialog) {
          Navigator.of(
            tester.element(find.byKey(const ValueKey('new-session-capture'))),
          ).pop();
          await tester.pumpAndSettle();
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const MaterialApp(home: LanesScreen(serverId: 'one')),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Lane mới'));
          await tester.pumpAndSettle();
        }
        await container
            .read(recentClaudeAccountProvider.notifier)
            .remember('one', 'one-a');
        wires['one']!.accountsFixture[1]['hidden'] = true;
        container.invalidate(claudeAccountInfoProvider('one'));
        await tester.pumpAndSettle();
        expect(
          dialog
              ? tester.widget<FilledButton>(find.byType(FilledButton)).onPressed
              : create(tester).onPressed,
          isNull,
        );
        expect(wires['one']!.creates, 0);
        expect(
          find.byKey(const ValueKey('invalid-claude-account')),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );
  }
}
