import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';

void main() {
  test('parses LF/CRLF/CR across every byte including UTF-8 and split CRLF', () async {
    for (final newline in ['\n', '\r\n', '\r']) {
      final bytes = utf8.encode(
        'data: {"type":"session.created","title":"Tiếng Việt"}$newline$newline',
      );
      final events = await parseSse(
        Stream.fromIterable(bytes.map((byte) => [byte])),
      ).toList();
      expect(events, [
        {'type': 'session.created', 'title': 'Tiếng Việt'},
      ]);
    }
  });

  test('joins multiline data, ignores comments and other SSE fields', () async {
    final events = await parseSse(
      Stream.fromIterable([
        utf8.encode(
          ': keepalive\r\nid: 2\r\nevent: ignored\r\ndata: {"type":\r',
        ),
        utf8.encode(
          '\ndata: "session.status",\r\ndata: "properties": {}}\r\n\r\n: ping\n\ndata:{"type":"server.connected"}\n\n',
        ),
      ]),
    ).toList();
    expect(events.map((event) => event['type']), [
      'session.status',
      'server.connected',
    ]);
  });

  test(
    'skips malformed and non-object JSON, discards incomplete EOF frames',
    () async {
      final events = await parseSse(
        Stream.value(
          utf8.encode(
            'data: bad\n\ndata: []\n\ndata\n\ndata: {"ok":true}\n\ndata: {"lost":true}\n',
          ),
        ),
      ).toList();
      expect(events, [
        {'ok': true},
      ]);
    },
  );

  test('backoff is capped at ten seconds', () {
    expect(
      List.generate(7, (attempt) => SseClient.backoffFor(attempt).inSeconds),
      [1, 2, 5, 10, 10, 10, 10],
    );
  });

  test(
    'retries HTTP failures and EOF, signals reconnection and closes on cancel',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      HttpResponse? active;
      server.listen((request) async {
        expect(request.uri.path, '/global/event');
        expect(request.headers.value('accept'), 'text/event-stream');
        requests++;
        if (requests <= 2) {
          request.response.statusCode = 503;
          await request.response.close();
        } else {
          active = request.response;
          active!.bufferOutput = false;
          active!.headers.contentType = ContentType('text', 'event-stream');
          active!.write(
            'data: {"payload":{"type":"server.connected","properties":{}}}\n\n',
          );
          await active!.flush();
        }
      });
      final delays = <int>[];
      final client = SseClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        retryDelay: (attempt) {
          delays.add(SseClient.backoffFor(attempt).inSeconds);
          return const Duration(milliseconds: 1);
        },
      );
      final types = <String>[];
      var first = Completer<void>();
      final subscription = client.events.listen((event) {
        types.add(event.type);
        if (event.type == 'server.connected' && !first.isCompleted) {
          first.complete();
        }
      });
      await first.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => fail(
          'Initial SSE: requests=$requests, events=$types, delays=$delays',
        ),
      );
      expect(delays, [1, 2]);
      expect(types, contains('reconnecting'));
      expect(types, contains('reconnected'));
      first = Completer<void>();
      await active!.close();
      await first.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => fail(
          'Reconnected SSE: requests=$requests, events=$types, delays=$delays',
        ),
      );
      expect(requests, 4);
      expect(delays.last, 1);
      await subscription.cancel();
      await client.close();
      await active?.close();
    },
  );

  test('cancelling during backoff interrupts the timer', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) {
      requests++;
      request.response.statusCode = 503;
      unawaited(request.response.close());
    });
    final client = SseClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    final retrying = Completer<void>();
    final subscription = client.events.listen((event) {
      if (event.type == 'reconnecting' && !retrying.isCompleted) {
        retrying.complete();
      }
    });
    await retrying.future.timeout(const Duration(seconds: 3));
    await subscription.cancel();
    await client.close().timeout(const Duration(milliseconds: 200));
    expect(requests, 1);
  });

  for (final failure in ['eof', 'http error', 'heartbeat timeout']) {
    test(
      'managed SSE reports $failure without retrying an obsolete tunnel',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var requests = 0;
        server.listen((request) async {
          requests++;
          final response = request.response;
          if (failure == 'http error') {
            response.statusCode = 503;
            await response.close();
            return;
          }
          response.bufferOutput = false;
          response.headers.contentType = ContentType('text', 'event-stream');
          response.write('data: {"type":"server.connected"}\n\n');
          await response.flush();
          if (failure == 'eof') await response.close();
        });
        final lost = Completer<void>();
        var losses = 0;
        final client =
            SseClient(
                baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
                idleTimeout: const Duration(milliseconds: 60),
                reconnectAutomatically: false,
              )
              ..onTransportFailure = () {
                losses++;
                if (!lost.isCompleted) lost.complete();
              };
        final subscription = client.events.listen((_) {});
        await lost.future.timeout(const Duration(seconds: 3));
        await client.close();
        await subscription.cancel();
        expect(losses, 1);
        expect(requests, 1);
      },
    );
  }

  test('managed SSE reports a server that never answers', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((_) => requests++);
    final lost = Completer<void>();
    final client =
        SseClient(
            baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
            connectTimeout: const Duration(seconds: 1),
            reconnectAutomatically: false,
          )
          ..onTransportFailure = () {
            if (!lost.isCompleted) lost.complete();
          };
    final subscription = client.events.listen((_) {});
    await lost.future.timeout(const Duration(seconds: 5));
    await client.close();
    await subscription.cancel();
    expect(requests, 1);
  });
}
