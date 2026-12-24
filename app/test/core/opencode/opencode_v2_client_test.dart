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
  late HttpServer server;
  late String infoMode;
  late String password;
  late String authorization;
  Map<String, dynamic>? promptBody;
  String? promptMethod;
  final authorizationHeaders = <String?>[];

  setUp(() async {
    infoMode = 'json';
    password = _testPassword();
    authorization = 'Basic ${base64Encode(utf8.encode('opencode:$password'))}';
    promptBody = null;
    promptMethod = null;
    authorizationHeaders.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(() async {
      await for (final request in server) {
        authorizationHeaders.add(request.headers.value('authorization'));
        switch (request.uri.path) {
          case '/api/info':
            if (infoMode == 'timeout') {
              await Future<void>.delayed(const Duration(milliseconds: 150));
            }
            if (infoMode == 'unauthorized') {
              request.response.statusCode = HttpStatus.unauthorized;
              request.response.headers.contentType = ContentType.json;
              request.response.write('{"error":"Unauthorized"}');
            } else if (infoMode == 'html') {
              request.response.headers.contentType = ContentType.html;
              request.response.write('<html>web ui</html>');
            } else {
              request.response.headers.contentType = ContentType.json;
              request.response.write('{"version":"2.4.4"}');
            }
          case '/api/project':
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              '[{"id":"project-1","worktree":"/workspace"}]',
            );
          case '/api/session':
            request.response.headers.contentType = ContentType.json;
            if (request.method == 'POST') {
              final body = jsonDecode(
                await utf8.decoder.bind(request).join(),
              ) as Map<String, dynamic>;
              final directory =
                  (body['location'] as Map<String, dynamic>)['directory'];
              request.response.write(
                jsonEncode({
                  'data': {
                    'id': 'ses_created',
                    'projectID': 'project-1',
                    'title': body['title'] ?? 'Lane chưa có tiêu đề',
                    'location': {'directory': directory},
                  },
                }),
              );
            } else if (request.uri.queryParameters['cursor'] == null) {
              request.response.write(
                jsonEncode({
                  'data': [
                    {
                      'id': 'ses_first',
                      'projectID': 'project-1',
                      'title': 'First',
                      'location': {'directory': '/workspace'},
                    },
                  ],
                  'cursor': {'next': 'next-page'},
                }),
              );
            } else {
              request.response.write(
                jsonEncode({
                  'data': [
                    {
                      'id': 'ses_second',
                      'projectID': 'project-1',
                      'title': 'Second',
                      'location': {'directory': '/workspace'},
                    },
                  ],
                  'cursor': {'next': null},
                }),
              );
            }
          case '/api/session/ses_first':
            expect(request.method, 'GET');
            expect(
              request.uri.queryParameters['location[directory]'],
              '/workspace',
            );
            request.response.headers.contentType = ContentType.json;
            request.response.write('{"data":{"id":"ses_first"}}');
          case '/api/event':
            request.response.headers.contentType = ContentType(
              'text',
              'event-stream',
            );
            request.response.write(
              ': heartbeat\n\n'
              'data: {"id":"evt_1","type":"server.connected","location":{"directory":"/workspace"},"data":{"stream":"s1"}}\n\n'
              'data: {"id":"evt_2","type":"session.created","location":{"directory":"/workspace"},"data":{"sessionID":"ses_live","title":"Live lane","projectID":"project-1"}}\n\n',
            );
          case '/api/session/ses_image/prompt':
            promptMethod = request.method;
            promptBody = jsonDecode(
              await utf8.decoder.bind(request).join(),
            ) as Map<String, dynamic>;
            request.response.headers.contentType = ContentType.json;
            request.response.write('{}');
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      }
    }());
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('v2 attaches to one exact session in the shared workspace', () async {
    final client = OpencodeV2Client(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
    );
    addTearDown(client.close);
    expect(
      await client.attachSharedSession('ses_first', directory: '/workspace'),
      {'attached': true, 'status': 'already'},
    );
  });

  test('health distinguishes JSON, unauthorized, HTML and timeout', () async {
    final client = OpencodeV2Client(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
    );
    addTearDown(client.close);

    expect((await client.health()).version, '2.4.4');
    infoMode = 'unauthorized';
    await expectLater(
      client.health(),
      throwsA(
        isA<OpencodeHttpException>().having(
          (error) => error.statusCode,
          'status',
          HttpStatus.unauthorized,
        ),
      ),
    );
    infoMode = 'html';
    await expectLater(
      client.health(),
      throwsA(isA<OpencodeProtocolMismatchException>()),
    );
    infoMode = 'timeout';
    final timedClient = OpencodeV2Client(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
      timeout: const Duration(milliseconds: 20),
    );
    addTearDown(timedClient.close);
    await expectLater(timedClient.health(), throwsA(isA<TimeoutException>()));
  });

  test('v2 project/session endpoints unwrap envelopes and paginate', () async {
    final client = OpencodeV2Client(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
    );
    addTearDown(client.close);

    final projects = await client.projects();
    expect(projects.single.worktree, '/workspace');
    final sessions = await client.sessions('/workspace');
    expect(sessions.map((session) => session.id), ['ses_first', 'ses_second']);
    expect(sessions.first.directory, '/workspace');
    final created = await client.createSession('/workspace', title: 'New lane');
    expect(created.id, 'ses_created');
    expect(created.directory, '/workspace');
  });

  test(
    'SSE v2 sends Basic auth, skips heartbeats and maps session events',
    () async {
      final client = OpencodeV2Client(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        password: password,
      );
      addTearDown(client.close);
      final sse = SseClient(
        baseUrl: client.baseUrl,
        headers: client.requestHeaders,
        endpoint: client.eventPath,
        reconnectAutomatically: false,
      );
      final events = <OpencodeEvent>[];
      final gotCreated = Completer<void>();
      final subscription = sse.events.listen((event) {
        events.add(event);
        if (event.type == 'session.created' && !gotCreated.isCompleted) {
          gotCreated.complete();
        }
      });
      addTearDown(() async {
        await subscription.cancel();
        await sse.close();
      });
      await gotCreated.future.timeout(const Duration(seconds: 2));

      expect(events.map((event) => event.type), [
        'server.connected',
        'session.created',
      ]);
      expect(events.last.sessionID, 'ses_live');
      expect(
        events.last.properties['info'],
        containsPair('title', 'Live lane'),
      );
    },
  );

  test(
    'every API and SSE request carries the Basic authorization header',
    () async {
      final client = OpencodeV2Client(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        password: password,
      );
      addTearDown(client.close);
      await client.health();
      await client.projects();
      await client.sessions('/workspace');
      await client.createSession('/workspace');
      final sse = SseClient(
        baseUrl: client.baseUrl,
        headers: client.requestHeaders,
        endpoint: client.eventPath,
        reconnectAutomatically: false,
      );
      final subscription = sse.events.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await subscription.cancel();
      await sse.close();

      expect(authorizationHeaders, isNotEmpty);
      expect(authorizationHeaders, everyElement(authorization));
    },
  );

  test('v2 HTTP wire sends server file URIs as files, not v1 parts', () async {
    final client = OpencodeV2Client(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
    );
    addTearDown(client.close);
    expect(client.supportsImageInput, isTrue);
    await client.promptWithAttachments(
      'ses_image',
      directory: '/workspace',
      text: 'Mô tả ảnh',
      messageId: 'msg_image',
      noReply: true,
      attachments: [
        ChatImageAttachment(
          localPath: '/private/device/image.png',
          remotePath: '/workspace/.remotecli-attachments/ses_image/image.png',
          filename: 'image.png',
          mimeType: 'image/png',
          sizeBytes: 64,
        ),
      ],
    );

    expect(promptMethod, 'POST');
    expect(promptBody, {
      'id': 'msg_image',
      'text': 'Mô tả ảnh',
      'files': [
        {
          'uri': 'file:///workspace/.remotecli-attachments/ses_image/image.png',
          'name': 'image.png',
        },
      ],
      'resume': false,
    });
    expect(promptBody, isNot(contains('parts')));
    expect(authorizationHeaders.last, authorization);
  });
}

String _testPassword() =>
    base64UrlEncode(List<int>.generate(32, (_) => Random.secure().nextInt(256)))
        .replaceAll('=', '');
