// Regression for task 174 step 1: sending to an opencode session which is
// mid-turn used to end as "failed" because the server answers 409 (busy).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _Handoff extends HandoffController {
  _Handoff() : super('server');
  @override
  Map<String, LaneHandoffState> build() => {};
  @override
  Future<bool> beforeSend(
    String id,
    String text, {
    ChatModel? model,
    String? agent,
  }) async => false;
}

void main() {
  test(
    '409 from a busy opencode session keeps the message queued until idle',
    () async {
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      final sessionPath = '/api/session/${chatKey.sessionId}';
      var busy = true;
      final prompts = <String>[];
      unawaited(() async {
        await for (final request in http) {
          await utf8.decoder.bind(request).join();
          if (request.method == 'POST' &&
              request.uri.path == '$sessionPath/prompt') {
            prompts.add(busy ? 'busy:409' : 'idle:ok');
            if (busy) request.response.statusCode = HttpStatus.conflict;
          }
          request.response.headers.contentType = ContentType.json;
          request.response.write('{}');
          await request.response.close();
        }
      }());
      final api = OpencodeV2Client(
        baseUrl: Uri.parse('http://127.0.0.1:${http.port}'),
        password: 'p',
      );
      addTearDown(api.close);
      final lanes = FakeLanesController('server', LaneState());
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(api),
          connectionManagerProvider.overrideWith(() => FakeConnectionManager()),
          lanesControllerProvider('server').overrideWith(() => lanes),
          handoffControllerProvider('server').overrideWith(_Handoff.new),
          outboxLogProvider.overrideWithValue((_) {}),
          progressPromptProvider.overrideWith((ref) async => 'system'),
        ],
      );
      addTearDown(container.dispose);
      container.read(outboxControllerProvider('server'));
      final outbox = container.read(
        outboxControllerProvider('server').notifier,
      );
      await outbox.restored;
      final id = await outbox.enqueue(
        sessionId: chatKey.sessionId,
        directory: '/project',
        text: 'tin khi bận',
        model: const ChatModel(providerId: 'test', modelId: 'm'),
        agent: 'build',
      );

      expect(await outbox.deliver(id), isFalse);
      // Before: OutboxStatus.failed with "POST …/prompt: HTTP 409 (1 lần)".
      expect(outbox.item(id)?.status, OutboxStatus.queued);
      expect(outbox.item(id)?.lastError, isNull);

      busy = false;
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'idle'},
        }),
      );
      for (
        var i = 0;
        i < 40 && outbox.item(id)?.status != OutboxStatus.accepted;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(outbox.item(id)?.status, OutboxStatus.accepted);
      expect(prompts, ['busy:409', 'idle:ok']);
    },
  );
}
