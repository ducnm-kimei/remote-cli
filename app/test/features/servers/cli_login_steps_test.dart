import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/cli_login_steps.dart';
import 'package:remote_cli/features/servers/connection_screen.dart';
import 'package:remote_cli/features/servers/server_cli_settings.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

import '../../core/agents/cli_login_test.dart'
    show LoginSsh, generatedCredential;

import '../../core/agents/cli_login_test.dart' as login_test;

void main() {
  testWidgets(
    'backendId filters unknown status and retry to the selected CLI after rebase',
    (tester) async {
      final ssh = LoginSsh()..loggedIn = null;
      final manager = FakeConnectionManager({
        'server': const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
          backends: {
            AgentBackendId.claude: AgentBackendState(
              availability: AgentAvailability.ready,
              binary: '/remote/claude',
            ),
            AgentBackendId.antigravity: AgentBackendState(
              availability: AgentAvailability.ready,
              binary: '/remote/agy',
            ),
          },
        ),
      })..sshConnections['server'] = ssh;
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          cliLoginServiceProvider.overrideWithValue(
            (connection) => CliLoginService(
              connection,
              loadScript: () async => '# fixture',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: CliLoginSteps(
                serverId: 'server',
                backendId: AgentBackendId.claude,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(container.read(cliAuthProvider('server')), hasLength(2));
      expect(
        find.byKey(const ValueKey('cli-login-status-claude')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('login-flow-antigravity')),
        findsNothing,
      );
      expect(find.text('Kiểm tra lại'), findsOneWidget);
      ssh.loggedIn = false;
      await tester.tap(find.text('Kiểm tra lại'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('cli-login-claude')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('login-flow-antigravity')),
        findsNothing,
      );
      expect(
        container
            .read(cliAuthProvider('server'))[AgentBackendId.antigravity]!
            .phase,
        CliLoginPhase.unknown,
      );
    },
  );

  for (final statusError in [false, true]) {
    testWidgets(
      'unknown Claude status leaves Open Chat enabled; exception=$statusError',
      (tester) async {
        final ssh = LoginSsh()
          ..loggedIn = null
          ..failStatus = statusError;
        final manager = FakeConnectionManager({
          'server': const ServerConnection(
            status: ConnectionStatus.ready,
            cliSetup: CliSetupPhase.complete,
            enabledBackends: {AgentBackendId.claude},
            backends: {
              AgentBackendId.claude: AgentBackendState(
                availability: AgentAvailability.ready,
                binary: '/remote/claude',
              ),
            },
          ),
        })..sshConnections['server'] = ssh;
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            connectionManagerProvider.overrideWith(() => manager),
            cliLoginServiceProvider.overrideWithValue(
              (connection) => CliLoginService(
                connection,
                loadScript: () async => '# fixture',
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => const ConnectionScreen(
                serverId: 'server',
                autoLeaveOnReady: false,
              ),
            ),
            GoRoute(
              path: '/chat',
              builder: (_, _) => const Scaffold(body: Text('Chat đã mở')),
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
        expect(find.byKey(const ValueKey('cli-login-claude')), findsNothing);
        expect(
          find.textContaining('Chưa xác định trạng thái đăng nhập'),
          findsWidgets,
        );
        expect(find.text('Kiểm tra lại'), findsOneWidget);
        final open = find.widgetWithText(FilledButton, 'Mở Chat');
        await tester.ensureVisible(open);
        expect(tester.widget<FilledButton>(open).onPressed, isNotNull);
        await tester.tap(open);
        await tester.pumpAndSettle();
        expect(find.text('Chat đã mở'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'connection waits for login or skip; server CLI settings expose login again',
    (tester) async {
      final ssh = LoginSsh();
      final manager = FakeConnectionManager({
        'server': const ServerConnection(
          status: ConnectionStatus.ready,
          cliSetup: CliSetupPhase.complete,
          enabledBackends: {AgentBackendId.opencode, AgentBackendId.claude},
          backends: {
            AgentBackendId.opencode: AgentBackendState(
              availability: AgentAvailability.ready,
            ),
            AgentBackendId.claude: AgentBackendState(
              availability: AgentAvailability.installed,
              binary: '/remote/claude',
            ),
          },
        ),
      })..sshConnections['server'] = ssh;
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          cliLoginServiceProvider.overrideWithValue(
            (connection) => CliLoginService(
              connection,
              loadScript: () async => '# fixture',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(serverRepositoryProvider.notifier)
          .save(testServer(id: 'server'), secret: testPasswordSecret);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => const ConnectionScreen(serverId: 'server'),
          ),
          GoRoute(
            path: '/chat',
            builder: (_, _) => const Scaffold(body: Text('Chat đã mở')),
          ),
          GoRoute(
            path: '/cli',
            builder: (_, _) => const ServerCliSettings(serverId: 'server'),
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
      expect(find.text('Chat đã mở'), findsNothing);
      final skip = find.byKey(const ValueKey('login-skip-claude'));
      await tester.scrollUntilVisible(
        skip,
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(skip);
      await tester.pumpAndSettle();
      expect(find.text('Chat đã mở'), findsOneWidget);
      router.go('/cli');
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('login-account-claude')),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.byKey(const ValueKey('login-account-claude')),
        findsOneWidget,
      );
      expect(find.text('Chưa đăng nhập'), findsWidgets);
    },
  );

  testWidgets(
    'account login shows browser, sends pasted code and confirms status',
    (tester) async {
      final ssh = LoginSsh();
      final flow = CliLoginFlow(
        AgentBackendId.claude,
        '/remote/claude',
        CliLoginService(ssh, loadScript: () async => '# fixture'),
      );
      addTearDown(flow.dispose);
      await flow.check();
      Uri? opened;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CliLoginCard(
                flow: flow,
                openBrowser: (_, uri) async {
                  opened = uri;
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('login-account-claude')));
      await tester.pump();
      await tester.pump();
      ssh.ptys.single.emit(
        '\x1b[32mhttps://claude.ai/oauth/authorize?state=fixture\x1b[0m\nPaste code: ',
      );
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(const ValueKey('login-browser-claude')),
      );
      await tester.tap(find.byKey(const ValueKey('login-browser-claude')));
      expect(opened?.host, 'claude.ai');
      final code = generatedCredential();
      final field = find.byKey(const ValueKey('login-code-claude'));
      await tester.ensureVisible(field);
      await tester.enterText(field, code);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(ssh.ptys.single.writes.single == '$code\r', isTrue);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      ssh.loggedIn = true;
      ssh.ptys.single.emit('Login successful\n');
      await tester.runAsync(login_test.flushLogin);
      expect(flow.state.phase, CliLoginPhase.loggedIn);
      await tester.pumpAndSettle();
      expect(find.text('Claude Code · Đã đăng nhập'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
      expect(find.byType(Card), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'API key input is obscured, cleared after submission, and skip offers login again',
    (tester) async {
      final ssh = LoginSsh();
      final flow = CliLoginFlow(
        AgentBackendId.antigravity,
        '/remote/agy',
        CliLoginService(ssh, loadScript: () async => '# fixture'),
      );
      addTearDown(flow.dispose);
      await flow.check();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CliLoginCard(flow: flow, openBrowser: (_, _) async {}),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Để sau'));
      await tester.pump();
      expect(find.text('Chưa đăng nhập'), findsOneWidget);
      expect(find.text('Đăng nhập lại bằng tài khoản'), findsOneWidget);
      await tester.tap(find.text('Dùng API key'));
      await tester.pump();
      final input = find.byKey(const ValueKey('login-key-antigravity'));
      expect(tester.widget<TextField>(input).obscureText, isTrue);
      final key = generatedCredential();
      await tester.enterText(input, key);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(ssh.receivedKey == key, isTrue);
      expect(
        find.text('Antigravity · Đã lưu API key trên server'),
        findsOneWidget,
      );
      expect(find.text(key), findsNothing);
    },
  );
}
