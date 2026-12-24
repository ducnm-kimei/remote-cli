import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/history_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';

void main() {
  for (final v2 in [false, true]) {
    test(
      'history retains ${v2 ? 'v2 authentication' : 'v1 pagination'} with a separate read budget',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final source = v2
            ? OpencodeV2Client(
                baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
                password: 'fixture',
                timeout: const Duration(milliseconds: 30),
              )
            : OpencodeV1Client(
                baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
                timeout: const Duration(milliseconds: 30),
              );
        addTearDown(() async {
          source.close();
          await server.close(force: true);
        });
        server.listen((request) async {
          expect(
            request.headers.value(HttpHeaders.authorizationHeader),
            v2
                ? 'Basic ${base64Encode(utf8.encode('opencode:fixture'))}'
                : isNull,
          );
          expect(request.uri.queryParameters['limit'], '20');
          await Future<void>.delayed(const Duration(milliseconds: 100));
          request.response.headers.contentType = ContentType.json;
          if (!v2) request.response.headers.set('x-next-cursor', 'older');
          request.response.write(
            jsonEncode(v2 ? {'data': [], 'cursor': <String, dynamic>{}} : []),
          );
          await request.response.close();
        });
        final page = await historyClient(source)
            .messagePage('ses_history', directory: '/fixture', limit: 20);
        expect(page.messages, isEmpty);
        expect(page.nextCursor, v2 ? isNull : 'older');
        expect(source.timeout, const Duration(milliseconds: 30));
      },
    );
  }
}
