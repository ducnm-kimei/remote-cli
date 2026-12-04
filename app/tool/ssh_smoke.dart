import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_secret.dart';

Future<void> main() async {
  final env = Platform.environment;
  final host = env['RC_SSH_HOST'];
  final username = env['RC_SSH_USER'];
  final keyPath = env['RC_SSH_KEY'];
  final port = int.tryParse(env['RC_SSH_PORT'] ?? '22');
  if (host == null || username == null || keyPath == null || port == null) {
    stderr.writeln(
      'Cần đặt RC_SSH_HOST, RC_SSH_PORT, RC_SSH_USER và RC_SSH_KEY (đường dẫn key).',
    );
    exitCode = 64;
    return;
  }

  SshConnection? ssh;
  OpencodeConnection? opencode;
  final cancellation = ConnectionCancellation();
  try {
    final secret = ServerSecret(privateKey: await File(keyPath).readAsString());
    final profile = ServerProfile(
      id: 'smoke',
      name: 'SSH smoke test',
      host: host,
      port: port,
      username: username,
      authType: ServerAuthType.privateKey,
      createdAt: DateTime.now().toUtc(),
    );
    stdout.writeln('SSH → $username@$host:$port');
    ssh = await const DartSshConnector().connect(
      profile: profile,
      secret: secret,
      cancellation: cancellation,
      onVerifyHostKey: (key) async {
        stdout.writeln('Host key ${key.keyType}: ${key.fingerprint}');
        stdout.writeln('Chấp nhận host key (chỉ trong smoke test).');
        return true;
      },
    );
    stdout.writeln('SSH đã xác thực.');
    opencode = await OpencodeConnection.open(
      ssh,
      onStage: (stage) => stdout.writeln(switch (stage) {
        BootstrapStage.locatingOpencode =>
          'Tìm opencode → kiểm tra health server.',
        BootstrapStage.startingServer => 'Khởi động opencode serve.',
        BootstrapStage.openingTunnel => 'Mở tunnel → GET /global/health.',
      }),
    );
    stdout.writeln(
      'opencode ${opencode.version} — sẵn sàng qua tunnel 127.0.0.1:${opencode.localPort}',
    );
  } catch (error) {
    stderr.writeln(
      error is ConnectionFailure ? error.message : 'Smoke test SSH thất bại.',
    );
    exitCode = 1;
  } finally {
    await opencode?.close();
    cancellation.cancel();
    await ssh?.close();
    stdout.writeln('Đã đóng tunnel và SSH.');
  }
}
