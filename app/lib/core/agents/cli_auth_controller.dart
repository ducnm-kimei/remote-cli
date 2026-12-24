import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/lanes/bridge_connection_provider.dart';
import '../connection/connection_manager.dart';
import '../ssh/ssh_connector.dart';
import '../storage/secure_store.dart';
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
  bool _restored = false;
  final _remembered = <AgentBackendId>{};
  final _required = <AgentBackendId>{};
  final _authEvidence = <(AgentBackendId, String)>{};
  Future<void> _writes = Future.value();
  String get _storageKey => 'cli.auth.known.v1.$serverId';

  @override
  Map<AgentBackendId, CliLoginState> build() {
    ref.listen(
      connectionManagerProvider.select((value) => value[serverId]),
      (_, connection) => _sync(connection),
    );
    // A status check can finish "unknown" before the bridge transport is ready.
    // Recheck it once the bridge becomes available instead of requiring a tap.
    ref.listen(bridgeTransportProvider(serverId), (_, next) {
      if (_disposed || !next.hasValue || next.value == null) return;
      for (final flow in _flows.values) {
        if (flow.state.phase == CliLoginPhase.unknown ||
            flow.state.phase == CliLoginPhase.failed) {
          unawaited(flow.check().catchError((Object _) {}));
        }
      }
    });
    ref.onDispose(() {
      _disposed = true;
      for (final flow in _flows.values) {
        flow.dispose();
      }
    });
    Future.microtask(_restore);
    return const {};
  }

  CliLoginFlow? flowFor(AgentBackendId id) => _flows[id];
  bool needsLogin(AgentBackendId id) => _required.contains(id);

  Future<void> _restore() async {
    try {
      final raw = await ref.read(secureStoreProvider).read(_storageKey);
      if (_disposed) return;
      if (raw != null) {
        final saved = jsonDecode(raw);
        if (saved is List) {
          _remembered.addAll(saved.map(AgentBackendId.parse).nonNulls);
        }
      }
    } catch (_) {
      // A cache failure never changes the CLI's authentication verdict.
    }
    if (_disposed) return;
    _remembered.removeAll(_required);
    _restored = true;
    _sync(ref.read(connectionManagerProvider)[serverId]);
  }

  void requireLogin(AgentBackendId id, {String? evidence}) {
    if (id == AgentBackendId.opencode) return;
    if (evidence != null) {
      if (!_authEvidence.add((id, evidence))) return;
    }
    _required.add(id);
    _remembered.remove(id);
    _saveRemembered();
    _flows[id]?.chooseLogin();
  }

  void markLoggedIn(AgentBackendId id) {
    if (id == AgentBackendId.opencode) return;
    _required.remove(id);
    if (_remembered.add(id)) _saveRemembered();
    _flows[id]?.markLoggedIn();
  }

  void _saveRemembered() {
    final store = ref.read(secureStoreProvider);
    final value = jsonEncode(_remembered.map((id) => id.name).toList());
    _writes = _writes
        .then((_) => store.write(_storageKey, value))
        .catchError((Object _) {});
  }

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
    if (!_restored ||
        ssh == null ||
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
      final flow = CliLoginFlow(
        id,
        backend!.binary!,
        service,
        previouslyLoggedIn: _remembered.contains(id),
      );
      _flows[id] = flow;
      flow.addListener(() {
        if (!_disposed && identical(_flows[id], flow)) {
          if (flow.state.phase == CliLoginPhase.loggedIn) {
            _required.remove(id);
            if (_remembered.add(id)) _saveRemembered();
          } else if (flow.state.phase == CliLoginPhase.choosing) {
            if (_remembered.remove(id)) _saveRemembered();
          }
          state = {...state, id: flow.state};
        }
      });
      state = {...state, id: flow.state};
      if (_required.contains(id)) {
        flow.chooseLogin();
      } else {
        unawaited(flow.check());
      }
    }
  }
}
