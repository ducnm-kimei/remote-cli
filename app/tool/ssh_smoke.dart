import 'dart:async';
import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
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
  SseClient? sse;
  StreamSubscription<OpencodeEvent>? subscription;
  String? createdId;
  String? createdDirectory;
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
    final client = opencode.client;
    final projects = await client.projects();
    var sessionCount = 0;
    for (final project in projects) {
      sessionCount += (await client.sessions(project.worktree)).length;
    }
    stdout.writeln(
      'Snapshot: ${projects.length} project, $sessionCount session.',
    );
    if (projects.isEmpty) throw StateError('Không có project để chạy smoke.');
    // Use an existing project; prefer the configured checkout when it is known.
    final directory =
        env['RC_SMOKE_DIRECTORY'] ??
        projects
            .firstWhere(
              (project) => project.id != 'global',
              orElse: () => projects.first,
            )
            .worktree;
    createdDirectory = directory;
    sse = SseClient(baseUrl: client.baseUrl);
    final connected = Completer<void>();
    final createdEvents = <String>{};
    final matchingCreated = Completer<void>();
    subscription = sse.events.listen((event) {
      if (event.type == 'server.connected' && !connected.isCompleted) {
        connected.complete();
      }
      if (event.type == 'session.created' && event.sessionID != null) {
        createdEvents.add(event.sessionID!);
        if (event.sessionID == createdId && !matchingCreated.isCompleted) {
          matchingCreated.complete();
        }
      }
    });
    await connected.future.timeout(const Duration(seconds: 10));
    stdout.writeln('SSE: server.connected.');
    final title = 'smoke-${DateTime.now().millisecondsSinceEpoch}';
    final created = await client.createSession(directory, title: title);
    createdId = created.id;
    stdout.writeln('Đã tạo $title (${created.id}).');
    if (createdEvents.contains(created.id) && !matchingCreated.isCompleted) {
      matchingCreated.complete();
    }
    await matchingCreated.future.timeout(const Duration(seconds: 10));
    stdout.writeln('SSE: session.created khớp ${created.id}.');
    await client.deleteSession(created.id, directory: directory);
    createdId = null;
    stdout.writeln('Đã xoá session smoke.');
    stdout.writeln('LANES SMOKE: OK');
  } catch (error) {
    stderr.writeln(
      error is ConnectionFailure
          ? error.message
          : 'Smoke test SSH/SSE thất bại (${error.runtimeType}).',
    );
    exitCode = 1;
  } finally {
    if (createdId != null && opencode != null && createdDirectory != null) {
      try {
        await opencode.client.deleteSession(
          createdId,
          directory: createdDirectory,
        );
        stdout.writeln('Đã dọn session smoke sau lỗi.');
      } catch (_) {
        stderr.writeln('Không dọn được session smoke $createdId.');
        exitCode = 1;
      }
    }
    await subscription?.cancel();
    await sse?.close();
    await opencode?.close();
    cancellation.cancel();
    await ssh?.close();
    stdout.writeln('Đã đóng tunnel và SSH.');
  }
}
