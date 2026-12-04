import 'dart:async';
import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/message_id.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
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
  SseClient? sse;
  StreamSubscription<OpencodeEvent>? subscription;
  String? createdId;
  String? directory;
  var finished = false;
  final cancellation = ConnectionCancellation();
  try {
    stdout.writeln('SSH → $username@$host:$port');
    ssh = await const DartSshConnector().connect(
      profile: ServerProfile(
        id: 'smoke-chat',
        name: 'Chat smoke test',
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
    final current = Directory.current.path;
    final matching =
        projects
            .where(
              (p) =>
                  current == p.worktree || current.startsWith('${p.worktree}/'),
            )
            .toList()
          ..sort((a, b) => b.worktree.length.compareTo(a.worktree.length));
    final localHost = {'localhost', '127.0.0.1', '::1'}.contains(host);
    final localProject = File.fromUri(Platform.script)
        .parent
        .parent
        .parent
        .path;
    directory =
        env['RC_SMOKE_DIRECTORY'] ??
        (localHost ? localProject : null) ??
        matching.firstOrNull?.worktree ??
        projects
            .firstWhere((p) => p.id != 'global', orElse: () => projects.first)
            .worktree;
    stdout.writeln('Project smoke: $directory');
    final connected = Completer<void>();
    final idle = Completer<void>();
    ChatState? chat;
    var sawBusy = false;
    var deltas = 0;
    sse = SseClient(baseUrl: client.baseUrl);
    subscription = sse.events.listen((event) {
      if (event.type == 'server.connected' && !connected.isCompleted) {
        connected.complete();
      }
      if (chat == null || event.sessionID != createdId) return;
      if (env['RC_CHAT_SMOKE_TRACE'] == '1') {
        stdout.writeln(
          'SSE ${event.type}: ${event.properties.keys.join(', ')}',
        );
      }
      chat = apply(chat!, event);
      if (event.type == 'message.part.delta') deltas++;
      if (chat!.busy) sawBusy = true;
      if (event.type == 'session.error' && !idle.isCompleted) {
        idle.completeError(StateError('Session smoke báo lỗi.'));
      }
      if (sawBusy &&
          !chat!.busy &&
          (event.type == 'session.status' || event.type == 'session.idle') &&
          !idle.isCompleted) {
        idle.complete();
      }
    });
    await connected.future.timeout(const Duration(seconds: 10));
    final title = 'smoke-chat-${DateTime.now().millisecondsSinceEpoch}';
    final session = await client.createSession(directory, title: title);
    createdId = session.id;
    chat = ChatState(sessionId: session.id);
    stdout.writeln('Đã tạo $title (${session.id}).');
    final messageId = newMessageId();
    await (() async {
      await client.promptAsync(
        session.id,
        directory: directory!,
        text: 'Chỉ trả lời đúng một từ: pong',
        messageId: messageId,
      );
      await idle.future;
    })().timeout(const Duration(seconds: 90));
    finished = true;
    final streamed = chat!.messages
        .where((m) => m.info.role == 'assistant')
        .map((m) => m.text)
        .join('\n');
    final history = await client.messages(session.id, directory: directory);
    if (history.firstOrNull?.info.id != messageId) {
      throw StateError('ID tin gửi không khớp thứ tự lịch sử server.');
    }
    final assistantError = history
        .where((m) => m.info.error != null)
        .lastOrNull
        ?.info
        .error;
    if (assistantError != null) throw StateError('Agent: $assistantError');
    if (!streamed.toLowerCase().contains('pong')) {
      throw StateError('Nội dung SSE không chứa pong.');
    }
    final answer =
        history.where((m) => m.info.role == 'assistant').lastOrNull?.text ?? '';
    stdout.writeln('SSE: session idle, $deltas delta.');
    stdout.writeln('Assistant: $answer');
    if (!answer.toLowerCase().contains('pong')) {
      throw StateError('Lịch sử không chứa pong.');
    }
    await client.deleteSession(session.id, directory: directory);
    createdId = null;
    stdout.writeln('Đã xoá session smoke.');
    stdout.writeln('CHAT SMOKE: OK');
  } catch (error) {
    stderr.writeln(
      error is ConnectionFailure
          ? error.message
          : error is StateError
          ? 'CHAT SMOKE: FAIL (${error.message})'
          : 'CHAT SMOKE: FAIL (${error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    if (createdId != null && opencode != null && directory != null) {
      try {
        if (!finished) {
          await opencode.client.abort(createdId, directory: directory);
        }
        await opencode.client.deleteSession(createdId, directory: directory);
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
