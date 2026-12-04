import 'dart:async';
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
}
