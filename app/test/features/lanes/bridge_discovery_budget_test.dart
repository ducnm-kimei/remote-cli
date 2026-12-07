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
  bool claudePending = false;
  bool imageInput = false;
  bool fail = false;
  Completer<BridgeInfo>? held;

  BridgeInfo get metadata => BridgeInfo.fromJson({
    'version': '1.3.0',
    'pid': 1,
    'backends': [
      {
        'id': 'claude',
        'installed': true,
        'discoveryPending': claudePending,
        'capabilities': {'sessions': true, 'prompt': true, 'permissions': true},
      },
      {
        'id': 'antigravity',
        'installed': true,
        'discoveryPending': pending,
        'capabilities': {
          'sessions': true,
          'prompt': true,
          'imageInput': imageInput,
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
        if (tick == 2) container.invalidate(bridgeBackendsProvider('s'));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(
        container
            .read(bridgeBackendsProvider('s'))
            .requireValue!
            .discoveryTimedOut,
        mode != 'disabled',
        reason: 'A mid-round rebuild must keep the original deadline',
      );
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
      final settled = container.read(bridgeBackendsProvider('s')).asData?.value;
      expect(settled, isNotNull);
      if (mode == 'disabled') {
        // A disabled backend must not surface as a pending/usable adapter.
        expect(settled!.clients[AgentBackendId.antigravity], isNull);
        expect(settled.pendingBackends, isEmpty);
      } else {
        // Ready adapters publish while the secondary discovery is still open.
        expect(settled!.pendingBackends, contains(AgentBackendId.antigravity));
        expect(settled.clients[AgentBackendId.claude], isNotNull);
        // An external rebuild (e.g. after a CLI install) keeps this round's
        // deadline: no new discovery is started after expiry.
        final frozen = wire.reads;
        container.invalidate(bridgeBackendsProvider('s'));
        for (var tick = 0; tick < 8; tick++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(
          wire.reads,
          frozen,
          reason: 'Rebuilds must not reset the shared deadline',
        );
        // The secondary backend stays unpublished until its discovery proves it.
        expect(settled.clients[AgentBackendId.antigravity], isNull);
        // The rebuild re-published the exact same Claude adapter.
        expect(adapters, hasLength(1));
      }
      if (mode != 'disabled') {
        wire.pending = false;
        wire.imageInput = true;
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

  testWidgets(
    'warm adapters keep images until verified discovery replaces them',
    (tester) async {
      final wire = _DiscoveryWire()
        ..pending = false
        ..imageInput = true
        ..claudePending = true;
      final tunnel = FakeBridgeForwarder(1);
      final manager = FakeConnectionManager({
        's': const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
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
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Consumer(
            builder: (context, ref, _) {
              ref.watch(bridgeBackendsProvider('s'));
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pump();
      final initial = container.read(bridgeBackendsProvider('s')).requireValue!;
      final antigravity = initial.clients[AgentBackendId.antigravity]!;
      expect(antigravity.capabilities.imageInput, isTrue);

      // Another metadata probe keeps polling while a warm Antigravity discovery
      // starts. Neither its existing adapter nor its verified images may vanish.
      wire.pending = true;
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump();
      expect(wire.reads, 1);
      final pending = container.read(bridgeBackendsProvider('s')).requireValue!;
      expect(pending.pendingBackends, {
        AgentBackendId.claude,
        AgentBackendId.antigravity,
      });
      expect(pending.clients[AgentBackendId.antigravity], same(antigravity));
      expect(antigravity.capabilities.imageInput, isTrue);
      expect(
        pending.clients[AgentBackendId.claude],
        same(initial.clients[AgentBackendId.claude]),
      );

      wire
        ..pending = false
        ..claudePending = false
        ..imageInput = false;
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump();
      final verified = container
          .read(bridgeBackendsProvider('s'))
          .requireValue!;
      expect(verified.pendingBackends, isEmpty);
      expect(
        verified.clients[AgentBackendId.antigravity],
        isNot(same(antigravity)),
      );
      expect(
        verified.clients[AgentBackendId.antigravity]!.capabilities.imageInput,
        isFalse,
      );
      expect(
        verified.clients[AgentBackendId.claude],
        same(initial.clients[AgentBackendId.claude]),
      );

      manager.emit(
        's',
        const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {AgentBackendId.claude},
        ),
      );
      await tester.pump();
      final disabled = container
          .read(bridgeBackendsProvider('s'))
          .requireValue!;
      expect(disabled.clients.keys, {AgentBackendId.claude});
      expect(disabled.pendingBackends, isEmpty);
      expect(opens, 1);
      expect(tunnel.closed, isFalse);
      expect(manager.disconnectCalls, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
}
