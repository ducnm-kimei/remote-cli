import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';

void main() {
  final binary = Platform.environment['OC_V2_BIN'];

  test(
    'isolated v2 server supports info, session creation, SSE and list',
    skip: binary == null ? 'Set OC_V2_BIN to a v2 opencode binary.' : false,
    () async {
      final runtime = await Directory('tool/.v2-runtime')
          .create(recursive: true);
      final home = (await runtime.createTemp('integration-')).absolute;
      final password = base64UrlEncode(
        List<int>.generate(32, (_) => Random.secure().nextInt(256)),
      ).replaceAll('=', '');
      final portSocket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = portSocket.port;
      await portSocket.close();
      final environment = Map<String, String>.from(Platform.environment)
        ..['HOME'] = home.path
        ..['XDG_CONFIG_HOME'] = '${home.path}/.config'
        ..['XDG_DATA_HOME'] = '${home.path}/.local/share'
        ..['XDG_STATE_HOME'] = '${home.path}/.local/state'
        ..['XDG_CACHE_HOME'] = '${home.path}/.cache'
        ..['OPENCODE_SERVER_PASSWORD'] = password;
      final process = await Process.start(
        File(binary!).absolute.path,
        ['serve', '--hostname', '127.0.0.1', '--port', '$port'],
        environment: environment,
        workingDirectory: home.absolute.path,
      );
      final stdoutDrain = process.stdout.listen((_) {});
      final stderrDrain = process.stderr.listen((_) {});
      final client = OpencodeV2Client(
        baseUrl: Uri.parse('http://127.0.0.1:$port'),
        password: password,
        timeout: const Duration(seconds: 3),
      );
      SseClient? sse;
      StreamSubscription<OpencodeEvent>? subscription;
      try {
        OpencodeHealth? health;
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (health == null && DateTime.now().isBefore(deadline)) {
          try {
            health = await client.health();
          } catch (_) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
        }
        expect(health?.version, isNotNull);

        sse = SseClient(
          baseUrl: client.baseUrl,
          headers: client.requestHeaders,
          endpoint: client.eventPath,
          reconnectAutomatically: false,
        );
        final connected = Completer<void>();
        String? createdId;
        final created = Completer<void>();
        final createdIds = <String>{};
        subscription = sse.events.listen((event) {
          if (event.type == 'server.connected' && !connected.isCompleted) {
            connected.complete();
          }
          if (event.type == 'session.created' && event.sessionID != null) {
            createdIds.add(event.sessionID!);
            if (event.sessionID == createdId && !created.isCompleted) {
              created.complete();
            }
          }
        });
        await connected.future.timeout(const Duration(seconds: 10));

        final session = await client.createSession(
          home.path,
          title: 'isolated-v2-test',
        );
        createdId = session.id;
        if (createdIds.contains(createdId) && !created.isCompleted) {
          created.complete();
        }
        await created.future.timeout(const Duration(seconds: 10));
        final sessions = await client.sessions(home.path);
        expect(sessions.any((item) => item.id == session.id), isTrue);
      } finally {
        await subscription?.cancel();
        await sse?.close();
        client.close();
        process.kill(ProcessSignal.sigterm);
        await process.exitCode.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
        await stdoutDrain.cancel();
        await stderrDrain.cancel();
        await home.delete(recursive: true);
      }
    },
  );
}
