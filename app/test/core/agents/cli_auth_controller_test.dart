import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/core/storage/secure_store.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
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
  test('a replayed auth error cannot undo a later successful login', () async {
    final ssh = LoginSsh()..loggedIn = true;
    final manager = FakeConnectionManager({'server': _connected})
      ..sshConnections['server'] = ssh;
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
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
    final controller = container.read(cliAuthProvider('server').notifier);
    controller.requireLogin(AgentBackendId.claude, evidence: 'old-event');
    final flow = controller.flowFor(AgentBackendId.claude)!;
    expect(flow.state.phase, CliLoginPhase.choosing);
    await flow.check();
    controller.requireLogin(AgentBackendId.claude, evidence: 'old-event');
    expect(flow.state.phase, CliLoginPhase.loggedIn);
    controller.requireLogin(AgentBackendId.claude, evidence: 'new-event');
    expect(flow.state.phase, CliLoginPhase.choosing);
  });

  test('remembers successful backends per server across containers and rechecks in background', () async {
    final store = FakeSecureStore();
    final ssh = LoginSsh()..loggedIn = true;
    final manager =
        FakeConnectionManager({'server': _connected, 'other': _connected})
          ..sshConnections['server'] = ssh
          ..sshConnections['other'] = (LoginSsh()
            ..statusGate = Completer<ExecResult>());
    ProviderContainer create() => ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        connectionManagerProvider.overrideWith(
          () =>
              FakeConnectionManager({'server': _connected, 'other': _connected})
                ..sshConnections.addAll(manager.sshConnections),
        ),
        cliLoginServiceProvider.overrideWithValue(
          (connection) =>
              CliLoginService(connection, loadScript: () async => '# fixture'),
        ),
      ],
    );
    final first = create();
    first.listen(cliAuthProvider('server'), (_, _) {});
    await flushLogin();
    first.dispose();
    ssh.statusGate = Completer<ExecResult>();
    final second = create();
    addTearDown(second.dispose);
    final known = second.listen(cliAuthProvider('server'), (_, _) {});
    final other = second.listen(cliAuthProvider('other'), (_, _) {});
    await flushLogin();
    expect(known.read(), hasLength(2));
    expect(other.read(), hasLength(2));
    expect(
      known.read().values.every(
        (s) =>
            s.phase == CliLoginPhase.loggedIn && s.rechecking && s.canContinue,
      ),
      isTrue,
    );
    expect(
      other.read().values.every((s) => s.phase == CliLoginPhase.checking),
      isTrue,
    );
    ssh.statusGate!.complete(execOutput('{"loggedIn":false}'));
    await flushLogin();
    expect(
      known.read().values.every((s) => s.phase == CliLoginPhase.choosing),
      isTrue,
    );
  });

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
