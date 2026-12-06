import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/servers/cli_login_steps.dart';

import '../../core/agents/cli_login_test.dart' show LoginSsh;
import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';

void main() {
  testWidgets(
    'CLI lists this server accounts and switches the chosen config through PTY login',
    (tester) async {
      final ssh = LoginSsh();
      final manager = FakeConnectionManager({
        for (final id in ['one', 'two'])
          id: const ServerConnection(
            status: ConnectionStatus.ready,
            enabledBackends: {AgentBackendId.claude},
            backends: {
              AgentBackendId.claude: AgentBackendState(
                availability: AgentAvailability.installed,
                binary: '/remote/bin/claude',
              ),
            },
          ),
      })..sshConnections.addAll({'one': ssh, 'two': LoginSsh()});
      var probes = 0;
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
          claudeAccountInfoProvider('one').overrideWith((ref) async {
            probes++;
            return [
              BridgeAccount.fromJson({
                'id': 'default',
                'label': '.claude',
                'configDir': '/remote/.claude',
                'loggedIn': false,
              }),
              BridgeAccount.fromJson({
                'id': 'alt',
                'label': 'claude3',
                'configDir': '/remote/.claude-acc3',
                'loggedIn': true,
                'email': 'fixture@example.test',
                'plan': 'pro',
              }),
            ];
          }),
          claudeAccountInfoProvider('two').overrideWith(
            (ref) async => [
              BridgeAccount.fromJson({
                'id': 'default-b',
                'label': 'Server B default',
                'configDir': '/server-b/.claude',
                'loggedIn': false,
              }),
            ],
          ),
        ],
      );
      addTearDown(container.dispose);
      Widget screen(String id) => UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CliLoginSteps(
                serverId: id,
                backendId: AgentBackendId.claude,
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(screen('one'));
      await tester.pumpAndSettle();
      expect(find.text('claude3 · fixture@example.test · pro'), findsOneWidget);
      expect(find.text('Server B default'), findsNothing);
      final switchAccount = find.byKey(
        const ValueKey('switch-claude-account-alt'),
      );
      await tester.ensureVisible(switchAccount);
      await tester.tap(switchAccount);
      await tester.pumpAndSettle();
      final login = find.descendant(
        of: find.byKey(const ValueKey('claude-account-alt')),
        matching: find.byKey(const ValueKey('login-account-claude')),
      );
      await tester.ensureVisible(login);
      await tester.tap(login);
      await tester.pump();
      await tester.pump();
      expect(ssh.ptys, hasLength(1));
      final command = ssh.commands.singleWhere(
        (command) => command.contains('--auth-action login'),
      );
      expect(command, contains('--auth-config-dir'));
      expect(command, contains('/remote/.claude-acc3'));
      ssh.loggedIn = true;
      ssh.ptys.single.emit('Login successful\n');
      await tester.pumpAndSettle();
      expect(probes, 2);
      expect(
        ssh.commands.where(
          (command) =>
              command.contains('--auth-action status') &&
              command.contains('/remote/.claude-acc3'),
        ),
        hasLength(1),
      );
      await tester.pumpWidget(screen('two'));
      await tester.pumpAndSettle();
      expect(find.text('Server B default'), findsOneWidget);
      expect(find.textContaining('claude3'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
