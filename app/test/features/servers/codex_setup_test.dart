import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/agents/codex_backend.dart'
    show codexDeviceLoginUrl;
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/cli_login_steps.dart';
import 'package:remote_cli/features/servers/cli_selection.dart';

import '../../core/agents/codex_login_test.dart'
    show CodexLoginSsh, generatedDeviceCode, deviceBanner;
import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';

void main() {
  testWidgets(
    'Codex device login displays a transient code, supports cancel/retry, and has no key or stdin form',
    (tester) async {
      final ssh = CodexLoginSsh();
      final flow = CliLoginFlow(
        AgentBackendId.codex,
        '/remote/codex',
        CliLoginService(ssh),
      );
      addTearDown(flow.dispose);
      flow.chooseLogin();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CliLoginCard(
                flow: flow,
                openBrowser: (_, uri) async {
                  expect(uri.toString(), codexDeviceLoginUrl);
                },
              ),
            ),
          ),
        ),
      );
      expect(find.text('Đăng nhập bằng ChatGPT'), findsOneWidget);
      expect(find.text('Dùng API key'), findsNothing);
      await tester.tap(find.text('Đăng nhập bằng ChatGPT'));
      await tester.pump();
      final code = generatedDeviceCode();
      ssh.ptys.single.emit(deviceBanner(code));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('login-device-code-codex')),
        findsOneWidget,
      );
      expect(
        tester
                .widget<SelectableText>(
                  find.byKey(const ValueKey('login-device-code-codex')),
                )
                .data ==
            code,
        isTrue,
      );
      expect(find.byKey(const ValueKey('login-code-codex')), findsNothing);
      expect(find.text('Gửi mã'), findsNothing);
      expect(find.byKey(const ValueKey('login-key-codex')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('login-browser-codex')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('login-cancel-codex')));
      await tester.pump();
      expect(flow.state.deviceCode, isNull);
      expect(ssh.ptys.single.closed, isTrue);
      await tester.tap(find.text('Đăng nhập bằng ChatGPT'));
      await tester.pump();
      expect(ssh.ptys, hasLength(2));
      ssh.loggedIn = true;
      ssh.ptys.last.emit('Successfully logged in\n');
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('cli-login-ok-codex')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('login-device-code-codex')),
        findsNothing,
      );
    },
  );

  for (final settings in [false, true]) {
    testWidgets(
      'Codex appears without a fixed sandbox message; settings=$settings',
      (tester) async {
        final manager = FakeConnectionManager({
          'server': const ServerConnection(
            status: ConnectionStatus.ready,
            enabledBackends: {AgentBackendId.codex},
            backends: {
              AgentBackendId.codex: AgentBackendState(
                availability: AgentAvailability.installed,
                binary: '/remote/codex',
                version: '0.161.0',
              ),
            },
          ),
        });
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            connectionManagerProvider.overrideWith(() => manager),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: CliSelection(serverId: 'server', settings: settings),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('select-cli-codex')), findsOneWidget);
        expect(find.byKey(const ValueKey('cli-logo-codex')), findsOneWidget);
        expect(find.textContaining('Codex dùng sandbox chỉ đọc'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
