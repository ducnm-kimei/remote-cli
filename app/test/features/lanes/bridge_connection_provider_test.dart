import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';

import '../../support/fake_bridge.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_ssh.dart';

class _Tunnel implements PortForwarder {
  bool closed = false;
  @override
  int get localPort => 1;
  @override
  Future<int> start(int remotePort) async => localPort;
  @override
  Future<void> close() async {
    closed = true;
  }
}

class _MutableBridge extends FakeBridge {
  bool antigravityInstalled = false;
  int cachedReads = 0;

  bool get _installed {
    if (cachedReads > 0) {
      cachedReads--;
      return false;
    }
    return antigravityInstalled;
  }

  @override
  Map<String, dynamic> get info => {
    ...super.info,
    'backends': [
      ...(super.info['backends'] as List),
      if (_installed)
        {
          'id': 'antigravity',
          'installed': true,
          'loggedIn': true,
          'capabilities': {'sessions': true, 'prompt': true},
        },
    ],
  };
}

class _DiscoveringBridge extends FakeBridge {
  bool discoveryPending = true;

  @override
  Map<String, dynamic> get info => {
    ...super.info,
    'backends': [
      ...(super.info['backends'] as List),
      {
        'id': 'antigravity',
        'installed': true,
        'discoveryPending': discoveryPending,
        'capabilities': {
          'sessions': true,
          'prompt': true,
          'imageInput': !discoveryPending,
          'permissions': !discoveryPending,
        },
      },
    ],
  };
}

class _CodexBridge extends FakeBridge {
  _CodexBridge(this.includeCodex);
  final bool includeCodex;
  bool installing = false;

  @override
  Map<String, dynamic> get info => {
    ...super.info,
    'backends': [
      ...(super.info['backends'] as List),
      if (includeCodex)
        {
          'id': 'codex',
          'installed': true,
          'loggedIn': true,
          if (installing) ...{
            'discoveryPending': true,
            'recoveryStatus': 'installing',
          },
          'capabilities': {
            'sessions': !installing,
            'prompt': !installing,
            'protocol': 'app-server-v2-0.161.0',
          },
        },
    ],
  };
}

Map<String, dynamic> _infoWithoutAntigravity(_MutableBridge fake) {
  final info = fake.info;
  return {
    ...info,
    'backends': (info['backends'] as List)
        .where((backend) => (backend as Map)['id'] != 'antigravity')
        .toList(),
  };
}

void main() {
  test(
    'Codex recovery refreshes the same transport after discovery times out',
    () async {
      final fake = _CodexBridge(true)..installing = true;
      await fake.start();
      addTearDown(fake.close);
      final tunnel = _Tunnel();
      final manager = FakeConnectionManager({
        'server': const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {AgentBackendId.claude, AgentBackendId.codex},
        ),
      })..sshConnections['server'] = FakeSshConnection();
      var elapsed = Duration.zero;
      var opens = 0;
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          openBridgeProvider.overrideWithValue((_, _) async {
            opens++;
            return RcBridgeConnection(
              fake.client,
              tunnel,
              BridgeInfo.fromJson(fake.info),
            );
          }),
          bridgeInfoPollingProvider.overrideWithValue(
            BridgeInfoPolling(
              interval: const Duration(milliseconds: 10),
              now: () => elapsed,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final provider = bridgeBackendsProvider('server');
      final completed = Completer<BridgeBackends>();
      final subscription = container.listen(provider, (_, next) {
        final value = next.asData?.value;
        if (value != null &&
            value.clients.containsKey(AgentBackendId.codex) &&
            !completed.isCompleted) {
          completed.complete(value);
        }
      });
      addTearDown(subscription.close);
      final first = (await container.read(provider.future))!;
      expect(first.clients.keys, {AgentBackendId.claude});
      elapsed = const Duration(seconds: 40);
      // Let at least one pending response arrive past the ordinary deadline.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(completed.isCompleted, isFalse);
      fake.installing = false;
      final result = await completed.future.timeout(const Duration(seconds: 2));
      expect(result.connection, same(first.connection));
      expect(opens, 1);
      expect(tunnel.closed, isFalse);
    },
  );

  for (final includeCodex in [false, true]) {
    test(
      'Codex discovery is additive and keeps the same bridge; includeCodex=$includeCodex',
      () async {
        final fake = _CodexBridge(includeCodex);
        await fake.start();
        addTearDown(fake.close);
        final tunnel = _Tunnel();
        final manager = FakeConnectionManager({
          'server': const ServerConnection(
            status: ConnectionStatus.ready,
            enabledBackends: {AgentBackendId.claude, AgentBackendId.codex},
            backends: {
              AgentBackendId.claude: AgentBackendState(
                availability: AgentAvailability.installed,
                binary: '/remote/claude',
              ),
              AgentBackendId.codex: AgentBackendState(
                availability: AgentAvailability.installed,
                binary: '/remote/codex',
              ),
            },
          ),
        })..sshConnections['server'] = FakeSshConnection();
        var opens = 0;
        final container = ProviderContainer(
          overrides: [
            connectionManagerProvider.overrideWith(() => manager),
            openBridgeProvider.overrideWithValue((_, _) async {
              opens++;
              return RcBridgeConnection(
                fake.client,
                tunnel,
                BridgeInfo.fromJson(fake.info),
              );
            }),
            bridgeInfoPollingProvider.overrideWithValue(
              const BridgeInfoPolling(timeout: Duration.zero),
            ),
          ],
        );
        addTearDown(container.dispose);
        final result = await container.read(
          bridgeBackendsProvider('server').future,
        );
        expect(result!.clients.keys.toSet(), {
          AgentBackendId.claude,
          if (includeCodex) AgentBackendId.codex,
        });
        expect(result.pendingBackends, {
          if (!includeCodex) AgentBackendId.codex,
        });
        expect(container.read(controllableBackendsProvider('server')), {
          AgentBackendId.claude,
          if (includeCodex) AgentBackendId.codex,
        });
        expect(opens, 1);
        expect(tunnel.closed, isFalse);
        expect(manager.disconnectCalls, isEmpty);
      },
    );
  }
  const ready = ServerConnection(
    status: ConnectionStatus.ready,
    enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
  );
  test('pending backend metadata keeps Claude usable and later updates capability on the same tunnel', () async {
    final fake = _DiscoveringBridge();
    await fake.start();
    final tunnel = _Tunnel();
    final manager = FakeConnectionManager({'server': ready})
      ..sshConnections['server'] = FakeSshConnection();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        bridgeInfoPollingProvider.overrideWithValue(
          const BridgeInfoPolling(interval: Duration(milliseconds: 10)),
        ),
        openBridgeProvider.overrideWithValue((_, _) async {
          opens++;
          return RcBridgeConnection(
            fake.client,
            tunnel,
            BridgeInfo.fromJson(fake.info),
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(fake.close);
    final completed = Completer<BridgeBackends>();
    final subscription = container.listen(bridgeBackendsProvider('server'), (
      _,
      next,
    ) {
      final value = next.asData?.value;
      if (value?.clients[AgentBackendId.antigravity]?.capabilities.imageInput ==
              true &&
          !completed.isCompleted) {
        completed.complete(value!);
      }
    });
    addTearDown(subscription.close);
    final initial = await container.read(
      bridgeBackendsProvider('server').future,
    );
    expect(initial!.clients.keys, {AgentBackendId.claude});
    fake.discoveryPending = false;
    final updated = await completed.future.timeout(const Duration(seconds: 2));
    expect(
      updated.clients[AgentBackendId.antigravity]!.capabilities.permissions,
      isTrue,
    );
    expect(updated.connection, same(initial.connection));
    expect(
      updated.clients[AgentBackendId.claude],
      same(initial.clients[AgentBackendId.claude]),
    );
    expect(opens, 1);
    expect(tunnel.closed, isFalse);
    expect(manager.disconnectCalls, isEmpty);
  });
  test('enabled bridge backends share one bootstrap and tunnel; disconnect closes it', () async {
    final fake = FakeBridge();
    await fake.start();
    final tunnel = _Tunnel();
    final manager = FakeConnectionManager({'server': ready})
      ..sshConnections['server'] = FakeSshConnection();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue((ssh, serverId) async {
          expect(serverId, 'server');
          opens++;
          return RcBridgeConnection(
            fake.client,
            tunnel,
            BridgeInfo.fromJson(fake.info),
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(fake.close);
    final result = await container.read(
      bridgeBackendsProvider('server').future,
    );
    expect(result!.clients.keys, {AgentBackendId.claude});
    expect(opens, 1);
    expect(
      container.read(controllableBackendsProvider('server')),
      contains(AgentBackendId.claude),
    );
    manager.emit('server', const ServerConnection());
    expect(
      await container.read(bridgeBackendsProvider('server').future),
      isNull,
    );
    await Future<void>.delayed(Duration.zero);
    expect(tunnel.closed, isTrue);
  });

  test('no selected backend never opens bridge; late bootstrap closes after disconnect', () async {
    final fake = FakeBridge();
    await fake.start();
    final tunnel = _Tunnel();
    final gate = Completer<RcBridgeConnection>();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {},
      ),
    })..sshConnections['server'] = FakeSshConnection();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue((ssh, serverId) {
          opens++;
          return gate.future;
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(fake.close);
    expect(
      await container.read(bridgeBackendsProvider('server').future),
      isNull,
    );
    expect(opens, 0);
    manager.emit('server', ready);
    final pending = container.read(bridgeBackendsProvider('server').future);
    unawaited(pending.then<void>((_) {}, onError: (Object _) {}));
    expect(opens, 1);
    manager.emit('server', const ServerConnection());
    await container.read(bridgeBackendsProvider('server').future);
    gate.complete(
      RcBridgeConnection(fake.client, tunnel, BridgeInfo.fromJson(fake.info)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(tunnel.closed, isTrue);
  });

  test('opencode-only connection opens shared process discovery without Claude or agy adapters', () async {
    final fake = FakeBridge();
    await fake.start();
    final tunnel = _Tunnel();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    })..sshConnections['server'] = FakeSshConnection();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue((_, _) async {
          opens++;
          return RcBridgeConnection(
            fake.client,
            tunnel,
            BridgeInfo.fromJson(fake.info),
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(fake.close);
    final discovery = await container.read(
      bridgeBackendsProvider('server').future,
    );
    expect(discovery, isNotNull);
    expect(discovery!.clients, isEmpty);
    expect(opens, 1);
  });

  test('installing an additional backend refreshes info and keeps the active bridge tunnel', () async {
    final fake = _MutableBridge();
    await fake.start();
    final tunnel = _Tunnel();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.claude},
      ),
    })..sshConnections['server'] = FakeSshConnection();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue((ssh, serverId) async {
          opens++;
          return RcBridgeConnection(
            fake.client,
            tunnel,
            BridgeInfo.fromJson(fake.info),
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(fake.close);
    final first = await container.read(bridgeBackendsProvider('server').future);
    expect(first!.clients.keys, {AgentBackendId.claude});
    manager.emit(
      'server',
      const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
        backends: {
          AgentBackendId.antigravity: AgentBackendState(
            availability: AgentAvailability.installing,
          ),
        },
      ),
    );
    final installing = await container.read(
      bridgeBackendsProvider('server').future,
    );
    expect(installing!.connection, same(first.connection));
    expect(tunnel.closed, isFalse);
    fake.antigravityInstalled = true;
    fake.cachedReads = 1;
    manager.emit(
      'server',
      const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
        backends: {
          AgentBackendId.antigravity: AgentBackendState(
            availability: AgentAvailability.installed,
            binary: '/remote/agy',
          ),
        },
      ),
    );
    final added = await container.read(bridgeBackendsProvider('server').future);
    expect(added!.clients.keys, {
      AgentBackendId.claude,
      AgentBackendId.antigravity,
    });
    expect(added.connection, same(first.connection));
    expect(opens, 1);
    expect(tunnel.closed, isFalse);
    manager.emit('server', const ServerConnection());
    await container.read(bridgeBackendsProvider('server').future);
    await Future<void>.delayed(Duration.zero);
    expect(tunnel.closed, isTrue);
  });

  test(
    'retries transient info errors and uses the successful discovery',
    () async {
      final fake = _MutableBridge()
        ..antigravityInstalled = true
        ..infoFailures = 1;
      await fake.start();
      final tunnel = _Tunnel();
      final manager = FakeConnectionManager({
        'server': const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
          backends: {
            AgentBackendId.antigravity: AgentBackendState(
              availability: AgentAvailability.installed,
              binary: '/remote/agy',
            ),
          },
        ),
      })..sshConnections['server'] = FakeSshConnection();
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          bridgeInfoPollingProvider.overrideWithValue(
            const BridgeInfoPolling(
              timeout: Duration(milliseconds: 300),
              interval: Duration(milliseconds: 10),
            ),
          ),
          openBridgeProvider.overrideWithValue((ssh, serverId) async {
            return RcBridgeConnection(
              fake.client,
              tunnel,
              BridgeInfo.fromJson(_infoWithoutAntigravity(fake)),
            );
          }),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(fake.close);

      final result = await container.read(
        bridgeBackendsProvider('server').future,
      );

      expect(result!.clients.keys, {
        AgentBackendId.claude,
        AgentBackendId.antigravity,
      });
      expect(fake.infoFailures, 0);
      expect(
        fake.requests.where((request) => request == 'GET /info').length,
        2,
      );
      expect(tunnel.closed, isFalse);
    },
  );

  test(
    'uses the latest available bridge info when polling reaches its deadline',
    () async {
      final fake = _MutableBridge()
        ..antigravityInstalled = true
        ..infoFailures = 100;
      await fake.start();
      final tunnel = _Tunnel();
      final manager = FakeConnectionManager({
        'server': const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
          backends: {
            AgentBackendId.antigravity: AgentBackendState(
              availability: AgentAvailability.installed,
              binary: '/remote/agy',
            ),
          },
        ),
      })..sshConnections['server'] = FakeSshConnection();
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          bridgeInfoPollingProvider.overrideWithValue(
            const BridgeInfoPolling(
              timeout: Duration(milliseconds: 35),
              interval: Duration(milliseconds: 5),
            ),
          ),
          openBridgeProvider.overrideWithValue((ssh, serverId) async {
            return RcBridgeConnection(
              fake.client,
              tunnel,
              BridgeInfo.fromJson(_infoWithoutAntigravity(fake)),
            );
          }),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(fake.close);

      final result = await container.read(
        bridgeBackendsProvider('server').future,
      );

      expect(result!.clients.keys, {AgentBackendId.claude});
      expect(fake.infoFailures, lessThan(100));
      expect(tunnel.closed, isFalse);
    },
  );
}
