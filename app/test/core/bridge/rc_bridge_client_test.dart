import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';

void main() {
  late HttpServer server;
  late RcBridgeClient client;
  late String password;
  late List<String> calls;
  late List<Map<String, dynamic>> bodies;
  final session = {
    'id': 's1',
    'backend': 'claude',
    'title': 'Test',
    'directory': '/home/user/project',
    'createdAt': '2026-12-05T00:00:00Z',
    'updatedAt': '2026-12-05T00:00:00Z',
    'status': 'idle',
    'model': 'haiku',
  };

  setUp(() async {
    password = DateTime.now().microsecondsSinceEpoch.toString();
    calls = [];
    bodies = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
      timeout: const Duration(milliseconds: 150),
      connectTimeout: const Duration(milliseconds: 150),
      idleTimeout: const Duration(milliseconds: 100),
      reconnectAutomatically: false,
    );
  });

  tearDown(() async {
    await client.close();
    await server.close(force: true);
  });

  void respond(HttpRequest request, Object body, {int status = 200}) {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    unawaited(request.response.close());
  }

  test('info reads bypass permissions, null for an older bridge', () async {
    bool? reported;
    server.listen((request) {
      respond(request, {
        'version': '1.5.4',
        'pid': 1,
        'backends': [],
        'bypassPermissions': ?reported,
      });
    });
    expect((await client.info()).bypassPermissions, isNull);
    for (final value in [true, false]) {
      reported = value;
      expect((await client.info()).bypassPermissions, value);
    }
  });

  test('set bypass permissions posts the switch', () async {
    server.listen((request) async {
      calls.add('${request.method} ${request.uri}');
      final raw = await utf8.decoder.bind(request).join();
      final body = jsonDecode(raw) as Map<String, dynamic>;
      bodies.add(body);
      respond(request, {'enabled': body['enabled']});
    });
    expect(await client.setBypassPermissions(true), isTrue);
    expect(await client.setBypassPermissions(false), isFalse);
    expect(calls, ['POST /bypass-permissions', 'POST /bypass-permissions']);
    expect(bodies, [
      {'enabled': true},
      {'enabled': false},
    ]);
  });

  test('force close tree follows bridge capability on reconnect', () async {
    var supported = true;
    server.listen((request) {
      respond(request, {
        'version': '1.5.4',
        'pid': 1,
        'backends': [],
        if (supported) 'forceCloseTree': true,
      });
    });
    await client.info();
    expect(client.forceCloseTree, isTrue);
    supported = false;
    await client.info();
    expect(client.forceCloseTree, isFalse);
  });

  test(
    'force archive sends only archived and force and keeps the warning',
    () async {
      server.listen((request) async {
        final raw = await utf8.decoder.bind(request).join();
        bodies.add(jsonDecode(raw) as Map<String, dynamic>);
        respond(request, {
          ...session,
          'archived': true,
          'archivedBy': 'manual',
          'warning': 'process_not_identified',
        });
      });
      final closed = await client.archiveSession('s1', true, force: true);
      expect(bodies.single, {'archived': true, 'force': true});
      expect(closed.archived, isTrue);
      expect(closed.warning, 'process_not_identified');
    },
  );

  test('attach and detach call the session endpoints', () async {
    server.listen((request) async {
      calls.add('${request.method} ${request.uri.path}');
      respond(request, {
        'attached': request.method == 'POST',
        'detached': request.method == 'DELETE',
        'status': 'ok',
      });
    });
    final attached = await client.attachSession('s1');
    final detached = await client.detachSession('s1');
    expect(attached['attached'], isTrue);
    expect(detached['detached'], isTrue);
    expect(calls, ['POST /sessions/s1/attach', 'DELETE /sessions/s1/attach']);
  });

  test('account APIs authenticate, preserve metadata and encode management requests', () async {
    final account = {
      'id': 'account',
      'label': 'Công việc',
      'configDir': '/home/fixture/.claude-work',
      'loggedIn': true,
      'createdBy': 'app',
      'hidden': false,
      'sessionCount': 12,
      'busy': true,
      'limit': {
        'blocked': true,
        'until': '2026-12-07T12:00:00Z',
        'scope': 'account',
        'warning': false,
      },
    };
    server.listen((request) async {
      expect(
        request.headers.value(HttpHeaders.authorizationHeader),
        'Basic ${base64Encode(utf8.encode('rc:$password'))}',
      );
      calls.add('${request.method} ${request.uri}');
      final raw = await utf8.decoder.bind(request).join();
      if (raw.isNotEmpty) bodies.add(jsonDecode(raw) as Map<String, dynamic>);
      respond(request, request.method == 'GET' ? [account] : account);
    });
    final rows = await client.accounts(includeHidden: true, refresh: true);
    expect(rows.single.createdBy, 'app');
    expect(rows.single.hidden, isFalse);
    expect(rows.single.sessionCount, 12);
    expect(rows.single.busy, isTrue);
    expect(rows.single.limit!.blocked, isTrue);
    expect(rows.single.limit!.resetsAt, DateTime.utc(2026, 12, 7, 12));
    expect(rows.single.limit!.scope, 'account');
    expect(rows.single.limit!.warning, isFalse);
    expect((await client.addAccount('Công việc')).id, 'account');
    await client.hideAccount('account /?');
    await client.restoreAccount('account');
    await client.logoutAccount('account');
    expect(bodies.single, {'label': 'Công việc'});
    expect(calls, [
      'GET /accounts?includeHidden=1&refresh=1',
      'POST /accounts',
      'DELETE /accounts/account%20%2F%3F?mode=hide',
      'POST /accounts/account/restore',
      'POST /accounts/account/logout',
    ]);
  });

  test('account limits prefer until and retain legacy reset field support', () {
    final reset = DateTime.utc(2026, 12, 7, 12);
    final limit = BridgeAccountLimit.fromJson({
      'blocked': false,
      'until': reset.toIso8601String(),
      'resetsAt': reset.add(const Duration(hours: 1)).toIso8601String(),
      'resetAt': reset.add(const Duration(hours: 2)).toIso8601String(),
      'scope': 'session',
      'warning': true,
    });
    expect(limit.resetsAt, reset);
    expect(limit.scope, 'session');
    expect(limit.warning, isTrue);
    expect(limit.blocked, isFalse);
    for (final field in ['resetsAt', 'resetAt']) {
      expect(
        BridgeAccountLimit.fromJson({field: reset.toIso8601String()}).resetsAt,
        reset,
      );
    }
    final unknown = BridgeAccountLimit.fromJson({'until': null});
    expect(unknown.resetsAt, isNull);
    expect(unknown.scope, isNull);
    expect(unknown.warning, isFalse);
  });

  test(
    'all v1 APIs authenticate and preserve normalized data and IDs',
    () async {
      server.listen((request) async {
        expect(
          request.headers.value(HttpHeaders.authorizationHeader),
          'Basic ${base64Encode(utf8.encode('rc:$password'))}',
        );
        calls.add('${request.method} ${request.uri}');
        final raw = await utf8.decoder.bind(request).join();
        if (raw.isNotEmpty) bodies.add(jsonDecode(raw) as Map<String, dynamic>);
        final path = request.uri.path;
        if (path == '/info') {
          respond(request, {
            'version': '1.0.0',
            'pid': 42,
            'backends': [
              {
                'id': 'claude',
                'installed': true,
                'loggedIn': true,
                'version': '2.1.337',
              },
            ],
          });
        } else if (path == '/sessions') {
          respond(
            request,
            request.method == 'POST' ? session : [session],
            status: request.method == 'POST' ? 201 : 200,
          );
        } else if (path.endsWith('/messages')) {
          respond(request, [
            {
              'id': 'm1',
              'role': 'assistant',
              'createdAt': '2026-12-05T00:00:00Z',
              'parts': [
                {'id': 'p1', 'type': 'reasoning', 'text': 'Think'},
                {'id': 'p2', 'type': 'text', 'text': 'pong'},
                {
                  'id': 't1',
                  'type': 'tool',
                  'tool': 'Read',
                  'input': {'file_path': 'sample.txt'},
                  'output': 'contents',
                  'status': 'completed',
                },
              ],
            },
          ]);
        } else if (path.endsWith('/prompt')) {
          respond(request, {
            'id': bodies.last['id'],
            'accepted': true,
            'duplicate': true,
          }, status: 202);
        } else if (path == '/permissions') {
          respond(request, [
            {
              'id': 'r1',
              'sessionId': 's1',
              'backend': 'claude',
              'tool': 'Bash',
              'input': {'command': 'pwd'},
              'createdAt': '2026-12-05T00:00:00Z',
            },
          ]);
        } else {
          respond(request, {'ok': true});
        }
      });
      expect((await client.info()).backends.single.loggedIn, isTrue);
      expect(
        (await client.sessions(backend: 'claude')).single.status,
        BridgeSessionStatus.idle,
      );
      expect(
        (await client.createSession(
          backend: 'claude',
          directory: '/home/user/project',
          model: 'haiku',
          title: 'Test',
        )).model,
        'haiku',
      );
      final messages = await client.messages(
        's1',
        limit: 2,
        before: 'cursor +/',
      );
      expect(messages.single.parts.map((p) => p.type), [
        BridgePartType.reasoning,
        BridgePartType.text,
        BridgePartType.tool,
      ]);
      expect(messages.single.parts.last.output, 'contents');
      expect(
        (await client.prompt('s1', id: 'stable-id', text: 'pong')).duplicate,
        isTrue,
      );
      await client.interrupt('s1');
      expect((await client.permissions()).single.tool, 'Bash');
      await client.replyPermission(
        'r1',
        BridgePermissionDecision.once,
        message: 'OK',
      );
      expect(
        calls,
        contains(
          'GET /sessions?backend=claude&limit=50&order=assistant_response',
        ),
      );
      expect(
        calls.any((call) => call.contains('before=cursor+%2B%2F')),
        isTrue,
      );
      expect(bodies[1], {'id': 'stable-id', 'text': 'pong'});
      expect(bodies.last, {'decision': 'once', 'message': 'OK'});
    },
  );

  test(
    'JSON bodies provide the UTF8 Content-Length required by rc-bridge',
    () async {
      const text = 'Trả lời pong 🙂';
      final expected = {'id': 'stable-id', 'text': text};
      server.listen((request) async {
        expect(request.headers.chunkedTransferEncoding, isFalse);
        final length = request.contentLength;
        expect(length, utf8.encode(jsonEncode(expected)).length);
        final raw = await request.fold<List<int>>(
          [],
          (bytes, chunk) => bytes..addAll(chunk),
        );
        expect(raw, hasLength(length));
        expect(jsonDecode(utf8.decode(raw)), expected);
        respond(request, {
          'id': 'stable-id',
          'accepted': true,
          'duplicate': false,
        }, status: 202);
      });
      expect(
        (await client.prompt('s1', id: 'stable-id', text: text)).accepted,
        isTrue,
      );
    },
  );

  test('structured errors include auth status and code', () async {
    server.listen(
      (request) => respond(request, {
        'error': {'code': 'unauthorized', 'message': 'Cần xác thực bridge.'},
      }, status: 401),
    );
    await expectLater(
      client.info(),
      throwsA(
        isA<RcBridgeException>()
            .having((e) => e.status, 'status', 401)
            .having((e) => e.code, 'code', 'unauthorized'),
      ),
    );
  });

  test('SSE accepts fragmented UTF8, comments and malformed frames', () async {
    server.listen((request) async {
      expect(request.uri.path, '/events');
      expect(request.headers.value(HttpHeaders.authorizationHeader), isNotNull);
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
      );
      final frame = utf8.encode(
        ': hb\n\ndata: invalid\n\ndata: {"id":"e1","type":"part.delta","backend":"claude","sessionId":"s1","at":"2026-12-05T00:00:00Z","data":{"delta":"Việt"}}\n\n',
      );
      for (final byte in frame) {
        request.response.add([byte]);
      }
      await request.response.close();
    });
    final frames = await client.events.toList();
    expect(
      frames.where((event) => event.backend.isNotEmpty).single.data['delta'],
      'Việt',
    );
  });

  test('SSE header timeout closes the pending connection', () async {
    server.listen((request) {});
    final errors = <Object>[];
    final done = Completer<void>();
    client.events.listen(
      (_) {},
      onError: (Object error) => errors.add(error),
      onDone: done.complete,
    );
    await done.future.timeout(const Duration(seconds: 1));
    expect(errors.single, isA<TimeoutException>());
  });

  test('SSE reconnects and close cancels its retry timer', () async {
    await client.close();
    client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
      retryDelay: (_) => const Duration(milliseconds: 5),
    );
    var opens = 0;
    var reconnects = 0;
    client.onReconnect = () => reconnects++;
    server.listen((request) async {
      opens++;
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
      );
      request.response.write(
        'data: {"id":"e$opens","type":"session.status","backend":"claude","sessionId":"s1","at":"2026-12-05T00:00:00Z","data":{"status":"idle"}}\n\n',
      );
      await request.response.close();
    });
    final seen = <BridgeEvent>[];
    final twice = Completer<void>();
    final subscription = client.events.listen((event) {
      if (event.backend.isEmpty) return;
      seen.add(event);
      if (seen.length == 2) twice.complete();
    });
    await twice.future.timeout(const Duration(seconds: 1));
    await client.close();
    await subscription.cancel();
    expect(reconnects, 1);
    expect(opens, 2);
    expect(seen.map((event) => event.id), ['e1', 'e2']);
  });

  test('REST timeout aborts requests that never send headers', () async {
    final entered = Completer<void>();
    server.listen((request) => entered.complete());
    final result = client.info();
    await entered.future;
    await expectLater(result, throwsA(isA<TimeoutException>()));
  });

  test('SSE reports recovery when the initial connection attempt failed', () async {
    await client.close();
    client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
      retryDelay: (_) => const Duration(milliseconds: 5),
    );
    var opens = 0;
    server.listen((request) async {
      request.response.bufferOutput = false;
      if (++opens == 1) {
        respond(request, {
          'error': {'code': 'temporary', 'message': 'Unavailable'},
        }, status: 503);
        return;
      }
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
      );
      request.response.write(': hb\n\n');
      await request.response.flush();
    });
    final states = <String>[];
    final errors = <Type>[];
    final recovered = Completer<void>();
    final subscription = client.events.listen((event) {
      states.add(event.type);
      if (event.type == 'reconnected') recovered.complete();
    }, onError: (Object error) => errors.add(error.runtimeType));
    await recovered.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        fail(
          'SSE recovery timed out: opens=$opens states=$states errors=$errors',
        );
      },
    );
    expect(states, ['reconnecting', 'reconnected']);
    await client.close();
    await subscription.cancel();
  });

  test(
    'closing client cancels REST and SSE while headers are pending',
    () async {
      var count = 0;
      final entered = Completer<void>();
      server.listen((request) {
        if (++count == 2) entered.complete();
      });
      final pending = client.info();
      final expected = expectLater(pending, throwsA(isA<HttpException>()));
      final events = client.events.toList();
      await entered.future;
      await client.close().timeout(const Duration(seconds: 1));
      await expected;
      expect(await events, isEmpty);
    },
  );

  test(
    'SSE idle timer includes heartbeat bytes and releases stalled stream',
    () async {
      server.listen((request) async {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(': hb\n\n');
        await request.response.flush();
      });
      final errors = <Object>[];
      final done = Completer<void>();
      final states = <String>[];
      client.events.listen(
        (event) => states.add(event.type),
        onError: (Object error) => errors.add(error),
        onDone: done.complete,
      );
      await done.future.timeout(const Duration(seconds: 1));
      expect(errors.single, isA<TimeoutException>());
      expect(states, contains('reconnecting'));
    },
  );

  test(
    'permissions skip a damaged record and tolerate absent optional fields',
    () async {
      server.listen(
        (request) => respond(request, [
          {
            'id': 'bad',
            'backend': 'claude',
            'sessionId': 's1',
            'tool': 'Edit',
            'input': 'malformed',
          },
          {
            'id': 'good',
            'backend': 'claude',
            'sessionId': 's1',
            'tool': 'Bash',
            'tool_use_id': 'tool-1',
          },
          {
            'id': 'edit',
            'backend': 'claude',
            'sessionId': 's1',
            'tool': 'Edit',
            'input': {'file_path': 'sample.dart'},
            'createdAt': 123,
            'toolUseId': {},
          },
        ]),
      );
      final permissions = await client.permissions();
      expect(permissions.map((request) => request.id), ['good', 'edit']);
      expect(permissions.first.input, isEmpty);
      expect(permissions.first.toolUseId, 'tool-1');
      expect(permissions.last.toolUseId, isNull);
    },
  );

  test('five HTTP 500 responses never report transport loss', () async {
    server.listen(
      (request) => respond(request, {
        'error': {'code': 'unavailable', 'message': 'Unavailable'},
      }, status: 500),
    );
    var failures = 0;
    var connectionFailures = 0;
    client.onTransportFailure = () => failures++;
    client.onConnectionFailure = () => connectionFailures++;
    for (var i = 0; i < 5; i++) {
      await expectLater(
        client.permissions(),
        throwsA(isA<RcBridgeException>()),
      );
    }
    expect(failures, 0);
    expect(connectionFailures, 0);
  });

  test(
    'socket failures notify the owner but health probes do not recurse',
    () async {
      await server.close(force: true);
      var failures = 0;
      client.onConnectionFailure = () => failures++;
      await expectLater(client.permissions(), throwsA(isA<SocketException>()));
      expect(failures, 1);
      await expectLater(client.messages('s1'), throwsA(isA<SocketException>()));
      expect(failures, 2);
      await expectLater(
        client.checkTransport(),
        throwsA(isA<SocketException>()),
      );
      expect(failures, 2);
      // The hung-daemon indicator stays false for socket errors, but the
      // connection owner must still hear that the HTTP path failed.
      expect(await client.probeHealth(), isTrue);
      expect(failures, 3);
    },
  );

  test(
    'REST deadlines do not interrupt the event stream or SSH transport',
    () async {
      server.listen((request) {});
      var failures = 0;
      client.onTransportFailure = () => failures++;
      for (var i = 0; i < 2; i++) {
        await expectLater(
          client.permissions(),
          throwsA(isA<TimeoutException>()),
        );
      }
      expect(failures, 0);
    },
  );

  test(
    'history has an independent timeout and does not count as transport loss',
    () async {
      final responses = <HttpResponse>[];
      server.listen((request) {
        responses.add(request.response);
      });
      var failures = 0;
      client.onTransportFailure = () => failures++;
      final history = client.messages('s1');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(responses, hasLength(1));
      responses.single.write('[]');
      await responses.single.close();
      expect(await history, isEmpty);
      expect(failures, 0);
    },
  );

  test(
    'five concurrent 401s register once and each request retries once',
    () async {
      final gate = Completer<void>();
      var registrations = 0;
      var authorized = false;
      var unauthorizedResponses = 0;
      var successResponses = 0;
      final authClient = RcBridgeClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        password: password,
        timeout: const Duration(seconds: 2),
        reconnectAutomatically: false,
        onUnauthorized: () async {
          registrations++;
          await gate.future;
          authorized = true;
          return true;
        },
      );
      addTearDown(authClient.close);
      server.listen((request) async {
        if (!authorized) {
          unauthorizedResponses++;
          respond(request, {
            'error': {'code': 'unauthorized', 'message': 'x'},
          }, status: 401);
          return;
        }
        successResponses++;
        respond(request, []);
      });
      final pending = [
        for (var index = 0; index < 5; index++) authClient.accounts(),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 50));
      gate.complete();
      await Future.wait(pending);
      expect(registrations, 1);
      expect(unauthorizedResponses, 5);
      expect(successResponses, 5);
    },
  );

  test(
    'a 401 after registration stops retries, reports rejection and cools down',
    () async {
      var registrations = 0;
      var rejected = 0;
      final authClient = RcBridgeClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        password: password,
        timeout: const Duration(seconds: 2),
        reconnectAutomatically: false,
        onUnauthorized: () async {
          registrations++;
          return false;
        },
        onAuthRejected: () => rejected++,
      );
      addTearDown(authClient.close);
      server.listen((request) {
        respond(request, {
          'error': {'code': 'unauthorized', 'message': 'x'},
        }, status: 401);
      });
      for (var index = 0; index < 2; index++) {
        await expectLater(
          authClient.info(),
          throwsA(
            isA<RcBridgeException>()
                .having((error) => error.code, 'code', 'bridge_auth_rejected')
                .having(
                  (error) => error.message,
                  'message',
                  'Bridge không chấp nhận mật khẩu của thiết bị này',
                ),
          ),
        );
      }
      // The second request is inside the 60-second cool-down: no second registration.
      expect(registrations, 1);
      expect(rejected, 2);
    },
  );

  test('identical concurrent session pages share one request', () async {
    final gate = Completer<void>();
    var requests = 0;
    server.listen((request) async {
      requests++;
      await gate.future;
      respond(request, []);
    });
    final pending = [
      for (var index = 0; index < 10; index++)
        client.sessionPage(backend: 'claude'),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 50));
    gate.complete();
    await Future.wait(pending);
    expect(requests, 1);
  });

  test(
    'close cancels an SSE retry waiting for an external health check',
    () async {
      server.listen((request) => respond(request, {}, status: 503));
      final entered = Completer<void>();
      final health = Completer<void>();
      final retrying =
          RcBridgeClient(
              baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
              password: password,
              retryDelay: (_) => Duration.zero,
            )
            ..beforeReconnect = () {
              if (!entered.isCompleted) entered.complete();
              return health.future;
            };
      final subscription = retrying.events.listen(
        (_) {},
        onError: (Object _) {},
      );
      await entered.future.timeout(const Duration(seconds: 1));
      await retrying.close().timeout(const Duration(seconds: 1));
      await subscription.cancel();
      health.complete();
    },
  );

  test('different session pages run at most two at a time', () async {
    var active = 0;
    var peak = 0;
    server.listen((request) async {
      active++;
      peak = active > peak ? active : peak;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      active--;
      respond(request, []);
    });
    await Future.wait([
      for (var index = 0; index < 8; index++)
        client.sessionPage(backend: 'claude', before: 'cursor-$index'),
    ]);
    expect(peak, lessThanOrEqualTo(2));
    expect(peak, greaterThan(1));
  });
}
