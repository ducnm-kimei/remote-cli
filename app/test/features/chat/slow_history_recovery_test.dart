import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../core/connection/connection_manager_test.dart' show FakeTunnel;
import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

void main() {
  test('busy session with 3 MB history delayed 8s keeps SSH and healthy SSE usable', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ssh = FakeSshConnection();
    final connector = FakeSshConnector(ssh);
    final historyLimits = <String?>[];
    final timers = <Timer>[];
    final payload = jsonEncode([
      for (var i = 0; i < 20; i++)
        {
          'info': {
            'id': 'msg_$i',
            'sessionID': chatKey.sessionId,
            'role': 'assistant',
            'time': {'created': i},
          },
          'parts': [
            {'id': 'part_$i', 'type': 'text', 'text': 'x' * (150 * 1024)},
          ],
        },
    ]);
    final historyWatch = Stopwatch();
    final historyReady = Completer<void>();
    server.listen((request) {
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.uri.path.endsWith('/message')) {
        historyLimits.add(request.uri.queryParameters['limit']);
        historyWatch.start();
        timers.add(
          Timer(const Duration(seconds: 8), () {
            response.write(payload);
            unawaited(response.close());
          }),
        );
        return;
      }
      response.write(
        jsonEncode(switch (request.uri.path) {
          '/global/health' => {'healthy': true, 'version': '1.19.6'},
          '/session/status' => {
            chatKey.sessionId: {'type': 'busy'},
          },
          '/config' => <String, dynamic>{},
          '/config/providers' => {
            'providers': [],
            'default': <String, String>{},
          },
          _ => <Object>[],
        }),
      );
      unawaited(response.close());
    });
    final lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        sshConnectorProvider.overrideWithValue(connector),
        reconnectDelayProvider.overrideWithValue(
          (_) => const Duration(hours: 1),
        ),
        openOpencodeProvider.overrideWithValue(
          (ssh, {onStage, options}) async => OpencodeConnection(
            tunnel: FakeTunnel(),
            client: OpencodeClient(
              baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
            ),
            version: '1.19.6',
          ),
        ),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    final manager = container.read(connectionManagerProvider.notifier);
    addTearDown(() async {
      for (final timer in timers) {
        timer.cancel();
      }
      await manager.disconnect('server');
      container.dispose();
      await server.close(force: true);
    });
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(id: 'server', hostKeyFingerprint: testFingerprint),
          secret: testPasswordSecret,
        );
    await manager.connect('server');
    container.listen(chatControllerProvider(chatKey), (_, next) {
      if (next.messages.length >= 20 && !historyReady.isCompleted) {
        historyWatch.stop();
        historyReady.complete();
      }
    });
    await Future<void>.delayed(const Duration(seconds: 12));
    final state = container.read(chatControllerProvider(chatKey));
    expect(
      ssh.closed,
      isFalse,
      reason: 'History timeouts must never close SSH.',
    );
    expect(connector.calls, 2);
    expect(historyReady.isCompleted, isTrue);
    expect(state.connected, isTrue);
    expect(state.loading, isFalse);
    expect(state.canReply, isTrue);
    expect(state.error, isNull);
    expect(historyLimits, [
      '20',
    ], reason: 'Healthy SSE must suppress periodic history reads.');
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_19',
        'partID': 'part_19',
        'field': 'text',
        'delta': 'live',
      }),
    );
    expect(
      container.read(chatControllerProvider(chatKey)).messages.last.text,
      endsWith('live'),
    );
    // Safe timing evidence: no transcript contents, paths, credentials or hosts.
    // ignore: avoid_print
    print(
      'fake history bytes=${utf8.encode(payload).length} elapsedMs=${historyWatch.elapsedMilliseconds} sshOpens=${connector.calls} requests=${historyLimits.length}',
    );
  }, timeout: const Timeout(Duration(seconds: 25)));
}
