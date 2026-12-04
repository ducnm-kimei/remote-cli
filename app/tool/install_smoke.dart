import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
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
      'Cần đặt RC_SSH_HOST, RC_SSH_PORT, RC_SSH_USER và RC_SSH_KEY.',
    );
    exitCode = 64;
    return;
  }

  SshConnection? ssh;
  final cancellation = ConnectionCancellation();
  final timestamp = DateTime.now().toUtc().millisecondsSinceEpoch;
  final temporaryHome = '/tmp/rc-install-test-$timestamp';
  var ownsTemporaryHome = false;
  try {
    ssh = await const DartSshConnector().connect(
      profile: ServerProfile(
        id: 'install-smoke',
        name: 'Install smoke test',
        host: host,
        port: port,
        username: username,
        authType: ServerAuthType.privateKey,
        createdAt: DateTime.now().toUtc(),
      ),
      secret: ServerSecret(privateKey: await File(keyPath).readAsString()),
      cancellation: cancellation,
      onVerifyHostKey: (key) async {
        stdout.writeln(
          'Host key ${key.keyType}: ${key.fingerprint} (chỉ dùng trong smoke).',
        );
        return true;
      },
    );
    final collision = await ssh.exec('test ! -e ${shellQuote(temporaryHome)}');
    if (collision.exitCode != 0) {
      throw StateError(
        'Thư mục HOME tạm đã tồn tại; dừng để không xoá dữ liệu.',
      );
    }
    final mkdir = await ssh.exec('mkdir -p ${shellQuote(temporaryHome)}');
    if (mkdir.exitCode != 0) throw StateError('Không tạo được HOME tạm.');
    ownsTemporaryHome = true;

    final tool = await ssh.exec(OpencodeBootstrap.installerToolCommand);
    if (tool.exitCode != 0) {
      throw StateError('Server không có curl hoặc wget để chạy smoke cài đặt.');
    }
    final downloader = tool.stdout.trim();
    stdout.writeln('Chạy installer trong HOME tạm $temporaryHome.');
    final installed = await ssh.execStreaming(
      OpencodeBootstrap.installCommand(downloader, home: temporaryHome),
      timeout: opencodeInstallTimeout,
      onOutput: (chunk) => stdout.write(chunk),
    );
    if (installed.exitCode != 0) {
      throw StateError(
        'Installer thoát với mã ${installed.exitCode}. Log cuối:\n'
        '${_lastLines('${installed.stdout}${installed.stderr}', 20)}',
      );
    }
    final binary = '$temporaryHome/.opencode/bin/opencode';
    final version = await ssh.exec(
      'HOME=${shellQuote(temporaryHome)} ${shellQuote(binary)} --version',
      timeout: const Duration(seconds: 30),
    );
    if (version.exitCode != 0 || version.stdout.trim().isEmpty) {
      throw StateError(
        'Installer không tạo được $binary; dừng vì có thể script không tôn trọng HOME.',
      );
    }
    stdout.writeln('opencode ${version.stdout.trim()} chạy từ HOME tạm.');
    stdout.writeln('INSTALL SMOKE: OK');
  } catch (error) {
    stderr.writeln(
      error is ConnectionFailure
          ? error.message
          : error is StateError
          ? 'INSTALL SMOKE: FAIL (${error.message})'
          : 'INSTALL SMOKE: FAIL (${error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    if (ssh != null) {
      if (ownsTemporaryHome) {
        final cleanup = await ssh.exec(
          'rm -rf -- ${shellQuote(temporaryHome)}',
        );
        if (cleanup.exitCode != 0) {
          stderr.writeln('Không xoá được HOME tạm của install smoke.');
          exitCode = 1;
        }
      }
      cancellation.cancel();
      await ssh.close();
    }
  }
}

String _lastLines(String text, int count) => text
    .split('\n')
    .where((line) => line.isNotEmpty)
    .toList()
    .reversed
    .take(count)
    .toList()
    .reversed
    .join('\n');
