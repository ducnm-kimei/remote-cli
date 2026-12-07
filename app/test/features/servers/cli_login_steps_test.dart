import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import '../../support/login_url_fixtures.dart';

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
        await tester.scrollUntilVisible(
          open,
          300,
          scrollable: find.byType(Scrollable).first,
        );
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
      await tester.ensureVisible(skip);
      await tester.pumpAndSettle();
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

  for (final (format, expected, output) in [
    ('legacy', claudeLoginUrl, '\x1b[32m$claudeLoginUrl\x1b[0m\nPaste code: '),
    ('short', claudeShortLoginUrl, claudeShortLoginOutput),
    ('arbitrary', arbitraryLoginUrl, hyperlinkLoginOutput(arbitraryLoginUrl)),
  ]) {
    testWidgets(
      'account login opens browser, keeps code input and confirms status; format=$format',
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
        ssh.ptys.single.emit(output);
        await tester.pump();
        expect(flow.state.canOpenUrl, isTrue);
        expect(flow.state.awaitingCode, isTrue);
        expect(find.text(truncatedLoginLinkError), findsNothing);
        await tester.ensureVisible(
          find.byKey(const ValueKey('login-browser-claude')),
        );
        await tester.tap(find.byKey(const ValueKey('login-browser-claude')));
        await tester.pump();
        expect(opened.toString(), expected);
        expect(flow.state.phase, CliLoginPhase.running);
        expect(ssh.ptys.single.closed, isFalse);
        final code = generatedCredential();
        final field = find.byKey(const ValueKey('login-code-claude'));
        expect(field, findsOneWidget);
        expect(find.text('CLI đang chờ mã xác nhận'), findsOneWidget);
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
  }

  for (final missingResponseType in [false, true]) {
    testWidgets(
      'wrapped agy URL opens/copies in a narrow card; missing response_type=$missingResponseType',
      (tester) async {
        tester.view.physicalSize = const Size(320, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final ssh = LoginSsh();
        final flow = CliLoginFlow(
          AgentBackendId.antigravity,
          '/remote/agy',
          CliLoginService(ssh, loadScript: () async => '# fixture'),
        );
        addTearDown(flow.dispose);
        Uri? opened;
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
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
        await flow.start();
        var expected = googleLoginUrl();
        if (missingResponseType) {
          final uri = Uri.parse(expected);
          final parameters = {...uri.queryParameters}..remove('response_type');
          expected = uri.replace(queryParameters: parameters).toString();
        }
        ssh.ptys.single.emit('${'─' * 1000}\r\n${wrappedLoginUrl(expected)}');
        await tester.pump();
        final browser = find.byKey(const ValueKey('login-browser-antigravity'));
        await tester.ensureVisible(browser);
        expect(
          tester.widget<OutlinedButton>(browser).onPressed == null,
          missingResponseType,
        );
        await tester.tap(browser);
        await tester.pump();
        if (missingResponseType) {
          expect(opened, isNull);
          expect(find.text(truncatedLoginLinkError), findsOneWidget);
        } else {
          expect(opened.toString(), expected);
          expect(find.text(truncatedLoginLinkError), findsNothing);
        }
        final copy = find.byKey(const ValueKey('login-copy-antigravity'));
        await tester.ensureVisible(copy);
        await tester.tap(copy);
        await tester.pump();
        expect(copied, expected);
        expect(find.text('Sao chép liên kết đầy đủ'), findsOneWidget);
        expect(find.textContaining('fixture-state'), findsNothing);
        if (missingResponseType) {
          final retry = find.byKey(const ValueKey('login-retry-antigravity'));
          await tester.ensureVisible(retry);
          await tester.tap(retry);
          await tester.pump();
          await tester.pump();
          expect(ssh.ptys, hasLength(2));
          expect(ssh.ptys.first.closed, isTrue);
          expect(find.text(truncatedLoginLinkError), findsNothing);
        }
        expect(tester.takeException(), isNull);
        flow.skip();
        await tester.pump();
      },
    );
  }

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
