import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/servers/provider_config.dart';
import 'package:remote_cli/features/servers/provider_profile.dart';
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
  OpencodeConnection? opencode;
  String? home;
  String? originalConfig;
  String? originalConfigHash;
  String? originalXingchiHash;
  String? firstBackup;
  Set<String> originalBackups = const {};
  var safeToClean = false;
  var smokePassed = false;
  final cancellation = ConnectionCancellation();
  try {
    ssh = await const DartSshConnector().connect(
      profile: ServerProfile(
        id: 'provider-smoke',
        name: 'Provider smoke test',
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
    opencode = await OpencodeConnection.open(ssh);
    final homeResult = await ssh.exec('printf %s "\$HOME"');
    home = homeResult.stdout.trim();
    if (homeResult.exitCode != 0 ||
        !home.startsWith('/') ||
        home.contains('\n')) {
      throw StateError('Không xác định được HOME trên server.');
    }

    final directory = '$home/.config/opencode';
    final configPath = '$directory/opencode.json';
    final keyFilePath = '$directory/rcsmoke.key';
    final sftp = await ssh.openRemoteSftp();
    try {
      if (!await sftp.exists(configPath)) {
        throw StateError('Không tìm thấy opencode.json để kiểm tra an toàn.');
      }
      if (await sftp.exists(keyFilePath)) {
        throw StateError(
          'Đã có rcsmoke.key trước smoke; dừng để không ghi đè file hiện có.',
        );
      }
      originalConfig = await sftp.readText(configPath);
      ProviderConfigMerger.decode(originalConfig);
      originalConfigHash = await _sha256(ssh, configPath);
      final decoded = ProviderConfigMerger.decode(originalConfig);
      final originalModel = decoded['model'];
      originalBackups = (await sftp.listDirectory(directory))
          .where((name) => name.startsWith('opencode.json.bak-'))
          .toSet();
      if (await sftp.exists('$directory/xingchi.key')) {
        originalXingchiHash = await _sha256(ssh, '$directory/xingchi.key');
      }
      final installedBefore = await opencode.client.configuredProviders();
      if (installedBefore.containsKey('rcsmoke')) {
        throw StateError(
          'Đã có provider rcsmoke trên server; dừng để không ghi đè cấu hình có sẵn.',
        );
      }
      safeToClean = true;

      final profile = ProviderProfile(
        id: 'provider-smoke',
        name: 'Remote CLI smoke',
        providerKey: 'rcsmoke',
        npm: ProviderNpm.openaiCompatible.packageName,
        baseURL: 'http://127.0.0.1:9/v1',
        models: const ['smoke-model'],
      );
      final installer = ProviderInstaller();
      final installed = await installer.install(
        ssh: ssh,
        client: opencode.client,
        profile: profile,
        secret: 'smoke-key',
      );
      firstBackup = installed.backupPath;
      if (!await opencode.client.hasProvider(
        'rcsmoke',
        modelIds: const {'smoke-model'},
      )) {
        throw StateError('/config/providers không có rcsmoke sau khi cài.');
      }
      final afterInstall = ProviderConfigMerger.decode(
        await sftp.readText(configPath),
      );
      if (afterInstall['model'] != originalModel) {
        throw StateError('Smoke đã làm đổi model mặc định; dừng kiểm tra.');
      }

      await installer.remove(
        ssh: ssh,
        client: opencode.client,
        providerKey: 'rcsmoke',
      );
      if (await opencode.client.hasProvider('rcsmoke')) {
        throw StateError('/config/providers vẫn còn rcsmoke sau khi gỡ.');
      }
      smokePassed = true;
    } finally {
      await sftp.close();
    }
  } catch (error) {
    stderr.writeln(
      error is ConnectionFailure
          ? error.message
          : error is StateError || error is FormatException
          ? 'PROVIDER SMOKE: FAIL (${error.toString()})'
          : 'PROVIDER SMOKE: FAIL (${error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    if (safeToClean && ssh != null && home != null) {
      try {
        final directory = '$home/.config/opencode';
        final configPath = '$directory/opencode.json';
        final sftp = await ssh.openRemoteSftp();
        try {
          if (await sftp.exists('$directory/rcsmoke.key')) {
            await sftp.delete('$directory/rcsmoke.key');
          }
          final currentHash = await _sha256(ssh, configPath);
          if (currentHash != originalConfigHash) {
            final backup = firstBackup;
            final restore = backup != null && await sftp.exists(backup)
                ? await sftp.readText(backup)
                : originalConfig;
            if (restore == null) {
              throw StateError('Không có bản gốc để khôi phục opencode.json.');
            }
            await _restoreFile(sftp, configPath, restore);
          }
          final names = await sftp.listDirectory(directory);
          for (final name in names) {
            if (name.startsWith('opencode.json.bak-') &&
                !originalBackups.contains(name)) {
              await sftp.delete('$directory/$name');
            }
          }
        } finally {
          await sftp.close();
        }
        final finalHash = await _sha256(
          ssh,
          '$home/.config/opencode/opencode.json',
        );
        if (finalHash != originalConfigHash) {
          throw StateError(
            'SHA256 opencode.json không trùng sau khi dọn smoke.',
          );
        }
        if (opencode != null && await opencode.client.hasProvider('rcsmoke')) {
          try {
            await opencode.client.disposeProviders();
          } catch (_) {
            // Restart below if disposal is unavailable.
          }
          if (await opencode.client.hasProvider('rcsmoke')) {
            final bootstrap = OpencodeBootstrap(ssh);
            await bootstrap.restartServer();
            await bootstrap.ensureServer();
          }
          if (await opencode.client.hasProvider('rcsmoke')) {
            throw StateError('Provider rcsmoke còn trong cấu hình đang chạy.');
          }
        }
        if (originalXingchiHash != null &&
            await _sha256(ssh, '$home/.config/opencode/xingchi.key') !=
                originalXingchiHash) {
          throw StateError('xingchi.key thay đổi trong smoke.');
        }
        if (!smokePassed) {
          stderr.writeln('Đã khôi phục cấu hình provider smoke.');
        }
      } catch (_) {
        stderr.writeln(
          'Không thể xác nhận khôi phục provider smoke và SHA256 cấu hình.',
        );
        exitCode = 1;
      }
    }
    await opencode?.close();
    cancellation.cancel();
    await ssh?.close();
  }

  if (smokePassed && exitCode == 0) {
    stdout.writeln('SHA256 opencode.json trước/sau trùng nhau.');
    stdout.writeln('PROVIDER SMOKE: OK');
  }
}

Future<String> _sha256(SshConnection ssh, String path) async {
  final quoted = shellQuote(path);
  final command =
      'if command -v shasum >/dev/null 2>&1; then shasum -a 256 $quoted; '
      'elif command -v sha256sum >/dev/null 2>&1; then sha256sum $quoted; '
      'else exit 127; fi';
  final result = await ssh.exec(command);
  if (result.exitCode != 0) throw StateError('Server không có lệnh SHA256.');
  final digest = result.stdout.trim().split(RegExp(r'\s+')).firstOrNull;
  if (digest == null || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(digest)) {
    throw StateError('Không đọc được SHA256 từ server.');
  }
  return digest.toLowerCase();
}

Future<void> _restoreFile(RemoteSftp sftp, String path, String contents) async {
  final temporary = '$path.provider-smoke-restore';
  await sftp.writeText(temporary, contents, mode: 0x180);
  try {
    await sftp.rename(temporary, path);
  } catch (_) {
    if (await sftp.exists(path)) await sftp.delete(path);
    await sftp.rename(temporary, path);
  }
}
