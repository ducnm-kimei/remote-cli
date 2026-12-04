import '../connection/connection_failure.dart';
import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import 'bootstrap.dart';
import 'opencode_client.dart';

class OpencodeConnection {
  const OpencodeConnection({
    required this.tunnel,
    required this.client,
    required this.version,
    this.binaryPath,
  });

  final PortForwarder tunnel;
  final OpencodeClient client;
  final String version;
  final String? binaryPath;

  int get localPort => tunnel.localPort;

  static Future<OpencodeConnection> open(
    SshConnection ssh, {
    void Function(BootstrapStage)? onStage,
  }) => _open(ssh, onStage: onStage, reconnecting: false);

  static Future<OpencodeConnection> reopen(
    SshConnection ssh, {
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
  }) => _open(
    ssh,
    knownBinary: knownBinary,
    onStage: onStage,
    reconnecting: true,
  );

  static Future<OpencodeConnection> _open(
    SshConnection ssh, {
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    required bool reconnecting,
  }) async {
    final bootstrap = OpencodeBootstrap(ssh);
    var binaryPath = knownBinary;
    if (!reconnecting) {
      binaryPath = await bootstrap.ensureServer(onStage: onStage);
    }
    onStage?.call(BootstrapStage.openingTunnel);
    final tunnel = LocalForwarder(ssh);
    try {
      final localPort = await tunnel.start(opencodeRemotePort);
      final client = OpencodeClient(
        baseUrl: Uri.parse('http://127.0.0.1:$localPort'),
      );
      OpencodeHealth health;
      try {
        health = await client.health();
        if (!health.healthy) throw const FormatException('Health unavailable.');
      } catch (_) {
        if (!reconnecting) rethrow;
        // The common reconnect path only checks health through the new tunnel.
        // Bootstrap/discovery is needed again only after that health check fails.
        binaryPath = await bootstrap.ensureServer(onStage: onStage);
        health = await client.health();
      }
      if (!health.healthy) {
        throw const FormatException('Health không sẵn sàng.');
      }
      return OpencodeConnection(
        tunnel: tunnel,
        client: client,
        version: health.version,
        binaryPath: binaryPath,
      );
    } catch (_) {
      await tunnel.close();
      throw const ConnectionFailure(
        ConnectionErrorCode.tunnelFailed,
        'Không gọi được opencode qua tunnel SSH. Kiểm tra quyền port-forward trên server.',
      );
    }
  }

  Future<void> close() => tunnel.close();
}
