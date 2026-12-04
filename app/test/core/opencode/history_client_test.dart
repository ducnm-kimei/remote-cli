import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

void main() {
  test(
    'history passes the opaque cursor unchanged and supports next Link headers',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const cursor = 'opaque+/cursor==';
      final seen = <String?>[];
      server.listen((request) async {
        expect(request.method, 'GET');
        expect(request.uri.queryParameters['directory'], '/project có dấu');
        expect(request.uri.queryParameters['limit'], '100');
        seen.add(request.uri.queryParameters['before']);
        if (seen.length == 1) {
          request.response.headers.set('x-next-cursor', cursor);
        } else if (seen.length == 2) {
          request.response.headers.set(
            'link',
            '</session/ses_1/message?before=link%2Bcursor%3D>; rel="next"',
          );
        }
        request.response.write(
          jsonEncode([
            {
              'info': {
                'id': 'msg_${4 - seen.length}',
                'sessionID': 'ses_1',
                'role': 'user',
              },
              'parts': [],
            },
          ]),
        );
        await request.response.close();
      });
      final client = OpencodeClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      );
      final newest = await client.messagePage(
        'ses_1',
        directory: '/project có dấu',
      );
      expect(newest.nextCursor, cursor);
      final older = await client.messagePage(
        'ses_1',
        directory: '/project có dấu',
        before: newest.nextCursor,
      );
      expect(older.nextCursor, 'link+cursor=');
      final oldest = await client.messagePage(
        'ses_1',
        directory: '/project có dấu',
        before: older.nextCursor,
      );
      expect(oldest.hasMore, isFalse);
      expect(seen, [null, cursor, 'link+cursor=']);
    },
    timeout: const Timeout(Duration(seconds: 8)),
  );

  test('single-message repair encodes IDs, scopes the directory and validates response identity', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var calls = 0;
    server.listen((request) async {
      expect(request.method, 'GET');
      expect(request.uri.pathSegments, [
        'session',
        'ses_1',
        'message',
        'msg_a/b',
      ]);
      expect(request.uri.queryParameters, {'directory': '/project có dấu'});
      expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
      calls++;
      request.response.write(
        jsonEncode({
          'info': {
            'id': calls == 2 ? 'msg_other' : 'msg_a/b',
            'sessionID': calls == 3 ? 'ses_other' : 'ses_1',
            'role': 'assistant',
          },
          'parts': [
            {
              'id': 'prt_a',
              'messageID': 'msg_a/b',
              'type': 'text',
              'text': 'pong',
            },
          ],
        }),
      );
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    expect(
      (await client.message(
        'ses_1',
        'msg_a/b',
        directory: '/project có dấu',
      )).text,
      'pong',
    );
    await expectLater(
      client.message('ses_1', 'msg_a/b', directory: '/project có dấu'),
      throwsFormatException,
    );
    await expectLater(
      client.message('ses_1', 'msg_a/b', directory: '/project có dấu'),
      throwsFormatException,
    );
    expect(calls, 3);
  }, timeout: const Timeout(Duration(seconds: 8)));

  test('history rejects messages belonging to another session', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.write(
        '[{"info":{"id":"msg_1","sessionID":"ses_other","role":"user"},"parts":[]}]',
      );
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    await expectLater(
      client.messagePage('ses_1', directory: '/project'),
      throwsFormatException,
    );
  }, timeout: const Timeout(Duration(seconds: 8)));
}
