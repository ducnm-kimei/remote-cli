import 'dart:async';
import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_secret.dart';

// Real SSH/tunnel/SSE smoke; deliberately imports no Flutter or notification plugin.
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
  const serverId = 'smoke-notify';
  final title = 'smoke-notify-${DateTime.now().millisecondsSinceEpoch}';
  final cancellation = ConnectionCancellation();
  SshConnection? ssh;
  OpencodeConnection? opencode;
  SseClient? sse;
  StreamSubscription<OpencodeEvent>? subscription;
  String? createdId;
  String? directory;
  var finished = false;
  try {
    stdout.writeln('SSH → $username@$host:$port');
    ssh = await const DartSshConnector().connect(
      profile: ServerProfile(
        id: serverId,
        name: 'Notify smoke test',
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
          'Host key ${key.keyType}: ${key.fingerprint} (chỉ chấp nhận trong smoke).',
        );
        return true;
      },
    );
    opencode = await OpencodeConnection.open(ssh);
    final client = opencode.client;
    stdout.writeln('opencode ${opencode.version} qua SSH tunnel.');
    final projects = await client.projects();
    if (projects.isEmpty) throw StateError('Không có project để chạy smoke.');
    final localHost = {'localhost', '127.0.0.1', '::1'}.contains(host);
    directory =
        env['RC_SMOKE_DIRECTORY'] ??
        (localHost
            ? File.fromUri(Platform.script).parent.parent.parent.path
            : null) ??
        projects
            .firstWhere(
              (project) => project.id != 'global',
              orElse: () => projects.first,
            )
            .worktree;
    stdout.writeln('Project smoke: $directory');
    var state = LaneState(projects: projects);
    DateTime? lastGentle;
    final connected = Completer<void>();
    final created = Completer<void>();
    final idle = Completer<void>();
    var processing = Future<void>.value();

    Future<void> process(OpencodeEvent event) async {
      final before = state;
      state = apply(state, event);
      final intent = const NotificationPolicy().evaluate(
        event: event,
        before: before,
        after: state,
        context: NotificationContext(
          serverId: serverId,
          foreground: false,
          now: event.receivedAt!,
          lastGentleNotificationAt: lastGentle,
        ),
      );
      if (intent == null) return;
      var output = intent;
      if (intent.throttled) lastGentle = event.receivedAt;
      if (intent.kind == NotificationKind.idle) {
        final messages = await client.messages(
          intent.sessionId,
          directory: directory!,
        );
        final text =
            messages
                .where((message) => message.info.role == 'assistant')
                .lastOrNull
                ?.text ??
            '';
        if (!text.toLowerCase().contains('ok')) {
          throw StateError('Assistant chưa trả lời ok.');
        }
        output = intent.withBody(assistantPreview(text));
      }
      stdout.writeln(output);
      if (intent.kind == NotificationKind.created && !created.isCompleted) {
        created.complete();
      }
      if (intent.kind == NotificationKind.idle && !idle.isCompleted) {
        idle.complete();
      }
      if (intent.kind == NotificationKind.error && !idle.isCompleted) {
        idle.completeError(StateError('Session smoke báo lỗi.'));
      }
    }

    sse = SseClient(baseUrl: client.baseUrl);
    subscription = sse.events.listen((event) {
      if (event.type == 'server.connected' && !connected.isCompleted) {
        connected.complete();
      }
      // Match only our unique title until the create HTTP response gives the ID.
      if (createdId == null &&
          event.type == 'session.created' &&
          jsonObject(event.properties['info'])['title'] == title) {
        createdId = event.sessionID;
      }
      if (createdId == null || event.sessionID != createdId) return;
      processing = processing.then((_) => process(event)).catchError((
        Object error,
      ) {
        if (!idle.isCompleted) idle.completeError(error);
      });
    });
    await connected.future.timeout(const Duration(seconds: 10));
    final session = await client.createSession(directory, title: title);
    createdId ??= session.id;
    if (createdId != session.id) {
      throw StateError('ID session smoke không khớp.');
    }
    stdout.writeln('Đã tạo $title (${session.id}).');
    await created.future.timeout(const Duration(seconds: 10));
    // Created and idle share the specified one-per-lane/10s throttle.
    await Future<void>.delayed(const Duration(milliseconds: 10100));
    await (() async {
      await client.promptAsync(
        session.id,
        directory: directory!,
        text: 'Chỉ trả lời: ok',
      );
      await idle.future;
    })().timeout(const Duration(seconds: 90));
    finished = true;
    await processing;
    await client.deleteSession(session.id, directory: directory);
    createdId = null;
    stdout.writeln('Đã xoá session smoke.');
    stdout.writeln('NOTIFY SMOKE: OK (created + idle)');
  } catch (error) {
    stderr.writeln(
      error is ConnectionFailure
          ? error.message
          : error is StateError
          ? 'NOTIFY SMOKE: FAIL (${error.message})'
          : 'NOTIFY SMOKE: FAIL (${error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    if (createdId != null && opencode != null && directory != null) {
      try {
        if (!finished) {
          await opencode.client.abort(createdId!, directory: directory);
        }
        await opencode.client.deleteSession(createdId!, directory: directory);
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
