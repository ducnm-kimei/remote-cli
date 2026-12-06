import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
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
import '../../support/fake_ssh.dart';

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

typedef _Request = ({
  String method,
  String path,
  bool authenticated,
  Map<String, dynamic>? body,
});

void main() {
  for (final multiAgent in [false, true]) {
    for (final kind in ['text', 'image-only', 'image-caption']) {
      test(
        'outbox sends $kind through ${multiAgent ? 'MultiAgentClient' : 'v2'} with stable retry ID',
        () async {
          final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => http.close(force: true));
          final password = base64UrlEncode(
            List.generate(32, (_) => Random.secure().nextInt(256)),
          );
          final authorization =
              'Basic ${base64Encode(utf8.encode('opencode:$password'))}';
          final requests = <_Request>[];
          const sessionPath = '/api/session/${chatKey.sessionId}';
          const instructionsPath =
              '/api/experimental/session/${chatKey.sessionId}/instructions/entries/remote-cli-system';
          var failNextPrompt = true;
          unawaited(() async {
            await for (final request in http) {
              final rawBody = await utf8.decoder.bind(request).join();
              final authenticated =
                  request.headers.value(HttpHeaders.authorizationHeader) ==
                  authorization;
              requests.add((
                method: request.method,
                path: request.uri.path,
                authenticated: authenticated,
                body: rawBody.isEmpty ? null : jsonObject(jsonDecode(rawBody)),
              ));
              Object response = <String, dynamic>{};
              if (!authenticated) {
                request.response.statusCode = HttpStatus.unauthorized;
              } else if (request.method == 'POST' &&
                  request.uri.path == '$sessionPath/prompt') {
                if (failNextPrompt) {
                  failNextPrompt = false;
                  request.response.statusCode = HttpStatus.serviceUnavailable;
                }
              } else if (request.method == 'GET' &&
                  request.uri.path == '$sessionPath/message') {
                response = {'data': [], 'cursor': {}};
              } else if (!(request.method == 'POST' &&
                      (request.uri.path == '$sessionPath/agent' ||
                          request.uri.path == '$sessionPath/model')) &&
                  !(request.method == 'PUT' &&
                      request.uri.path == instructionsPath)) {
                request.response.statusCode = HttpStatus.notFound;
              }
              request.response.headers.contentType = ContentType.json;
              request.response.write(jsonEncode(response));
              await request.response.close();
            }
          }());

          final api = OpencodeV2Client(
            baseUrl: Uri.parse('http://127.0.0.1:${http.port}'),
            password: password,
          );
          addTearDown(api.close);
          final bridge = RcBridgeClient(
            baseUrl: api.baseUrl,
            password: password,
          );
          addTearDown(bridge.close);
          final OpencodeClient client = multiAgent
              ? MultiAgentClient(opencode: api, backends: {}, bridge: bridge)
              : api;
          final sftp = FakeRemoteSftp();
          final ssh = FakeSshConnection()..sftp = sftp;
          final manager = FakeConnectionManager()
            ..sshConnections['server'] = ssh;
          final container = ProviderContainer(
            overrides: [
              secureStoreProvider.overrideWithValue(FakeSecureStore()),
              laneClientProvider('server').overrideWithValue(client),
              connectionManagerProvider.overrideWith(() => manager),
              lanesControllerProvider(
                'server',
              ).overrideWith(() => FakeLanesController('server', LaneState())),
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
          const model = ChatModel(providerId: 'test', modelId: 'vision');
          final hasImage = kind != 'text';
          final text = kind == 'image-only' ? '' : 'Mô tả ảnh';
          final image = File('assets/cli/opencode.png');
          final attachments = [
            if (hasImage)
              ChatImageAttachment(
                localPath: image.path,
                filename: 'screen.png',
                mimeType: 'image/png',
                sizeBytes: await image.length(),
              ),
          ];
          final id = await outbox.enqueue(
            sessionId: chatKey.sessionId,
            directory: '/project',
            text: text,
            attachments: attachments,
            model: model,
            agent: 'build',
          );
          expect(await outbox.deliver(id), isFalse);
          expect(outbox.item(id)?.status, OutboxStatus.uncertain);
          expect(await outbox.retry(id), isTrue);
          expect(outbox.item(id)?.status, OutboxStatus.accepted);

          expect(
            requests.map((request) => request.authenticated),
            everyElement(isTrue),
          );
          expect(requests.map((request) => request.path), [
            '$sessionPath/agent',
            '$sessionPath/model',
            instructionsPath,
            '$sessionPath/prompt',
            '$sessionPath/message',
            '$sessionPath/agent',
            '$sessionPath/model',
            instructionsPath,
            '$sessionPath/prompt',
          ]);
          final prompts = requests
              .where((request) => request.path.endsWith('/prompt'))
              .toList();
          expect(
            prompts.map((request) => request.method),
            everyElement('POST'),
          );
          expect(prompts.map((request) => request.body?['id']), [id, id]);
          expect(
            requests
                .where((request) => request.path.endsWith('/agent'))
                .map((request) => request.body),
            everyElement({'agent': 'build'}),
          );
          expect(
            requests
                .where((request) => request.path.endsWith('/model'))
                .map((request) => request.body),
            everyElement({
              'model': {'id': 'vision', 'providerID': 'test'},
            }),
          );
          expect(
            requests
                .where((request) => request.path == instructionsPath)
                .map((request) => request.body),
            everyElement({'value': 'system'}),
          );
          expect(sftp.byteWrites, hasLength(hasImage ? 1 : 0));
          final remotePath = hasImage ? sftp.binaryFiles.keys.single : null;
          if (hasImage) {
            final sessionDirectory = base64UrlEncode(
              utf8.encode(chatKey.sessionId),
            ).replaceAll('=', '');
            expect(
              remotePath,
              startsWith('/project/.remotecli-attachments/$sessionDirectory/'),
            );
            expect(sftp.binaryFiles[remotePath], await image.readAsBytes());
          }
          for (final prompt in prompts) {
            expect(prompt.body, {
              'id': id,
              'text': text,
              if (hasImage)
                'files': [
                  {
                    'uri': Uri.file(remotePath!).toString(),
                    'name': 'screen.png',
                  },
                ],
            });
          }
        },
      );
    }
  }
}
