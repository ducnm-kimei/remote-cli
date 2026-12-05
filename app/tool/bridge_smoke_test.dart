import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

void main() {
  test(
    'real Claude: localhost tunnel, pong, MCP permission and interrupt',
    () async {
      final process = await Process.start('python3', [
        '-B',
        'tool/bridge_smoke_server.py',
      ]);
      final password = base64UrlEncode(
        List.generate(32, (_) => Random.secure().nextInt(256)),
      );
      process.stdin.writeln(password);
      await process.stdin.flush();
      // Do not expose CLI stderr or secrets when reporting a failed smoke.
      final stderr = process.stderr.drain<void>();
      RcBridgeClient? bridge;
      StreamSubscription<BridgeEvent>? subscription;
      ServerSocket? tunnel;
      final sockets = <Socket>[];
      try {
        final line = await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 30));
        final startup = jsonDecode(line) as Map<String, dynamic>;
        expect(startup['installed'], isTrue, reason: 'Claude chưa được cài.');
        expect(
          startup['loggedIn'],
          isTrue,
          reason: 'Claude chưa đăng nhập trên máy dev.',
        );
        tunnel = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        tunnel.listen((local) async {
          final remote = await Socket.connect(
            InternetAddress.loopbackIPv4,
            startup['port'] as int,
          );
          sockets.addAll([local, remote]);
          unawaited(
            local
                .cast<List<int>>()
                .pipe(remote)
                .catchError((Object _) => remote),
          );
          unawaited(
            remote
                .cast<List<int>>()
                .pipe(local)
                .catchError((Object _) => local),
          );
        });
        bridge = RcBridgeClient(
          baseUrl: Uri.parse('http://127.0.0.1:${tunnel.port}'),
          password: password,
        );
        final info = await bridge.info();
        final client = BridgeSessionClient(
          bridge,
          AgentBackendId.claude,
          info.backends.single,
        );
        final events = <BridgeEvent>[];
        final streaming = Completer<void>();
        bridge.onConnected = () {
          if (!streaming.isCompleted) streaming.complete();
        };
        subscription = bridge.events.listen(events.add);
        await streaming.future.timeout(const Duration(seconds: 10));
        final directory = startup['directory'] as String;
        Future<void> waitFor(bool Function() done) async {
          final deadline = DateTime.now().add(const Duration(seconds: 100));
          while (!done()) {
            if (events.any((event) => event.type == 'session.error')) {
              fail('Bridge báo session.error.');
            }
            if (DateTime.now().isAfter(deadline)) {
              fail('Smoke quá thời gian chờ.');
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }

        const model = ChatModel(providerId: 'claude', modelId: 'haiku');
        final pong = await client.createSession(directory);
        await client.promptAsync(
          pong.id,
          directory: directory,
          text: 'Reply exactly pong.',
          messageId: 'smoke-pong',
          model: model,
        );
        await waitFor(
          () => events.any(
            (event) =>
                event.sessionId == client.local(pong.id) &&
                event.type == 'session.status' &&
                event.data['status'] == 'idle',
          ),
        );
        final history = await client.messages(pong.id, directory: directory);
        expect(
          history
              .where((message) => message.info.role == 'assistant')
              .map((message) => message.text)
              .join()
              .trim()
              .toLowerCase(),
          'pong',
        );
        expect(
          events.any((event) => event.type == 'message.completed'),
          isTrue,
        );
        final permission = await client.createSession(directory);
        await client.promptAsync(
          permission.id,
          directory: directory,
          text:
              'Use the Read tool to read exactly $directory/sample.txt. Reply with its contents.',
          messageId: 'smoke-permission',
          model: model,
        );
        await waitFor(
          () => events.any(
            (event) =>
                event.sessionId == client.local(permission.id) &&
                event.type == 'permission.requested',
          ),
        );
        final requests = await client.permissionRequests(directory: directory);
        final request = requests.singleWhere(
          (request) => request.sessionId == permission.id,
        );
        await client.replyPermission(
          request.id,
          PermissionReply.once,
          directory: directory,
        );
        await waitFor(
          () => events.any(
            (event) =>
                event.sessionId == client.local(permission.id) &&
                event.type == 'session.status' &&
                event.data['status'] == 'idle',
          ),
        );
        expect(
          (await client.messages(permission.id, directory: directory))
              .where((message) => message.info.role == 'assistant')
              .map((message) => message.text)
              .join(),
          contains('fixture-pong'),
        );
        await client.abort(permission.id, directory: directory);
        // ignore: avoid_print
        print(
          'CLAUDE_APP_SMOKE: Claude ${startup['version']} model=haiku tunnel=OK history=OK text=pong completed=OK permission.requested=OK reply.once=OK interrupt=OK',
        );
      } finally {
        await subscription?.cancel();
        await bridge?.close();
        for (final socket in sockets) {
          socket.destroy();
        }
        await tunnel?.close();
        process.stdin.writeln('stop');
        await process.stdin.close();
        try {
          await process.exitCode.timeout(const Duration(seconds: 10));
        } on TimeoutException {
          process.kill();
        }
        await stderr;
      }
    },
    skip: Platform.environment['RC_BRIDGE_SMOKE'] != '1'
        ? 'Set RC_BRIDGE_SMOKE=1 to use real Claude.'
        : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
