import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';

void main() {
  late HttpServer server;
  late RcBridgeClient client;
  late List<Map<String, dynamic>> posts;
  late int permissionReads;
  var failTree = false;

  const edge = {
    'child': {'backend': 'claude', 'id': 'c'},
    'parent': {'backend': 'claude', 'id': 'p'},
  };

  Map<String, Map<String, dynamic>> rows(int count, {String title = 't'}) => {
    for (var i = 0; i < count; i++)
      'claude:s$i': {
        'backend': 'claude',
        'id': 's$i',
        'directory': '/home/user/project/$i',
        'title': '$title ${'x' * 80}',
        'explicitParent': false,
      },
  };

  void respond(HttpRequest request, Object body, {int status = 200}) {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    unawaited(request.response.close());
  }

  setUp(() async {
    posts = [];
    permissionReads = 0;
    failTree = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      if (request.uri.path == '/session-links/tree') {
        final body = jsonDecode(raw) as Map<String, dynamic>;
        posts.add(body);
        if (failTree) {
          respond(request, {
            'error': {'code': 'boom', 'message': 'x'},
          }, status: 500);
        } else if (body['final'] == false) {
          respond(request, {'etag': 'e1', 'partial': 1});
        } else if (body['version'] == 'v1') {
          respond(request, {
            'parents': [],
            'etag': 'e1',
            'version': 'v1',
            'unchanged': true,
          });
        } else {
          respond(request, {
            'parents': [edge],
            'etag': 'e1',
            'version': 'v1',
          });
        }
      } else if (request.uri.path == '/permissions') {
        permissionReads++;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        respond(request, []);
      } else {
        respond(request, {
          'version': '1.5.4',
          'pid': 1,
          'backends': [],
          'sessionTreeSync': true,
          'displaySessionTree': true,
        });
      }
    });
    client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'test',
      reconnectAutomatically: false,
    );
    await client.info();
  });

  tearDown(() async {
    await client.close();
    await server.close(force: true);
  });

  test('first sync is split into requests below 32 KB', () async {
    expect(await client.syncSessionTree(rows(600), 'a'), [edge]);
    expect(posts.length, greaterThan(1));
    for (final body in posts) {
      expect(utf8.encode(jsonEncode(body)).length, lessThan(32 * 1024));
    }
  });

  test('unchanged list sends nothing; a change sends only the delta', () async {
    final first = rows(3);
    await client.syncSessionTree(first, 'a');
    posts.clear();
    expect(await client.syncSessionTree(first, 'a'), [edge]);
    expect(posts, isEmpty);
    final next = Map.of(first)..remove('claude:s2');
    next['claude:s0'] = {...next['claude:s0']!, 'title': 'renamed'};
    expect(await client.syncSessionTree(next, 'b'), [edge]);
    expect(posts.single['etag'], 'e1');
    expect((posts.single['sessions'] as List).single['id'], 's0');
    expect(posts.single['remove'], ['claude:s2']);
  });

  test('a failed sync is rethrown, marked stale and retried', () async {
    await client.syncSessionTree(rows(1), 'a');
    failTree = true;
    await expectLater(
      client.syncSessionTree(rows(2), 'b'),
      throwsA(isA<RcBridgeException>()),
    );
    expect(client.sessionTreeStale, isTrue);
    failTree = false;
    expect(await client.syncSessionTree(rows(2), 'b'), [edge]);
    expect(client.sessionTreeStale, isFalse);
  });

  test('concurrent permission reads share one request', () async {
    await Future.wait([client.permissions(), client.permissions()]);
    expect(permissionReads, 1);
    await client.permissions();
    expect(permissionReads, 2);
  });
}
