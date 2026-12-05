import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend.dart';
import '../../core/agents/bridge_backend.dart';
import '../../core/bridge/bootstrap.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/ssh/ssh_connector.dart';
import '../../core/storage/secure_store.dart';

final openBridgeProvider =
    Provider<Future<RcBridgeConnection> Function(SshConnection, String)>((ref) {
      final store = ref.watch(secureStoreProvider);
      return (ssh, serverId) => RcBridgeBootstrap(
        ssh,
        secureStore: store,
        serverId: serverId,
      ).connect();
    });

class BridgeBackends {
  BridgeBackends(this.connection, this.clients);
  final RcBridgeConnection connection;
  final Map<AgentBackendId, BridgeSessionClient> clients;
}

// Retained alongside the server, even with no chat route. SSH identity changes
// replace both the tunnel and its stream; late bootstrap results are closed.
final bridgeBackendsProvider = FutureProvider.family<BridgeBackends?, String>((
  ref,
  serverId,
) async {
  final config = ref.watch(
    connectionManagerProvider.select((states) {
      final state = states[serverId];
      return (
        state?.status == ConnectionStatus.ready,
        state?.enabledBackends.contains(AgentBackendId.claude) ?? false,
        state?.enabledBackends.contains(AgentBackendId.antigravity) ?? false,
      );
    }),
  );
  if (!config.$1 || (!config.$2 && !config.$3)) return null;
  final ssh = ref.read(connectionManagerProvider.notifier).sshFor(serverId);
  if (ssh == null) return null;
  var disposed = false;
  RcBridgeConnection? opened;
  ref.onDispose(() {
    disposed = true;
    unawaited(opened?.close());
  });
  final connection = await ref.read(openBridgeProvider)(ssh, serverId);
  opened = connection;
  if (disposed) {
    await connection.close();
    return null;
  }
  final clients = <AgentBackendId, BridgeSessionClient>{};
  for (final backend in [
    if (config.$2) ClaudeBackend(openBridge: (_) async => connection),
    if (config.$3) AntigravityBackend(openBridge: (_) async => connection),
  ]) {
    if (!connection.info.backends.any(
      (info) => info.id == backend.id.name && info.installed,
    )) {
      continue;
    }
    final client = (await backend.open(ssh)).sessionClient;
    if (client.capabilities.sessions) clients[backend.id] = client;
  }
  return BridgeBackends(connection, clients);
});

final controllableBackendsProvider =
    Provider.family<Set<AgentBackendId>, String>((ref, serverId) {
      final connection = ref.watch(connectionManagerProvider)[serverId];
      final bridge = ref.watch(bridgeBackendsProvider(serverId)).asData?.value;
      return {
        ...?connection?.readyBackends,
        if (connection?.status == ConnectionStatus.ready && bridge != null)
          for (final entry in bridge.clients.entries)
            if (entry.value.capabilities.prompt) entry.key,
      };
    });
