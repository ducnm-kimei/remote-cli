import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/onboarding/temporary_prompt.dart';

void main() {
  test('temporary prompt sends ask permissions and preserves the server tool set on the wire', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    Map<String, dynamic>? sessionBody;
    Map<String, dynamic>? promptBody;
    var rejected = false;
    var deleted = false;
    server.listen((request) async {
      expect(request.uri.queryParameters['directory'], '/fixture');
      final text = await utf8.decoder.bind(request).join();
      final body = text.isEmpty
          ? null
          : jsonDecode(text) as Map<String, dynamic>;
      Object? response = true;
      switch (request.uri.path) {
        case '/session':
          sessionBody = body;
          response = {'id': 'ses_temp', 'directory': '/fixture'};
        case '/session/ses_temp/prompt_async':
          promptBody = body;
          request.response.statusCode = 204;
        case '/permission':
          response = [
            {'id': 'per_other', 'sessionID': 'ses_other'},
            if (!rejected) {'id': 'per_temp', 'sessionID': 'ses_temp'},
          ];
        case '/permission/per_temp/reply':
          expect(body?['reply'], 'reject');
          rejected = true;
        case '/session/ses_temp/message':
          response = [
            {
              'info': {
                'id': 'msg_temp',
                'sessionID': 'ses_temp',
                'role': 'assistant',
                'time': {'completed': 1},
              },
              'parts': [
                {'type': 'text', 'text': 'ok'},
              ],
            },
          ];
        case '/session/status':
          response = {
            'ses_temp': {'type': rejected ? 'idle' : 'busy'},
          };
        case '/session/ses_temp':
          expect(request.method, 'DELETE');
          deleted = true;
        default:
          fail('Unexpected request: ${request.uri.path}');
      }
      if (request.response.statusCode != 204) {
        request.response.write(jsonEncode(response));
      }
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    expect(
      await const TemporaryPromptRunner(
        pollInterval: Duration(milliseconds: 1),
      ).run(
        client: client,
        directory: '/fixture',
        model: const ChatModel(providerId: 'opencode', modelId: 'big-pickle'),
        prompt: 'ok',
        titlePrefix: 'setup-assistant',
      ),
      'ok',
    );
    expect(sessionBody?['permission'], [
      {'permission': '*', 'pattern': '*', 'action': 'ask'},
    ]);
    expect(promptBody!.containsKey('tools'), isFalse);
    expect(promptBody!['system'], contains(temporaryPromptSystem));
    expect(rejected, isTrue);
    expect(deleted, isTrue);
  });

  test('onboarding wire methods preserve auth indices and keep secrets out of errors', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <({String method, String path, Object? body})>[];
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add((
        method: request.method,
        path: request.uri.path,
        body: body.isEmpty ? null : jsonDecode(body),
      ));
      request.response.headers.contentType = ContentType.json;
      Object? result = true;
      switch (request.uri.path) {
        case '/provider':
          result = {
            'all': [],
            'connected': ['opencode'],
          };
        case '/provider/auth':
          result = {
            'openai': [
              {'type': 'api', 'label': 'API'},
              {'type': 'oauth', 'label': 'Headless'},
            ],
          };
        case '/provider/openai/oauth/authorize':
          result = {
            'url': 'https://example.test/device',
            'method': 'auto',
            'instructions': 'ABCD-EFGH',
          };
        case '/config':
          if (request.method == 'GET') result = {'model': 'existing/model'};
        case '/auth/broken':
          request.response.statusCode = 401;
          result = {'error': 'fixture-secret-must-not-be-logged'};
      }
      request.response.write(jsonEncode(result));
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    expect((await client.providerCatalog()).connectedIds, {'opencode'});
    expect(
      (await client.providerAuthMethods())['openai']![1].isHeadless,
      isTrue,
    );
    expect(
      (await client.authorizeProvider(
        providerId: 'openai',
        method: 1,
        inputs: {'deployment': 'enterprise'},
      )).method,
      'auto',
    );
    await client.providerOAuthCallback(providerId: 'openai', method: 1);
    await client.providerOAuthCallback(
      providerId: 'openai',
      method: 1,
      code: 'fixture-code',
    );
    await client.saveProviderApiKey('openai', 'fixture-key');
    await client.deleteProviderAuth('openai');
    expect((await client.serverConfig())['model'], 'existing/model');
    await client.setDefaultModel('opencode/free');
    expect(requests[2].body, {
      'method': 1,
      'inputs': {'deployment': 'enterprise'},
    });
    expect(requests[3].body, {'method': 1});
    expect(requests[4].body, {'method': 1, 'code': 'fixture-code'});
    expect(requests[5].method, 'PUT');
    expect(requests[5].body, {'type': 'api', 'key': 'fixture-key'});
    expect(requests[6].method, 'DELETE');
    expect(requests[8].method, 'PATCH');
    expect(requests[8].body, {'model': 'opencode/free'});
    await expectLater(
      client.saveProviderApiKey('broken', 'fixture-secret-must-not-be-logged'),
      throwsA(
        isA<OpencodeHttpException>().having(
          (e) => e.toString(),
          'safe error',
          isNot(contains('fixture-secret')),
        ),
      ),
    );
  });

  test(
    'OAuth callback cancellation closes an in-flight HTTP request promptly',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = Completer<void>();
      server.listen((request) async {
        await request.drain<void>();
        received.complete();
      });
      final client = OpencodeClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      );
      final cancel = Completer<void>();
      final callback = client.providerOAuthCallback(
        providerId: 'openai',
        method: 1,
        timeout: const Duration(minutes: 10),
        cancelWhen: cancel.future,
      );
      final check = expectLater(callback, throwsA(isA<HttpException>()));
      await received.future;
      cancel.complete();
      await check.timeout(const Duration(seconds: 2));
    },
  );

  test('OAuth callback requires a true success response', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.write('false');
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    await expectLater(
      client.providerOAuthCallback(providerId: 'openai', method: 0),
      throwsFormatException,
    );
  });
}
