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

void main() {
  const ready = ServerConnection(
    status: ConnectionStatus.ready,
    enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
  );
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

  test('disabled backend never opens bridge; late bootstrap closes after disconnect', () async {
    final fake = FakeBridge();
    await fake.start();
    final tunnel = _Tunnel();
    final gate = Completer<RcBridgeConnection>();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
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
}
