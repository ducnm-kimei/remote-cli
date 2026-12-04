import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

void main() {
  test('new session and existing chat use the chosen custom model with no auth fields in payloads', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final bodies = <({String path, Map<String, dynamic> body})>[];
    final paths = <String>[];
    server.listen((request) async {
      final path = request.uri.path;
      paths.add(path);
      expect(request.uri.queryParameters['directory'], '/project');
      expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
      if (request.method == 'POST') {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        bodies.add((path: path, body: body));
      }
      final response = switch (path) {
        '/config/providers' => {
          'providers': [
            {
              'id': 'custom-lab',
              'models': {
                'family/model': {'name': 'Custom'},
              },
            },
          ],
          // This is not the selected provider; it is a default per provider.
          'default': {'unrelated': 'paid-model'},
        },
        '/config' => {
          'model': 'custom-lab/family/model',
          'default_agent': 'build',
        },
        '/agent' => [
          {'name': 'build', 'mode': 'primary'},
        ],
        '/session' => {'id': 'ses_new', 'directory': '/project'},
        _ => null,
      };
      if (path.endsWith('/prompt_async')) {
        request.response.statusCode = 204;
      } else {
        request.response.write(jsonEncode(response));
      }
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    final options = await client.chatOptions(directory: '/project');
    expect(options.defaultModel!.id, 'custom-lab/family/model');
    final session = await client.createSession('/project');
    await client.promptAsync(
      session.id,
      directory: '/project',
      text: 'Hello',
      model: options.defaultModel,
      agent: options.defaultAgent,
      messageId: 'msg_first',
    );
    await client.promptAsync(
      'ses_existing',
      directory: '/project',
      text: 'Next',
      model: options.defaultModel,
      agent: options.defaultAgent,
      messageId: 'msg_next',
    );
    expect(bodies.first.body, isEmpty);
    expect(bodies[1].body['model'], bodies[2].body['model']);
    expect(bodies[1].body, {
      'parts': [
        {'type': 'text', 'text': 'Hello'},
      ],
      'model': {'providerID': 'custom-lab', 'modelID': 'family/model'},
      'agent': 'build',
      'messageID': 'msg_first',
    });
    expect(
      paths.indexOf('/session'),
      lessThan(paths.indexOf('/session/ses_new/prompt_async')),
    );
    // Exact payload equality above also excludes key, headers and provider options.
  }, timeout: const Timeout(Duration(seconds: 8)));

  for (final configured in [true, false]) {
    test(
      'model resolution preserves configured custom IDs and does not choose an arbitrary provider (configured=$configured)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          request.response.write(
            jsonEncode(switch (request.uri.path) {
              '/config/providers' => {
                'providers': [],
                'default': {'unrelated': 'model'},
              },
              '/config' => {
                if (configured) 'model': 'custom-lab/uncatalogued/model',
              },
              '/agent' => [],
              _ => null,
            }),
          );
          await request.response.close();
        });
        final client = OpencodeClient(
          baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        );
        final options = await client.chatOptions(directory: '/project');
        expect(
          options.defaultModel?.id,
          configured ? 'custom-lab/uncatalogued/model' : null,
        );
      },
      timeout: const Timeout(Duration(seconds: 8)),
    );
  }
}
