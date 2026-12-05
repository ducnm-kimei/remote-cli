import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../connection/connection_manager.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';
import 'cli_login.dart';

final cliLoginServiceProvider =
    Provider<CliLoginService Function(SshConnection)>(
      (ref) => CliLoginService.new,
    );

// Kept across routes: "Để sau" lasts for this SSH connection, not forever.
final cliAuthProvider =
    NotifierProvider.family<
      CliAuthController,
      Map<AgentBackendId, CliLoginState>,
      String
    >(CliAuthController.new);

class CliAuthController extends Notifier<Map<AgentBackendId, CliLoginState>> {
  CliAuthController(this.serverId);
  final String serverId;
  final _flows = <AgentBackendId, CliLoginFlow>{};
  SshConnection? _ssh;
  bool _disposed = false;

  @override
  Map<AgentBackendId, CliLoginState> build() {
    ref.listen(
      connectionManagerProvider.select((value) => value[serverId]),
      (_, connection) => _sync(connection),
    );
    ref.onDispose(() {
      _disposed = true;
      for (final flow in _flows.values) {
        flow.dispose();
      }
    });
    Future.microtask(() {
      if (!_disposed) _sync(ref.read(connectionManagerProvider)[serverId]);
    });
    return const {};
  }

  CliLoginFlow? flowFor(AgentBackendId id) => _flows[id];

  void _sync(ServerConnection? connection) {
    if (_disposed) return;
    final ssh = ref.read(connectionManagerProvider.notifier).sshFor(serverId);
    if (!identical(_ssh, ssh) ||
        connection?.status == ConnectionStatus.idle ||
        connection?.status == ConnectionStatus.reconnecting ||
        connection?.status == ConnectionStatus.failed) {
      for (final flow in _flows.values) {
        flow.dispose();
      }
      _flows.clear();
      _ssh = ssh;
      state = const {};
    }
    if (ssh == null ||
        connection?.status != ConnectionStatus.ready ||
        connection?.cliSetup == CliSetupPhase.preparing) {
      return;
    }
    final service = ref.read(cliLoginServiceProvider)(ssh);
    for (final id in _flows.keys.toList()) {
      if (!connection!.enabledBackends.contains(id) ||
          connection.backends[id]?.binary != _flows[id]!.binary) {
        _flows.remove(id)!.dispose();
        state = {...state}..remove(id);
      }
    }
    for (final id in connection!.enabledBackends) {
      if (id == AgentBackendId.opencode || _flows.containsKey(id)) continue;
      final backend = connection.backends[id];
      if (backend?.installed != true ||
          backend?.availability == AgentAvailability.failed) {
        continue;
      }
      final flow = CliLoginFlow(id, backend!.binary!, service);
      _flows[id] = flow;
      flow.addListener(() {
        if (!_disposed && identical(_flows[id], flow)) {
          state = {...state, id: flow.state};
        }
      });
      state = {...state, id: flow.state};
      unawaited(flow.check());
    }
  }
}
