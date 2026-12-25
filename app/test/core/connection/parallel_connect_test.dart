import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/opencode_backend.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';
import 'connection_manager_test.dart' show FakeTunnel;

class _Backend implements AgentBackend {
  _Backend(this.id);
  @override
  final AgentBackendId id;
  int detects = 0;
  int opens = 0;
  bool failCached = false;
  bool missing = false;
  Completer<void>? gate;
  @override
  bool get supportsControl => true;
  @override
  Future<AgentBackendState> detect(RemoteExecutor ssh) async {
    detects++;
    await gate?.future;
    if (missing) {
      return const AgentBackendState(availability: AgentAvailability.missing);
    }
    return AgentBackendState(
      availability: AgentAvailability.installed,
      binary: '/fixture/${id.name}/$detects',
    );
  }

  @override
  Future<AgentBackendConnection?> open(
    SshConnection ssh, {
    bool reconnecting = false,
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  }) async {
    opens++;
    if (failCached) {
      failCached = false;
      throw StateError('stale lookup');
    }
    return null;
  }

  @override
  Future<AgentBackendState> install(
    RemoteExecutor ssh, {
    required void Function(String) onOutput,
  }) async {
    onOutput('Installing fixture CLI\n');
    missing = false;
    return detect(ssh);
  }

  @override
  Future<AgentLoginStatus> loginStatus(RemoteExecutor ssh) async =>
      AgentLoginStatus.notRequired;
}

Future<void> _flush() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('native opens alongside CLI discovery and cached native failure rediscovers once', () async {
    final claude = _Backend(AgentBackendId.claude)
      ..gate = Completer<void>()
      ..missing = true;
    var freshOpens = 0;
    var cachedOpens = 0;
    OpencodeConnection connection() => OpencodeConnection(
      tunnel: FakeTunnel(),
      client: OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:12345')),
      version: '1.19.6',
      binaryPath: '/fixture/opencode',
    );
    final native = OpencodeBackend(
      openConnection: (_, {onStage, options}) async {
        freshOpens++;
        return connection();
      },
      reopenConnection: (_, {knownBinary, onStage, options}) async {
        cachedOpens++;
        expect(knownBinary, '/fixture/opencode');
        if (cachedOpens == 2) throw StateError('stale binary');
        return connection();
      },
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        sshConnectorProvider.overrideWithValue(
          FakeSshConnector(FakeSshConnection()),
        ),
        agentBackendsProvider.overrideWithValue({
          AgentBackendId.opencode: native,
          claude.id: claude,
        }),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: 'server',
            hostKeyFingerprint: testFingerprint,
          ).withBackends({AgentBackendId.opencode, claude.id}),
          secret: testPasswordSecret,
        );
    final manager = container.read(connectionManagerProvider.notifier);
    final connecting = manager.connect('server');
    await _flush();
    expect(freshOpens, 1);
    expect(claude.detects, 1);
    claude.gate!.complete();
    await connecting;
    final ready = container.read(connectionManagerProvider)['server']!;
    expect(ready.operationBusy, isFalse);
    expect(ready.cliSetup, CliSetupPhase.complete);
    await manager.disconnect('server');
    await manager.connect('server');
    expect(freshOpens, 1);
    expect(cachedOpens, 1);
    expect(claude.detects, 2);
    await manager.disconnect('server');
    await manager.connect('server');
    expect(cachedOpens, 2);
    expect(freshOpens, 2);
    expect(
      container.read(connectionManagerProvider)['server']!.status,
      ConnectionStatus.ready,
    );
  });

  test(
    'enabled discovery starts together, reuses successes, retries stale once',
    () async {
      final claude = _Backend(AgentBackendId.claude)..gate = Completer<void>();
      final codex = _Backend(AgentBackendId.codex)..gate = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          sshConnectorProvider.overrideWithValue(
            FakeSshConnector(FakeSshConnection()),
          ),
          agentBackendsProvider.overrideWithValue({
            claude.id: claude,
            codex.id: codex,
          }),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(
              id: 'server',
              hostKeyFingerprint: testFingerprint,
            ).withBackends({claude.id, codex.id}),
            secret: testPasswordSecret,
          );
      final manager = container.read(connectionManagerProvider.notifier);
      final connecting = manager.connect('server');
      await _flush();
      expect([claude.detects, codex.detects], [1, 1]);
      codex.gate!.completeError(StateError('one CLI unavailable'));
      claude.gate!.complete();
      await connecting;
      expect(claude.opens, 1);
      expect(
        container.read(connectionManagerProvider)['server']!.status,
        ConnectionStatus.ready,
      );
      claude.gate = null;
      codex.gate = null;
      await manager.disconnect('server');
      await manager.connect('server');
      expect([claude.detects, codex.detects], [1, 2]);
      await manager.disconnect('server');
      claude.failCached = true;
      await manager.connect('server');
      expect(claude.detects, 2);
      expect(claude.opens, 4);
    },
  );

  test(
    'resume probes start together; SSH success does not wait for HTTP',
    () async {
      final ssh = FakeSshConnection();
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          sshConnectorProvider.overrideWithValue(FakeSshConnector(ssh)),
          agentBackendsProvider.overrideWithValue({
            AgentBackendId.claude: _Backend(AgentBackendId.claude),
          }),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(
              id: 'server',
              hostKeyFingerprint: testFingerprint,
            ).withBackends({AgentBackendId.claude}),
            secret: testPasswordSecret,
          );
      final manager = container.read(connectionManagerProvider.notifier);
      await manager.connect('server');
      var started = 0;
      final gates = [Completer<void>(), Completer<void>()];
      for (var i = 0; i < gates.length; i++) {
        manager.registerHealthProbe('server', 'probe$i', () {
          started++;
          return gates[i].future;
        });
      }
      await manager.resync('server').timeout(const Duration(seconds: 1));
      expect(started, 2);
      expect(ssh.pings, greaterThan(0));
      for (final gate in gates) {
        gate.completeError(StateError('late failure is handled'));
      }
      await _flush();
    },
  );
}
