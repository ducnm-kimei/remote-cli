import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/installable_backend.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/ssh/host_key_policy.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/settings/app_settings.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

class ReconnectConnector implements SshConnector {
  final sockets = <FakeSshConnection>[];
  int calls = 0;
  int failures = 0;
  Completer<SshConnection>? pending;

  @override
  Future<SshConnection> connect({
    required ServerProfile profile,
    required ServerSecret secret,
    required HostKeyVerifier onVerifyHostKey,
    required ConnectionCancellation cancellation,
  }) async {
    calls++;
    if (failures > 0) {
      failures--;
      throw const ConnectionFailure(
        ConnectionErrorCode.hostUnreachable,
        'Mất mạng',
      );
    }
    await onVerifyHostKey(
      HostKeyInfo(
        host: profile.host,
        port: profile.port,
        keyType: 'ssh-ed25519',
        fingerprint: testFingerprint,
      ),
    );
    cancellation.check();
    if (pending != null) return pending!.future;
    final socket = FakeSshConnection();
    sockets.add(socket);
    return socket;
  }
}

class _BridgeOnlyBackend extends InstallableBackend {
  const _BridgeOnlyBackend() : super(AgentBackendId.claude);

  @override
  Future<AgentBackendState> detect(RemoteExecutor ssh) async =>
      const AgentBackendState(
        availability: AgentAvailability.installed,
        binary: '/fixture/claude',
      );
}

class ReconnectTunnel implements PortForwarder {
  ReconnectTunnel(this.localPort);
  @override
  final int localPort;
  bool closed = false;
  @override
  Future<int> start(int remotePort) async => localPort;
  @override
  Future<void> close() async => closed = true;
}

class HealthClient extends OpencodeClient {
  HealthClient(int port) : super(baseUrl: Uri.parse('http://127.0.0.1:$port'));
  bool fail = false;
  int checks = 0;
  Future<OpencodeHealth>? pending;
  @override
  Future<OpencodeHealth> health() async {
    checks++;
    if (pending case final result?) return result;
    if (fail) throw const SocketException('Health unavailable');
    return const OpencodeHealth(healthy: true, version: '1.19.6');
  }
}

Future<void> flush() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  const serverId = 'server';
  late ProviderContainer container;
  late ConnectionManager manager;
  late ReconnectConnector connector;
  late FakeSecureStore store;
  late List<ReconnectTunnel> tunnels;
  late List<HealthClient> clients;
  late List<int> retries;
  late List<String?> binaries;
  Completer<OpencodeConnection>? gate;

  ServerConnection state([String id = serverId]) =>
      container.read(connectionManagerProvider)[id]!;

  setUp(() async {
    connector = ReconnectConnector();
    store = FakeSecureStore();
    tunnels = [];
    clients = [];
    retries = [];
    binaries = [];
    gate = null;
    Future<OpencodeConnection> open() async {
      final tunnel = ReconnectTunnel(12000 + tunnels.length);
      tunnels.add(tunnel);
      final client = HealthClient(tunnel.localPort);
      clients.add(client);
      final opened = OpencodeConnection(
        tunnel: tunnel,
        client: client,
        version: '1.19.6',
        binaryPath: '/known/opencode',
      );
      return gate?.future ?? opened;
    }

    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        sshConnectorProvider.overrideWithValue(connector),
        reconnectDelayProvider.overrideWithValue((attempt) {
          retries.add(attempt);
          return const Duration(hours: 1);
        }),
        openOpencodeProvider.overrideWithValue(
          (ssh, {onStage, options}) => open(),
        ),
        reopenOpencodeProvider.overrideWithValue((
          ssh, {
          knownBinary,
          onStage,
          options,
        }) {
          binaries.add(knownBinary);
          return open();
        }),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(id: serverId, hostKeyFingerprint: testFingerprint),
          secret: testPasswordSecret,
        );
    manager = container.read(connectionManagerProvider.notifier);
  });

  test('confirmed forwarding failure races the read path without reopening clients', () async {
    await manager.connect(serverId);
    await flush();
    final connection = manager.sshFor(serverId)! as DualSshConnection;
    final urgent = connection.urgent.active!;
    final bulk = connection.bulk.active!;
    final client = manager.clientFor(serverId);
    manager.repairHttpPath(serverId);
    await flush();
    expect(connection.urgent.active, same(urgent));
    expect(connection.bulk.active, isNot(same(bulk)));
    expect(connector.calls, 3);
    expect(manager.clientFor(serverId), same(client));
    expect(clients, hasLength(1));
    expect(tunnels.single.closed, isFalse);
    expect(state().status, ConnectionStatus.ready);
  });

  test(
    'SSH closure replaces just its path and retains clients, URL and tunnel',
    () async {
      await manager.connect(serverId);
      final oldUrl = manager.clientFor(serverId)!.baseUrl;
      await flush();
      final routes = manager.sshFor(serverId)! as DualSshConnection;
      final bulk = routes.bulk.active;
      connector.sockets.first.ended.completeError(StateError('Socket closed'));
      await flush();
      expect(state().status, ConnectionStatus.ready);
      expect(state().reconnectAttempt, 0);
      expect(state().nextRetryAt, isNull);
      expect(state().lastError, isNull);
      expect(manager.clientFor(serverId)!.baseUrl, oldUrl);
      expect(tunnels.first.closed, isFalse);
      expect(routes.bulk.active, same(bulk));
      manager.retryNow(serverId);
      await flush();
      expect(state().status, ConnectionStatus.ready);
      expect(state().reconnectAttempt, 0);
      expect(state().lastError, isNull);
      expect(manager.clientFor(serverId)!.baseUrl, oldUrl);
      expect(binaries, isEmpty);
      connector.sockets.last.ended.complete();
      await flush();
      expect(state().reconnectAttempt, 0);
      expect(retries, isEmpty);
      expect(connector.calls, 4);
    },
  );

  test(
    'failed replacement and SSE reports preserve state before silence deadline',
    () async {
      await manager.connect(serverId);
      connector.failures = 2;
      connector.sockets.first.ended.complete();
      manager.reportSseFailure(serverId);
      manager.reportSseFailure(serverId);
      await flush();
      expect(retries, isEmpty);
      expect(state().status, ConnectionStatus.ready);
      expect(state().lostPaths, isEmpty);
      expect(tunnels.single.closed, isFalse);
      expect(connector.calls, 3);
    },
  );

  test(
    'network changes immediately race both paths and retain the HTTP client',
    () async {
      await manager.connect(serverId);
      manager.networkChanged([ConnectivityResult.wifi]);
      await flush();
      expect(clients.single.checks, 0);
      manager.networkChanged([ConnectivityResult.wifi]);
      await flush();
      expect(clients.single.checks, 0);
      final client = manager.clientFor(serverId);
      // A socket that still answers is kept across a connectivity change.
      manager.networkChanged([ConnectivityResult.mobile]);
      await manager.checkHealth(serverId);
      await flush();
      expect(connector.calls, 2);
      expect(state().status, ConnectionStatus.ready);
      void breakSockets() {
        for (final socket in connector.sockets) {
          socket.onPing = () async =>
              throw const SocketException('old network');
        }
      }

      breakSockets();
      manager.networkChanged([ConnectivityResult.none]);
      await flush();
      expect(connector.calls, 2);
      manager.networkChanged([ConnectivityResult.wifi]);
      await flush();
      expect(connector.calls, 4);
      breakSockets();
      manager.networkChanged([ConnectivityResult.mobile]);
      await flush();
      expect(connector.calls, 6);
      expect(manager.clientFor(serverId), same(client));
      expect(state().status, ConnectionStatus.ready);
    },
  );

  test(
    'concurrent SSE failures share one successful probe and preserve SSH',
    () async {
      await manager.connect(serverId);
      final pending = Completer<OpencodeHealth>();
      clients.single.pending = pending.future;
      for (var i = 0; i < 20; i++) {
        manager.reportSseFailure(serverId);
      }
      await flush();
      expect(clients.single.checks, 1);
      expect(state().status, ConnectionStatus.ready);
      pending.complete(const OpencodeHealth(healthy: true, version: '1.19.6'));
      await manager.checkHealth(serverId);
      expect(connector.calls, 2);
      expect(connector.sockets.first.closed, isFalse);
      expect(tunnels.single.closed, isFalse);
      expect(retries, isEmpty);
    },
  );

  test(
    'two HTTP failures with a successful independent SSH ping keep transport',
    () async {
      await manager.connect(serverId);
      clients.single.fail = true;
      await manager.checkHealth(serverId);
      expect(clients.single.checks, 2);
      expect(connector.sockets.first.pings, 1);
      expect(state().status, ConnectionStatus.ready);
      expect(connector.calls, 2);
      expect(retries, isEmpty);
    },
  );

  test(
    'failed SSH probes never replace transport before the silence deadline',
    () async {
      await manager.connect(serverId);
      clients.single.fail = true;
      final ssh = connector.sockets.first;
      ssh.onPing = () async => throw TimeoutException('busy timer or socket');
      for (var i = 0; i < 20; i++) {
        manager.reportSseFailure(serverId);
      }
      await manager.checkHealth(serverId);
      expect(clients.single.checks, 2);
      expect(ssh.pings, 2);
      expect(state().status, ConnectionStatus.ready);
      expect(retries, isEmpty);
      manager.retryNow(serverId);
      await flush();
      expect(connector.calls, 2);
      expect(state().status, ConnectionStatus.ready);
    },
  );

  test(
    'late first SSH ping does not invalidate a successful fresh ping',
    () async {
      await manager.connect(serverId);
      clients.single.fail = true;
      final ssh = connector.sockets.first;
      ssh.onPing = () async {
        if (ssh.pings == 1) throw TimeoutException('delayed main isolate');
      };
      await manager.checkHealth(serverId);
      expect(ssh.pings, 2);
      expect(state().status, ConnectionStatus.ready);
      expect(retries, isEmpty);
    },
  );

  test(
    'probe the reported bridge first, then preserve a live opencode backend',
    () async {
      await manager.connect(serverId);
      var bridgeProbes = 0;
      final unregister = manager.registerHealthProbe(
        serverId,
        'rc-bridge',
        () async {
          bridgeProbes++;
          throw const SocketException('bridge is down');
        },
      );
      await manager.checkHealth(serverId, backend: 'rc-bridge');
      expect(bridgeProbes, 2);
      expect(clients.single.checks, 1);
      expect(connector.sockets.first.pings, 0);
      expect(state().status, ConnectionStatus.ready);
      unregister();
    },
  );

  test(
    'foreground checks the recovered path without reopening HTTP clients',
    () async {
      await manager.connect(serverId);
      connector.sockets.first.ended.complete();
      await flush();
      expect(connector.calls, 3);
      await manager.checkAllHealth();
      await flush();
      expect(connector.calls, 3);
      expect(state().status, ConnectionStatus.ready);
    },
  );

  test('bridge-only server probes its own tunnel without needing an opencode client', () async {
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: serverId,
            hostKeyFingerprint: testFingerprint,
          ).withBackends({AgentBackendId.claude}),
        );
    final bridgeContainer = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        sshConnectorProvider.overrideWithValue(connector),
        agentBackendsProvider.overrideWithValue({
          AgentBackendId.claude: const _BridgeOnlyBackend(),
        }),
      ],
    );
    addTearDown(bridgeContainer.dispose);
    final bridgeManager = bridgeContainer.read(
      connectionManagerProvider.notifier,
    );
    await bridgeManager.connect(serverId);
    expect(bridgeManager.clientFor(serverId), isNull);
    var probes = 0;
    var available = true;
    bridgeManager.registerHealthProbe(serverId, 'rc-bridge', () async {
      probes++;
      if (!available) throw const SocketException('bridge down');
    });
    await bridgeManager.checkHealth(serverId, backend: 'rc-bridge');
    expect(probes, 1);
    available = false;
    await bridgeManager.checkHealth(serverId, backend: 'rc-bridge');
    expect(probes, 3);
    expect(connector.sockets.first.pings, 1);
    expect(connector.sockets.first.closed, isFalse);
    expect(
      bridgeContainer.read(connectionManagerProvider)[serverId]!.status,
      ConnectionStatus.ready,
    );
    connector.sockets.first.ended.complete();
    await flush();
    available = true;
    bridgeManager.retryNow(serverId);
    await flush();
    expect(connector.calls, 3);
    var freshProbes = 0;
    bridgeManager.registerHealthProbe(serverId, 'rc-bridge', () async {
      freshProbes++;
    });
    await bridgeManager.checkHealth(serverId, backend: 'rc-bridge');
    expect(
      freshProbes,
      1,
      reason: 'A recovered bridge-only attempt must leave reconnect mode.',
    );
    expect(
      bridgeContainer
          .read(connectionManagerProvider)[serverId]!
          .reconnectAttempt,
      0,
    );
    await bridgeManager.disconnect(serverId);
  });

  test('manual disconnect cancels retry and ignores health/network/late SSH callbacks', () async {
    await manager.connect(serverId);
    manager.reportSseFailure(serverId);
    await manager.disconnect(serverId);
    manager.retryNow(serverId);
    manager.networkChanged([ConnectivityResult.none]);
    manager.networkChanged([ConnectivityResult.wifi]);
    await manager.checkAllHealth();
    await flush();
    expect(state().status, ConnectionStatus.idle);
    expect(connector.calls, 2);
    expect(manager.clientFor(serverId), isNull);
  });

  test('disconnect during a path race closes a late SSH result', () async {
    await manager.connect(serverId);
    connector.pending = Completer<SshConnection>();
    connector.sockets.first.ended.complete();
    await flush();
    await manager.disconnect(serverId);
    final late = FakeSshConnection();
    connector.pending!.complete(late);
    await flush();
    expect(tunnels.last.closed, isTrue);
    expect(late.closed, isTrue);
    expect(state().status, ConnectionStatus.idle);
    expect(connector.calls, 3);
  });

  test(
    'two healthy servers keep independent sockets/tunnels during one recovery',
    () async {
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(id: 'second', hostKeyFingerprint: testFingerprint),
            secret: testPasswordSecret,
          );
      await Future.wait([manager.connect(serverId), manager.connect('second')]);
      final unaffected = manager.clientFor('second');
      connector.sockets.first.ended.complete();
      await flush();
      expect(state().status, ConnectionStatus.ready);
      expect(state('second').status, ConnectionStatus.ready);
      expect(manager.clientFor('second'), same(unaffected));
      expect(tunnels.last.closed, isFalse);
      expect(connector.sockets.last.closed, isFalse);
      manager.retryNow(serverId);
      await flush();
      expect(state().status, ConnectionStatus.ready);
      expect(manager.clientFor('second'), same(unaffected));
    },
  );

  test('successful server IDs persist and startup connects only saved successful servers', () async {
    await manager.connect(serverId);
    await flush();
    final settings = await container.read(settingsControllerProvider.future);
    expect(settings.autoConnectOnLaunch, isTrue);
    expect(settings.lastConnectedServerIds, {serverId});
    await manager.disconnect(serverId);
    final restarted = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        connectionManagerProvider.overrideWith(() => StartupManager()),
      ],
    );
    addTearDown(restarted.dispose);
    final startup =
        restarted.read(connectionManagerProvider.notifier) as StartupManager;
    await startup.autoConnectSavedServers();
    expect(startup.ids, [serverId]);
    await startup.autoConnectSavedServers();
    expect(startup.ids, [serverId]);
  });

  test('startup honors disabled setting and a manual disconnect while storage loads', () async {
    store.values[SettingsController.storageKey] = const AppSettings(
      autoConnectOnLaunch: false,
      lastConnectedServerIds: {serverId},
    ).encode();
    await manager.autoConnectSavedServers();
    await flush();
    expect(connector.calls, 0);
  });
}

class StartupManager extends ConnectionManager {
  final ids = <String>[];
  @override
  Future<void> connect(String serverId) async => ids.add(serverId);
}
