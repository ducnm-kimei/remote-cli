import '../bridge/bootstrap.dart';
import '../bridge/bridge_session_client.dart';
import '../opencode/bootstrap.dart';
import '../opencode/opencode_connection.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';
import 'installable_backend.dart';

typedef OpenBridge = Future<RcBridgeConnection> Function(SshConnection ssh);

class ClaudeBackend extends BridgeBackend {
  const ClaudeBackend({required super.openBridge})
    : super(AgentBackendId.claude);
}

class AntigravityBackend extends BridgeBackend {
  const AntigravityBackend({required super.openBridge})
    : super(AgentBackendId.antigravity);
}

class BridgeBackend extends InstallableBackend {
  const BridgeBackend(super.id, {required this.openBridge});
  final OpenBridge openBridge;

  @override
  bool get supportsControl => true;

  @override
  Future<BridgeBackendConnection> open(
    SshConnection ssh, {
    bool reconnecting = false,
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  }) async {
    final connection = await openBridge(ssh);
    final info = connection.info.backends
        .where((item) => item.id == id.name)
        .firstOrNull;
    if (info == null || !info.installed) {
      throw AgentInstallFailure(
        '${id.label} chưa có adapter trong rc-bridge.',
        'Backend unavailable',
      );
    }
    return BridgeBackendConnection(
      connection,
      BridgeSessionClient(connection.client, id, info),
    );
  }
}

class BridgeBackendConnection implements AgentBackendConnection {
  BridgeBackendConnection(this.connection, this.sessionClient);
  final RcBridgeConnection connection;
  @override
  final BridgeSessionClient sessionClient;
  @override
  Future<void> close() => connection.close();
}
