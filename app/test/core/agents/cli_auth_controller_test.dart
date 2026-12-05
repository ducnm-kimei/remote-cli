import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';

import '../../support/fake_connection_manager.dart';
import 'cli_login_test.dart' show LoginSsh, flushLogin;

const _connected = ServerConnection(
  status: ConnectionStatus.ready,
  enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
  backends: {
    AgentBackendId.claude: AgentBackendState(
      availability: AgentAvailability.installed,
      binary: '/remote/claude',
    ),
    AgentBackendId.antigravity: AgentBackendState(
      availability: AgentAvailability.installed,
      binary: '/remote/agy',
    ),
  },
);

void main() {
  test('checks each enabled backend, keeps skip across routes, resets on reconnect and closes PTYs', () async {
    final ssh = LoginSsh();
    final manager = FakeConnectionManager({'server': _connected})
      ..sshConnections['server'] = ssh;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        cliLoginServiceProvider.overrideWithValue(
          (connection) =>
              CliLoginService(connection, loadScript: () async => '# fixture'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final states = container.listen(cliAuthProvider('server'), (_, _) {});
    await flushLogin();
    expect(states.read().keys.toSet(), {
      AgentBackendId.claude,
      AgentBackendId.antigravity,
    });
    final controller = container.read(cliAuthProvider('server').notifier);
    controller.flowFor(AgentBackendId.claude)!.skip();
    states.close();
    await flushLogin();
    expect(
      container.read(cliAuthProvider('server'))[AgentBackendId.claude]!.phase,
      CliLoginPhase.skipped,
    );
    await controller.flowFor(AgentBackendId.antigravity)!.start();
    final pty = ssh.ptys.single;
    manager.emit('server', const ServerConnection());
    await flushLogin();
    expect(pty.closed, isTrue);
    expect(container.read(cliAuthProvider('server')), isEmpty);
    manager.sshConnections['server'] = LoginSsh()..loggedIn = true;
    manager.emit('server', _connected);
    await flushLogin();
    expect(
      container
          .read(cliAuthProvider('server'))
          .values
          .every((s) => s.phase == CliLoginPhase.loggedIn),
      isTrue,
    );
  });

  test('disabling a backend destroys its pending login and does not affect another', () async {
    final ssh = LoginSsh();
    final manager = FakeConnectionManager({'server': _connected})
      ..sshConnections['server'] = ssh;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        cliLoginServiceProvider.overrideWithValue(
          (connection) =>
              CliLoginService(connection, loadScript: () async => '# fixture'),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(cliAuthProvider('server'), (_, _) {});
    await flushLogin();
    await container
        .read(cliAuthProvider('server').notifier)
        .flowFor(AgentBackendId.claude)!
        .start();
    manager.emit(
      'server',
      const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.antigravity},
        backends: {
          AgentBackendId.antigravity: AgentBackendState(
            availability: AgentAvailability.installed,
            binary: '/remote/agy',
          ),
        },
      ),
    );
    await flushLogin();
    expect(ssh.ptys.single.closed, isTrue);
    expect(container.read(cliAuthProvider('server')).keys, [
      AgentBackendId.antigravity,
    ]);
  });
}
