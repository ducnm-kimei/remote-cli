import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_operation_log.dart';
import 'package:remote_cli/core/agents/installable_backend.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

class _Tunnel implements PortForwarder {
  bool closed = false;
  @override
  int get localPort => 12345;
  @override
  Future<int> start(int remotePort) async => localPort;
  @override
  Future<void> close() async => closed = true;
}

class _InstallSsh extends FakeSshConnection {
  bool claudeInstalled = false;
  bool codexInstalled = false;
  bool failInstall = false;
  final commands = <String>[];
  final timeouts = <Duration>[];
  Completer<void>? installGate;

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    commands.add(command);
    if (command == OpencodeBootstrap.loginLookup) {
      return execOutput('/remote/bin/opencode');
    }
    if (command.startsWith('test -f')) return execOutput('');
    if (command.endsWith('--version')) {
      return execOutput(
        command.contains('claude')
            ? 'Claude Code 2.1.0'
            : command.contains('codex')
            ? 'codex-cli 0.161.0'
            : '1.19.6',
      );
    }
    if (command.contains('__RC_BINARY__')) {
      if (command.contains('command -v codex') && codexInstalled) {
        return execOutput('__RC_BINARY__/remote/.local/bin/codex\n');
      }
      return command.contains('claude') && claudeInstalled
          ? execOutput('__RC_BINARY__/remote/.local/bin/claude\n')
          : execOutput('', exitCode: 1);
    }
    if (command.endsWith(' login status')) {
      return execOutput('', exitCode: 1, stderr: 'Not logged in');
    }
    return execOutput('');
  }

  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String) onOutput,
  }) async {
    commands.add(command);
    timeouts.add(timeout);
    onOutput('Downloading installer\n');
    onOutput('password=${testPasswordSecret.password!.substring(0, 5)}');
    onOutput('${testPasswordSecret.password!.substring(5)}\n');
    await installGate?.future;
    if (failInstall) {
      return execOutput(
        '',
        exitCode: 1,
        stderr: 'password=${testPasswordSecret.password}',
      );
    }
    if (command.contains('chatgpt.com/codex/install.sh')) {
      codexInstalled = true;
    } else {
      claudeInstalled = true;
    }
    return execOutput('Installed\n');
  }
}

Future<void> _flush() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late ProviderContainer container;
  late ServerRepository repository;
  late ConnectionManager manager;
  late _InstallSsh ssh;
  late FakeSecureStore store;
  var openCalls = 0;
  final profile = testServer(id: 'multi', hostKeyFingerprint: testFingerprint);

  setUp(() async {
    ssh = _InstallSsh();
    store = FakeSecureStore();
    openCalls = 0;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        sshConnectorProvider.overrideWithValue(FakeSshConnector(ssh)),
        openOpencodeProvider.overrideWithValue((ssh, {onStage, options}) async {
          openCalls++;
          return OpencodeConnection(
            tunnel: _Tunnel(),
            client: OpencodeClient(
              baseUrl: Uri.parse('http://127.0.0.1:12345'),
            ),
            version: '1.19.6',
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    repository = container.read(serverRepositoryProvider.notifier);
    manager = container.read(connectionManagerProvider.notifier);
  });

  test(
    'legacy profile selects another CLI once and reconnects without asking',
    () async {
      final json = profile.toJson()
        ..['hasSelectedBackends'] = true
        ..remove('cliChoiceVersion');
      final legacy = ServerProfile.fromJson(json);
      expect(legacy.enabledBackends, {AgentBackendId.opencode});
      expect(legacy.hasSelectedBackends, isTrue);
      expect(legacy.cliChoiceVersion, 0);
      await repository.save(legacy, secret: testPasswordSecret);

      final connecting = manager.connect(profile.id);
      await _flush();
      final selection = container.read(connectionManagerProvider)[profile.id]!;
      expect(selection.cliSetup, CliSetupPhase.choosing);
      expect(selection.enabledBackends, {AgentBackendId.opencode});
      expect(selection.backends.keys, containsAll(AgentBackendId.values));
      expect(selection.backends[AgentBackendId.opencode]!.installed, isTrue);
      expect(
        selection.backends[AgentBackendId.claude]!.availability,
        AgentAvailability.missing,
      );
      expect(
        selection.backends[AgentBackendId.antigravity]!.availability,
        AgentAvailability.missing,
      );
      expect(openCalls, 0);

      await manager.selectBackends(profile.id, {
        AgentBackendId.opencode,
        AgentBackendId.claude,
      });
      await connecting;
      expect((await repository.get(profile.id))!.hasSelectedBackends, isTrue);
      expect((await repository.get(profile.id))!.cliChoiceVersion, 1);
      expect((await repository.get(profile.id))!.enabledBackends, {
        AgentBackendId.opencode,
        AgentBackendId.claude,
      });
      expect(
        container.read(connectionManagerProvider)[profile.id]!.status,
        ConnectionStatus.ready,
      );

      await manager.disconnect(profile.id);
      final next = _InstallSsh()..claudeInstalled = true;
      final restored = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(store),
          sshConnectorProvider.overrideWithValue(FakeSshConnector(next)),
          openOpencodeProvider.overrideWithValue(
            (ssh, {onStage, options}) async => OpencodeConnection(
              tunnel: _Tunnel(),
              client: OpencodeClient(
                baseUrl: Uri.parse('http://127.0.0.1:12345'),
              ),
              version: '1.19.6',
            ),
          ),
        ],
      );
      addTearDown(restored.dispose);
      await restored
          .read(connectionManagerProvider.notifier)
          .connect(profile.id);
      expect(
        restored.read(connectionManagerProvider)[profile.id]!.cliSetup,
        CliSetupPhase.none,
      );
      expect(
        restored.read(connectionManagerProvider)[profile.id]!.status,
        ConnectionStatus.ready,
      );
      expect(
        next.commands.any((command) => command.contains('install.sh')),
        isFalse,
      );
    },
  );

  test('first SSH selects, streams installation, persists choice and skips selection on second connection', () async {
    await repository.save(
      ServerProfile.fromJson({
        ...profile.toJson(),
        'hasSelectedBackends': false,
        'cliChoiceVersion': 0,
      }),
      secret: testPasswordSecret,
    );
    final connecting = manager.connect(profile.id);
    await _flush();
    final selection = container.read(connectionManagerProvider)[profile.id]!;
    expect(selection.cliSetup, CliSetupPhase.choosing);
    expect(selection.backends[AgentBackendId.opencode]!.version, '1.19.6');
    expect(
      selection.backends[AgentBackendId.claude]!.availability,
      AgentAvailability.missing,
    );
    expect(openCalls, 0);

    ssh.installGate = Completer<void>();
    await manager.selectBackends(profile.id, {
      AgentBackendId.opencode,
      AgentBackendId.claude,
    });
    await _flush();
    final installing = container.read(connectionManagerProvider)[profile.id]!;
    expect(installing.operationBusy, isTrue);
    expect(installing.operationLog, contains('Downloading installer'));
    expect(installing.operationLog, contains('[đã ẩn]'));
    expect(
      installing.operationLog,
      isNot(contains(testPasswordSecret.password!)),
    );
    ssh.installGate!.complete();
    await connecting;
    final ready = container.read(connectionManagerProvider)[profile.id]!;
    expect(ready.status, ConnectionStatus.ready);
    expect(
      ready.backends[AgentBackendId.claude]!.availability,
      AgentAvailability.installed,
    );
    expect(ready.readyBackends, {AgentBackendId.opencode});
    expect(
      ssh.commands,
      contains(const InstallableBackend(AgentBackendId.claude).installCommand),
    );
    expect(ssh.timeouts, contains(cliInstallTimeout));
    expect((await repository.get(profile.id))!.enabledBackends, {
      AgentBackendId.opencode,
      AgentBackendId.claude,
    });
    expect((await repository.get(profile.id))!.cliChoiceVersion, 1);

    await manager.disconnect(profile.id);
    // Model a fresh transport on reconnect, as the real connector does.
    final next = _InstallSsh()..claudeInstalled = true;
    final restored = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        sshConnectorProvider.overrideWithValue(FakeSshConnector(next)),
        openOpencodeProvider.overrideWithValue(
          (ssh, {onStage, options}) async => OpencodeConnection(
            tunnel: _Tunnel(),
            client: OpencodeClient(
              baseUrl: Uri.parse('http://127.0.0.1:12345'),
            ),
            version: '1.19.6',
          ),
        ),
      ],
    );
    addTearDown(restored.dispose);
    await restored.read(connectionManagerProvider.notifier).connect(profile.id);
    expect(
      restored.read(connectionManagerProvider)[profile.id]!.cliSetup,
      CliSetupPhase.none,
    );
    expect(
      restored.read(connectionManagerProvider)[profile.id]!.status,
      ConnectionStatus.ready,
    );
    expect(
      next.commands.any((command) => command.contains('install.sh')),
      isFalse,
    );
  });

  test(
    'installation failure is redacted and does not block opencode',
    () async {
      ssh.failInstall = true;
      await repository.save(
        profile.withBackends({AgentBackendId.opencode, AgentBackendId.claude}),
        secret: testPasswordSecret,
      );
      await manager.connect(profile.id);
      final ready = container.read(connectionManagerProvider)[profile.id]!;
      expect(ready.status, ConnectionStatus.ready);
      expect(openCalls, 1);
      expect(
        ready.backends[AgentBackendId.claude]!.availability,
        AgentAvailability.failed,
      );
      final detail = ready.backends[AgentBackendId.claude]!.detail!;
      expect(detail, contains('[đã ẩn]'));
      expect(
        jsonEncode([detail, ready.operationLog]),
        isNot(contains(testPasswordSecret.password!)),
      );
    },
  );

  test('CLI settings install another backend without replacing a healthy opencode client', () async {
    await repository.save(profile, secret: testPasswordSecret);
    await manager.connect(profile.id);
    final client = manager.clientFor(profile.id);
    final tunnel = manager.tunnelFor(profile.id) as _Tunnel;
    ssh.installGate = Completer<void>();
    final adding = manager.selectBackends(profile.id, {
      AgentBackendId.opencode,
      AgentBackendId.claude,
    });
    await _flush();
    expect(manager.clientFor(profile.id), same(client));
    expect(tunnel.closed, isFalse);
    expect(ssh.closed, isFalse);
    ssh.installGate!.complete();
    await adding;
    expect(manager.clientFor(profile.id), same(client));
    expect(manager.tunnelFor(profile.id), same(tunnel));
    expect(tunnel.closed, isFalse);
    expect(openCalls, 1);
    expect(
      container.read(connectionManagerProvider)[profile.id]!.readyBackends,
      {AgentBackendId.opencode},
    );
    await manager.selectBackends(profile.id, {AgentBackendId.claude});
    expect(manager.clientFor(profile.id), isNull);
    expect(
      container.read(connectionManagerProvider)[profile.id]!.readyBackends,
      isEmpty,
    );
    expect((await repository.get(profile.id))!.enabledBackends, {
      AgentBackendId.claude,
    });
  });

  test('disconnect while choosing CLI cancels the pending selection', () async {
    await repository.save(
      ServerProfile.fromJson({
        ...profile.toJson(),
        'hasSelectedBackends': false,
        'cliChoiceVersion': 0,
      }),
      secret: testPasswordSecret,
    );
    final connecting = manager.connect(profile.id);
    await _flush();
    await manager.disconnect(profile.id);
    await connecting;
    expect((await repository.get(profile.id))!.hasSelectedBackends, isFalse);
    expect((await repository.get(profile.id))!.cliChoiceVersion, 0);
    expect(
      container.read(connectionManagerProvider)[profile.id]!.status,
      ConnectionStatus.idle,
    );
  });

  test(
    'Antigravity uses the specified installer and a bounded timeout',
    () async {
      const backend = InstallableBackend(AgentBackendId.antigravity);
      expect(
        backend.installScript,
        'curl -fsSL https://antigravity.google/cli/install.sh | bash',
      );
      final executor = FakeExecutor(
        (command) => throw TimeoutException('simulated timeout'),
      );
      await expectLater(
        backend.install(executor, onOutput: (_) {}),
        throwsA(
          isA<AgentInstallFailure>().having(
            (error) => error.message,
            'message',
            contains('5 phút'),
          ),
        ),
      );
      expect(executor.timeouts, [cliInstallTimeout]);
      expect(backend.lookupCommand, contains('.local/bin/agy'));
    },
  );

  test('line buffering does not publish fragmented credentials', () {
    final value = List.filled(24, 'x').join();
    final log = CliOperationLog([value]);
    log.add('Downloading\npassword=${value.substring(0, 8)}');
    expect(log.text, 'Downloading');
    log.add('${value.substring(8)}\n');
    expect(log.text, 'Downloading\npassword=[đã ẩn]');
  });

  test('missing Codex on reconnect waits for a click; install and retry preserve the existing CLI connection', () async {
    final selected = {AgentBackendId.opencode, AgentBackendId.codex};
    await repository.save(
      profile.withBackends(selected),
      secret: testPasswordSecret,
    );
    await manager.connect(profile.id);
    final client = manager.clientFor(profile.id);
    final tunnel = manager.tunnelFor(profile.id) as _Tunnel;
    expect(
      ssh.commands.any((c) => c.contains('chatgpt.com/codex/install.sh')),
      isFalse,
    );
    expect(
      container
          .read(connectionManagerProvider)[profile.id]!
          .backends[AgentBackendId.codex]!
          .availability,
      AgentAvailability.missing,
    );
    ssh.failInstall = true;
    await manager.selectBackends(profile.id, selected);
    expect(
      container
          .read(connectionManagerProvider)[profile.id]!
          .backends[AgentBackendId.codex]!
          .availability,
      AgentAvailability.failed,
    );
    expect(manager.clientFor(profile.id), same(client));
    ssh.failInstall = false;
    await manager.selectBackends(profile.id, selected);
    final ready = container.read(connectionManagerProvider)[profile.id]!;
    expect(ready.status, ConnectionStatus.ready);
    expect(
      ready.backends[AgentBackendId.codex]!.availability,
      AgentAvailability.installed,
    );
    expect(ready.readyBackends, {AgentBackendId.opencode});
    expect(manager.clientFor(profile.id), same(client));
    expect(manager.tunnelFor(profile.id), same(tunnel));
    expect(tunnel.closed, isFalse);
    expect(ssh.closed, isFalse);
    expect(openCalls, 1);
  });
}
