import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';

import '../../core/bridge/bootstrap_test.dart' show FakeBridgeForwarder;
import '../../support/fake_connection_manager.dart';
import '../../support/fake_ssh.dart';

class _DiscoveryWire extends RcBridgeClient {
  _DiscoveryWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  int reads = 0;
  bool pending = true;
  bool fail = false;
  Completer<BridgeInfo>? held;

  BridgeInfo get metadata => BridgeInfo.fromJson({
    'version': '1.3.0',
    'pid': 1,
    'backends': [
      {
        'id': 'claude',
        'installed': true,
        'capabilities': {'sessions': true, 'prompt': true, 'permissions': true},
      },
      {
        'id': 'antigravity',
        'installed': true,
        'discoveryPending': pending,
        'capabilities': {
          'sessions': true,
          'prompt': true,
          'imageInput': !pending,
        },
      },
    ],
  });

  @override
  Future<BridgeInfo> info({bool checkAuth = false}) async {
    expect(checkAuth, isFalse);
    reads++;
    if (held != null) return held!.future;
    if (fail) throw const RcBridgeException('temporary', 'Fixture unavailable');
    return metadata;
  }
}

void main() {
  for (final mode in ['pending', 'error', 'disabled', 'held']) {
    testWidgets('discovery budget persists across rebuilds: $mode', (
      tester,
    ) async {
      final wire = _DiscoveryWire()..fail = mode == 'error';
      if (mode == 'held') wire.held = Completer<BridgeInfo>();
      final tunnel = FakeBridgeForwarder(1);
      final manager = FakeConnectionManager({
        's': ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {
            AgentBackendId.claude,
            if (mode != 'disabled') AgentBackendId.antigravity,
          },
        ),
      })..sshConnections['s'] = FakeSshConnection();
      final origin = tester.binding.clock.now();
      var opens = 0;
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          bridgeInfoPollingProvider.overrideWithValue(
            BridgeInfoPolling(
              timeout: const Duration(milliseconds: 60),
              interval: const Duration(milliseconds: 10),
              now: () => tester.binding.clock.now().difference(origin),
            ),
          ),
          openBridgeProvider.overrideWithValue((_, _) async {
            opens++;
            return RcBridgeConnection(wire, tunnel, wire.metadata);
          }),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(wire.close);
      final adapters = <Object>{};
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Consumer(
            builder: (context, ref, _) {
              final backend = ref
                  .watch(bridgeBackendsProvider('s'))
                  .asData
                  ?.value;
              final claude = backend?.clients[AgentBackendId.claude];
              if (claude != null) adapters.add(claude);
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pump();
      for (var tick = 0; tick < 8; tick++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      final readsAtDeadline = wire.reads;
      for (var tick = 0; tick < 8; tick++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(
        wire.reads,
        readsAtDeadline,
        reason: 'Automatic polling must stop after the shared deadline',
      );
      expect(wire.reads, mode == 'disabled' ? 0 : inInclusiveRange(1, 6));
      expect(adapters, hasLength(1), reason: 'Keep the healthy Claude adapter');
      expect(opens, 1);
      expect(tunnel.closed, isFalse);
      expect(manager.disconnectCalls, isEmpty);
      if (mode != 'disabled') {
        wire.pending = false;
        wire.fail = false;
        if (wire.held != null) wire.held!.complete(wire.metadata);
        await tester.pump();
        final prior = container.read(bridgeBackendsProvider('s')).asData?.value;
        expect(prior!.discoveryTimedOut, isTrue);
        container.read(retryBridgeDiscoveryProvider('s'))();
        await tester.pump();
        await tester.pump();
        final retried = container
            .read(bridgeBackendsProvider('s'))
            .requireValue!;
        expect(retried.discoveryTimedOut, isFalse);
        expect(
          retried.clients[AgentBackendId.antigravity]!.capabilities.imageInput,
          isTrue,
        );
        expect(
          retried.clients[AgentBackendId.claude],
          same(prior.clients[AgentBackendId.claude]),
        );
        expect(
          wire.reads,
          mode == 'held' ? readsAtDeadline + 1 : greaterThan(readsAtDeadline),
        );
        expect(opens, 1);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }
}
