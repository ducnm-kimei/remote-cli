import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:remote_cli/core/opencode/message_id.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';

Future<void> until(
  FutureOr<bool> Function() predicate, {
  int seconds = 20,
}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!await predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Smoke timed out.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

Future<void> main(List<String> arguments) async {
  final v1 = arguments.contains('--v1');
  final binary = Platform.environment['OC_V2_BIN'];
  if (!v1 && binary == null) {
    stderr.writeln('Cần đặt OC_V2_BIN để chạy server v2 cô lập.');
    exitCode = 64;
    return;
  }
  Process? process;
  Directory? home;
  OpencodeClient? client;
  SseClient? sse;
  StreamSubscription<OpencodeEvent>? subscription;
  final sessions = <String>[];
  var directory = Directory.current.path;
  try {
    if (v1) {
      client = OpencodeClient(
        baseUrl: Uri.parse(
          Platform.environment['RC_SMOKE_URL'] ?? 'http://127.0.0.1:4096',
        ),
      );
    } else {
      final runtime = Directory('tool/.v2-runtime');
      await runtime.create(recursive: true);
      home = await runtime.createTemp('smoke-');
      directory = home.absolute.path;
      final password = base64UrlEncode(
        List.generate(32, (_) => Random.secure().nextInt(256)),
      );
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      final environment = Map<String, String>.of(Platform.environment)
        ..['HOME'] = directory
        ..['XDG_CONFIG_HOME'] = '$directory/.config'
        ..['XDG_DATA_HOME'] = '$directory/.local/share'
        ..['XDG_STATE_HOME'] = '$directory/.local/state'
        ..['XDG_CACHE_HOME'] = '$directory/.cache'
        ..['OPENCODE_SERVER_PASSWORD'] = password;
      process = await Process.start(
        File(binary!).absolute.path,
        ['serve', '--hostname', '127.0.0.1', '--port', '$port'],
        environment: environment,
        workingDirectory: directory,
      );
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());
      client = OpencodeV2Client(
        baseUrl: Uri.parse('http://127.0.0.1:$port'),
        password: password,
      );
    }
    final api = client;
    await until(() async {
      try {
        await api.health();
        return true;
      } catch (_) {
        return false;
      }
    });
    stdout.writeln(
      'opencode ${(await api.health()).version}: ${v1 ? 'v1 HTTP' : 'v2 isolated'}',
    );
    var connected = false;
    var deltas = 0;
    var toolUpdates = 0;
    var interrupted = false;
    String? current;
    ChatState? chat;
    final pendingReplies = <String>{};
    final replyErrors = <Object>[];
    sse = SseClient(
      baseUrl: api.baseUrl,
      headers: api.requestHeaders,
      endpoint: api.eventPath,
      reconnectAutomatically: false,
    );
    subscription = sse.events.listen((event) {
      connected |= event.type == 'server.connected';
      if (event.sessionID != current || chat == null) return;
      chat = apply(chat!, event);
      if (event.type == 'message.part.delta') deltas++;
      if (event.type == 'message.part.updated' &&
          jsonObject(event.properties['part'])['type'] == 'tool') {
        toolUpdates++;
      }
      if (event.type == 'session.idle') interrupted = true;
      if (event.type == 'permission.asked') {
        final id = jsonString(event.properties['id']);
        if (id != null && pendingReplies.add(id)) {
          unawaited(
            api
                .replyPermission(id, PermissionReply.once, directory: directory)
                .catchError((Object error) {
                  replyErrors.add(error);
                }),
          );
        }
      }
    });
    await until(() => connected);
    final session = await api.createSession(
      directory,
      title: 'remote-cli-chat-smoke',
      askToolPermission: !v1,
    );
    sessions.add(session.id);
    stdout.writeln('create session: OK');
    if (api is OpencodeV2Client) {
      for (final decision in PermissionReply.values) {
        await api.request(
          'POST',
          '/session/${session.id}/permission',
          body: {
            'action': 'smoke.${decision.name}',
            'resources': ['check'],
            'save': ['check'],
          },
        );
        final requests = await api.sessionPermissions(session.id);
        if (requests.length != 1) {
          throw StateError('Permission creation failed.');
        }
        await api.replyPermission(
          requests.single.id,
          decision,
          directory: directory,
        );
      }
      final created = jsonObject(
        await api.request(
          'POST',
          '/session/${session.id}/form',
          body: {
            'title': 'Smoke form',
            'fields': [
              {
                'key': 'choice',
                'type': 'string',
                'required': true,
                'options': [
                  {'value': 'ok', 'label': 'Đồng ý'},
                ],
              },
            ],
          },
        ),
      );
      final formId = jsonObject(created['data'])['id'] as String;
      await api.replyQuestion(formId, [
        ['Đồng ý'],
      ], directory: directory);
      final cancelled = jsonObject(
        await api.request(
          'POST',
          '/session/${session.id}/form',
          body: {
            'title': 'Cancel form',
            'fields': [
              {'key': 'text', 'type': 'string'},
            ],
          },
        ),
      );
      await api.rejectQuestion(
        jsonObject(cancelled['data'])['id'] as String,
        directory: directory,
      );
      stdout.writeln('permission once/always/reject + form reply/cancel: OK');
    }
    ChatOptions options = const ChatOptions();
    await until(() async {
      options = await api.chatOptions(directory: directory);
      return options.models.isNotEmpty;
    }, seconds: 30);
    final model =
        options.defaultModel ??
        options.models.where((m) => m.id == 'opencode/big-pickle').firstOrNull;
    current = session.id;
    chat = ChatState(sessionId: session.id);
    final messageId = newMessageId();
    final prompt = v1
        ? 'Chỉ trả lời đúng một từ: pong'
        : 'Run pwd using the shell tool, then reply exactly pong.';
    await api.promptAsync(
      session.id,
      directory: directory,
      messageId: messageId,
      text: prompt,
      model: model,
      agent: options.defaultAgent,
      system: 'Follow the user request. Keep the final answer short.',
    );
    await until(
      () =>
          !chat!.busy &&
          chat!.messages.any(
            (m) => m.info.role == 'assistant' && m.info.completedAt != null,
          ),
      seconds: 90,
    );
    if (chat!.sessionError != null || replyErrors.isNotEmpty) {
      throw StateError('Stream failed.');
    }
    final streamed = chat!.messages
        .where((m) => m.info.role == 'assistant')
        .map((m) => m.text)
        .join('\n');
    if (!streamed.toLowerCase().contains('pong') || deltas == 0) {
      throw StateError('Missing streamed pong.');
    }
    final history = await api.messages(
      session.id,
      directory: directory,
      limit: null,
    );
    if (history.where((m) => m.info.id == messageId).length != 1) {
      throw StateError('Message identity mismatch.');
    }
    if (api is OpencodeV2Client) {
      await api.promptAsync(
        session.id,
        directory: directory,
        text: prompt,
        messageId: messageId,
      );
      final afterRetry = await api.messages(
        session.id,
        directory: directory,
        limit: null,
      );
      if (afterRetry.where((m) => m.info.id == messageId).length != 1) {
        throw StateError('Duplicate prompt.');
      }
      final page = await api.messagePage(
        session.id,
        directory: directory,
        limit: 1,
      );
      if (page.nextCursor == null) throw StateError('Missing cursor.');
      await api.messagePage(
        session.id,
        directory: directory,
        before: page.nextCursor,
        limit: 1,
      );
      await api.message(session.id, messageId, directory: directory);
      stdout.writeln('history pagination + GET message + idempotent retry: OK');
    }
    stdout.writeln(
      'stream: $deltas delta, $toolUpdates tool updates; assistant: pong',
    );
    if (!v1) {
      final stopSession = await api.createSession(
        directory,
        title: 'remote-cli-interrupt-smoke',
      );
      sessions.add(stopSession.id);
      current = stopSession.id;
      chat = ChatState(sessionId: current);
      interrupted = false;
      await api.promptAsync(
        current,
        directory: directory,
        text: 'Use the shell tool to run sleep 30, then reply done.',
        model: model,
      );
      await until(
        () async => (await api.sessionStatus())[current]?.isBusy == true,
      );
      await api.abort(current, directory: directory);
      await until(() => interrupted && !chat!.busy);
      await until(
        () async => !(await api.sessionStatus()).containsKey(current),
      );
      stdout.writeln('interrupt active session → SSE idle + active empty: OK');
    }
    final archived = await api.updateSession(
      session.id,
      directory: directory,
      title: 'Renamed smoke',
      archivedAt: DateTime.now(),
    );
    if (archived.archivedAt == null) throw StateError('Archive failed.');
    await api.updateSession(session.id, directory: directory, restore: true);
    stdout.writeln('rename/archive/restore: OK');
    stdout.writeln('CHAT ${v1 ? 'V1' : 'V2'} SMOKE: OK');
  } catch (error) {
    stderr.writeln(
      'CHAT ${v1 ? 'V1' : 'V2'} SMOKE: FAIL (${error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    for (final id in sessions) {
      try {
        await client?.abort(id, directory: directory);
        await client?.deleteSession(id, directory: directory);
      } catch (_) {
        exitCode = 1;
      }
    }
    await subscription?.cancel();
    await sse?.close();
    client?.close();
    if (process != null) {
      process.kill();
      await process.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          process!.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
    }
    if (home != null) await home.delete(recursive: true);
  }
}
