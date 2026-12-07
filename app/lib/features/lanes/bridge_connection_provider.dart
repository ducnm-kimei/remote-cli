import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend.dart';
import '../../core/bridge/bootstrap.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/ssh/ssh_connector.dart';
import '../../core/storage/secure_store.dart';
import 'claude_accounts.dart';
import '../chat/terminal_session_confirmation.dart';

final openBridgeProvider =
    Provider<Future<RcBridgeConnection> Function(SshConnection, String)>((ref) {
      final store = ref.watch(secureStoreProvider);
      return (ssh, serverId) => RcBridgeBootstrap(
        ssh,
        secureStore: store,
        serverId: serverId,
      ).connect();
    }, retry: (count, error) => null);

class BridgeBackends {
  BridgeBackends(this.connection, this.clients);
  final RcBridgeConnection connection;
  final Map<AgentBackendId, BridgeSessionClient> clients;
}

class BridgeInfoPolling {
  const BridgeInfoPolling({
    this.timeout = const Duration(seconds: 35),
    this.interval = const Duration(seconds: 2),
  });

  final Duration timeout;
  final Duration interval;
}

final bridgeInfoPollingProvider = Provider<BridgeInfoPolling>(
  (ref) => const BridgeInfoPolling(),
);

// Adding a CLI refreshes adapters, but keeps the active tunnel and sessions.
final bridgeTransportProvider =
    FutureProvider.family<RcBridgeConnection?, String>((ref, serverId) async {
      final manager = ref.read(connectionManagerProvider.notifier);
      final ssh = ref.watch(
        connectionManagerProvider.select((states) {
          return states[serverId]?.status == ConnectionStatus.ready
              ? manager.sshFor(serverId)
              : null;
        }),
      );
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
      return connection;
    }, retry: (count, error) => null);

final bridgeBackendsProvider = FutureProvider.family<BridgeBackends?, String>((
  ref,
  serverId,
) async {
  final config = ref.watch(
    connectionManagerProvider.select((states) {
      final state = states[serverId];
      bool available(AgentBackendId id) =>
          state?.enabledBackends.contains(id) == true &&
          !const {
            AgentAvailability.missing,
            AgentAvailability.installing,
            AgentAvailability.failed,
          }.contains(state?.backends[id]?.availability);
      return (
        state?.status == ConnectionStatus.ready,
        available(AgentBackendId.claude),
        available(AgentBackendId.antigravity),
        state?.enabledBackends.contains(AgentBackendId.opencode) == true,
      );
    }),
  );
  if (!config.$1 || (!config.$2 && !config.$3 && !config.$4)) return null;
  final backends = ref.read(connectionManagerProvider)[serverId]?.backends;
  final expected = {
    for (final id in [
      if (config.$2) AgentBackendId.claude,
      if (config.$3) AgentBackendId.antigravity,
    ])
      if (backends?[id]?.installed == true) id.name,
  };
  final connection = await ref.watch(bridgeTransportProvider(serverId).future);
  if (connection == null || !ref.mounted) return null;
  var info = connection.info;
  final polling = ref.read(bridgeInfoPollingProvider);
  if (info.backends.any((backend) => backend.discoveryPending)) {
    try {
      info = await connection.client.info();
    } catch (_) {
      // Keep metadata already received through this healthy shared transport.
    }
    if (!ref.mounted) return null;
  }
  // The daemon caches discovery for 30 seconds. Newly installed CLIs can be
  // absent from its first response; refresh without restarting the daemon.
  final discovery = Stopwatch()..start();
  while (ref.mounted &&
      discovery.elapsed < polling.timeout &&
      expected.any(
        (id) => !info.backends.any((item) => item.id == id && item.installed),
      )) {
    final remaining = polling.timeout - discovery.elapsed;
    await Future<void>.delayed(
      polling.interval < remaining ? polling.interval : remaining,
    );
    if (!ref.mounted) return null;
    final requestTimeout = polling.timeout - discovery.elapsed;
    if (requestTimeout <= Duration.zero) break;
    try {
      info = await connection.client.info().timeout(requestTimeout);
    } catch (_) {
      // Keep the latest successful discovery and retry until the deadline.
    }
  }
  if (!ref.mounted) return null;
  if (info.backends.any((backend) => backend.discoveryPending)) {
    // Publish ready adapters immediately. Refresh pending capability discovery
    // without replacing the transport or blocking Claude on another CLI.
    final timer = Timer(polling.interval, () {
      if (ref.mounted) ref.invalidateSelf();
    });
    ref.onDispose(timer.cancel);
  }
  final clients = <AgentBackendId, BridgeSessionClient>{};
  for (final id in [
    if (config.$2) AgentBackendId.claude,
    if (config.$3) AgentBackendId.antigravity,
  ]) {
    final backendInfo = info.backends
        .where((item) => item.id == id.name && item.installed)
        .firstOrNull;
    if (backendInfo == null) continue;
    if (id == AgentBackendId.antigravity && backendInfo.discoveryPending) {
      continue;
    }
    final client = BridgeSessionClient(connection.client, id, backendInfo);
    client.confirmActiveSend = (sessionId) async {
      if (!ref.mounted) return false;
      if (client.confirmationLiveKind != 'headless') {
        return ref.read(
          id == AgentBackendId.claude
              ? terminalTakeoverConfirmationProvider
              : activeSessionConfirmationProvider,
        )(sessionId);
      }
      return ref.read(workflowSessionConfirmationProvider)(sessionId);
    };
    if (client.capabilities.sessions) clients[id] = client;
  }
  return BridgeBackends(connection, clients);
}, retry: (count, error) => null);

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
