import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

void main() {
  Future<OpencodeClient> serve(
    void Function(HttpRequest) handler, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen(handler);
    return OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      timeout: timeout,
    );
  }

  test('reads healthy and version from HTTP 200', () async {
    final client = await serve((request) {
      request.response.write('{"healthy":true,"version":"1.19.6"}');
      unawaited(request.response.close());
    });
    final health = await client.health();
    expect(health.healthy, isTrue);
    expect(health.version, '1.19.6');
  });

  test('attaches only to the selected shared session', () async {
    final client = await serve((request) {
      expect(request.method, 'GET');
      expect(request.uri.queryParameters['directory'], '/work/project');
      request.response.write('{"id":"ses_selected"}');
      unawaited(request.response.close());
    });
    final attached = await client.attachSharedSession(
      'ses_selected',
      directory: '/work/project',
    );
    expect(attached['attached'], isTrue);
    await expectLater(
      client.attachSharedSession('ses_other', directory: '/work/project'),
      throwsFormatException,
    );
  });

  test('rejects non-200 and redirects without following them', () async {
    final client = await serve((request) {
      request.response.statusCode = 302;
      request.response.headers.set('location', 'http://invalid.example');
      unawaited(request.response.close());
    });
    await expectLater(client.health(), throwsA(isA<HttpException>()));
  });

  test('rejects invalid health JSON', () async {
    final client = await serve((request) {
      request.response.write('{"healthy":"true"}');
      unawaited(request.response.close());
    });
    await expectLater(client.health(), throwsFormatException);
  });

  test('bounds response wait and closes stalled HTTP requests', () async {
    final client = await serve(
      (_) {},
      timeout: const Duration(milliseconds: 50),
    );
    await expectLater(client.health(), throwsA(isA<TimeoutException>()));
  });

  test('lane endpoints encode directory, project scope, optional title and request IDs', () async {
    const directory = '/workspace/project có dấu & branch';
    final seen = <String>[];
    final client = await serve((request) async {
      final path = request.uri.path;
      seen.add('${request.method} $path');
      if (path != '/project') {
        expect(request.uri.queryParameters['directory'], directory);
      }
      switch (path) {
        case '/project':
          request.response.write(
            '[{"id":"p","worktree":"/workspace/project","future":true}]',
          );
        case '/session':
          if (request.method == 'POST') {
            final body = jsonDecode(await utf8.decoder.bind(request).join());
            expect(
              body,
              seen.where((entry) => entry == 'POST /session').length == 1
                  ? {'title': 'Test lane'}
                  : {},
            );
            request.response.write(
              '{"id":"ses_1","title":"Test lane","future":[]}',
            );
          } else {
            expect(request.uri.queryParameters['scope'], 'project');
            request.response.write(
              '[{"id":"ses_1","directory":"/workspace/project"}]',
            );
          }
        case '/session/status':
          request.response.write(
            '{"ses_1":{"type":"retry","attempt":2,"future":true}}',
          );
        case '/permission':
          request.response.write(
            '[{"id":"per_1","sessionID":"ses_1","new":42}]',
          );
        case '/question':
          request.response.write(
            '[{"id":"que_1","sessionID":"ses_1","questions":[]}]',
          );
        case '/session/ses_1':
          expect(request.method, 'DELETE');
          request.response.write('true');
      }
      await request.response.close();
    });
    expect((await client.projects()).single.id, 'p');
    expect((await client.sessions(directory)).single.id, 'ses_1');
    expect(
      (await client.createSession(directory, title: ' Test lane ')).id,
      'ses_1',
    );
    await client.createSession(directory, title: ' ');
    expect(
      (await client.sessionStatus(directory: directory))['ses_1']!.isBusy,
      isTrue,
    );
    expect(
      (await client.pendingPermissions(directory: directory)).single.id,
      'per_1',
    );
    expect(
      (await client.pendingQuestions(directory: directory)).single.id,
      'que_1',
    );
    await client.deleteSession('ses_1', directory: directory);
    expect(seen, hasLength(8));
  });

  test('global sessions follow numeric cursors, keep archives and children, and deduplicate', () async {
    final queries = <Map<String, String>>[];
    final client = await serve((request) {
      expect(request.uri.path, '/experimental/session');
      queries.add(request.uri.queryParameters);
      if (queries.length == 1) {
        request.response.headers.set('x-next-cursor', '1234');
        request.response.write(
          '[{"id":"root","time":{"updated":2000}},'
          '{"id":"child","parentID":"root"}]',
        );
      } else {
        request.response.write(
          '[{"id":"root","time":{"updated":2000}},'
          '{"id":"archived","time":{"archived":1000}}]',
        );
      }
      unawaited(request.response.close());
    });
    final sessions = (await client.globalSessions())!;
    expect(sessions.map((row) => row.id), ['root', 'child', 'archived']);
    expect(sessions[1].parentId, 'root');
    expect(sessions.last.archivedAt, isNotNull);
    expect(queries, [
      {'limit': '200', 'archived': 'true'},
      {'limit': '200', 'archived': 'true', 'cursor': '1234'},
    ]);
  });

  test(
    'global sessions accept Link pagination and reject repeated cursors',
    () async {
      final cursors = <String?>[];
      final client = await serve((request) {
        cursors.add(request.uri.queryParameters['cursor']);
        request.response.headers.set(
          'link',
          '</experimental/session?cursor=1234>; rel="next"',
        );
        request.response.write('[{"id":"ses_1"}]');
        unawaited(request.response.close());
      });
      await expectLater(client.globalSessions(), throwsFormatException);
      expect(cursors, [null, '1234']);
    },
  );

  for (final status in [404, 405, 501, 200]) {
    test('global sessions cache unsupported route (HTTP $status)', () async {
      var requests = 0;
      final client = await serve((request) {
        requests++;
        request.response.statusCode = status;
        if (status == 200) request.response.write('<html>OpenCode</html>');
        unawaited(request.response.close());
      });
      expect(await client.globalSessions(), isNull);
      expect(await client.globalSessions(), isNull);
      expect(requests, 1);
    });
  }

  test(
    'global server failures are retried rather than cached as unsupported',
    () async {
      var requests = 0;
      final client = await serve((request) {
        requests++;
        request.response.statusCode = requests == 1 ? 500 : 200;
        request.response.write('[]');
        unawaited(request.response.close());
      });
      await expectLater(
        client.globalSessions(),
        throwsA(isA<OpencodeHttpException>()),
      );
      expect(await client.globalSessions(), isEmpty);
      expect(requests, 2);
    },
  );

  test(
    'status and pending requests also support the default directory',
    () async {
      final client = await serve((request) {
        expect(request.uri.queryParameters, isEmpty);
        request.response.write(
          request.uri.path == '/session/status' ? '{}' : '[]',
        );
        unawaited(request.response.close());
      });
      expect(await client.sessionStatus(), isEmpty);
      expect(await client.pendingPermissions(), isEmpty);
      expect(await client.pendingQuestions(), isEmpty);
    },
  );

  test(
    'updates session title/archive and detects archive support in doc',
    () async {
      final requests = <String>[];
      final client = await serve((request) async {
        requests.add('${request.method} ${request.uri.path}');
        if (request.uri.path == '/doc') {
          request.response.write(
            jsonEncode({
              'paths': {
                '/session/{sessionID}': {
                  'patch': {
                    'requestBody': {
                      'content': {
                        'application/json': {
                          'schema': {
                            'type': 'object',
                            'properties': {
                              'time': {
                                'type': 'object',
                                'properties': {
                                  'archived': {'type': 'number'},
                                },
                              },
                            },
                          },
                        },
                      },
                    },
                  },
                },
              },
            }),
          );
        } else {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          expect(body['title'], 'Renamed');
          expect((body['time'] as Map)['archived'], 1234);
          request.response.write(
            '{"id":"ses_1","directory":"/workspace/project","title":"Renamed","time":{"archived":1234}}',
          );
        }
        await request.response.close();
      });
      expect(await client.supportsSessionArchive(), isTrue);
      final updated = await client.updateSession(
        'ses_1',
        directory: '/workspace/project',
        title: 'Renamed',
        archivedAt: DateTime.fromMillisecondsSinceEpoch(1234, isUtc: true),
      );
      expect(updated.title, 'Renamed');
      expect(
        updated.archivedAt,
        DateTime.fromMillisecondsSinceEpoch(1234, isUtc: true),
      );
      expect(requests, ['GET /doc', 'PATCH /session/ses_1']);
    },
  );
}
