import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/backend_capabilities.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

void main() {
  test('wire bodies for prompt, all permission choices, question reply/reject and abort', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <({String path, Object? body})>[];
    server.listen((request) async {
      expect(request.uri.queryParameters['directory'], '/project có dấu');
      final text = await utf8.decoder.bind(request).join();
      requests.add((
        path: request.uri.path,
        body: text.isEmpty ? null : jsonDecode(text),
      ));
      if (request.uri.path.endsWith('/prompt_async')) {
        request.response.statusCode = 204;
      } else if (request.uri.path == '/session/status') {
        request.response.write('{}');
      } else if (request.uri.path == '/permission' ||
          request.uri.path == '/question') {
        request.response.write('[]');
      } else {
        request.response.write('true');
      }
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    const directory = '/project có dấu';
    await client.promptAsync(
      'ses_1',
      directory: directory,
      text: 'hello',
      messageId: 'msg_1',
      model: const ChatModel(providerId: 'provider', modelId: 'model'),
      agent: 'build',
    );
    await client.promptWithAttachments(
      'ses_1',
      directory: directory,
      text: 'Mô tả ảnh này',
      messageId: 'msg_image',
      attachments: const [
        ChatImageAttachment(
          localPath: '/device/image.png',
          filename: 'image.png',
          mimeType: 'image/png',
          sizeBytes: 12,
          remotePath: '/project/.remotecli-attachments/session/image one.png',
        ),
      ],
    );
    for (final reply in PermissionReply.values) {
      await client.replyPermission('per_1', reply, directory: directory);
    }
    await client.replyPermission(
      'per_2',
      PermissionReply.reject,
      directory: directory,
      message: 'Lý do',
    );
    await client.replyQuestion('que_1', [
      ['A', 'B'],
      ['Nhãn tự nhập'],
    ], directory: directory);
    await client.rejectQuestion('que_1', directory: directory);
    await client.abort('ses_1', directory: directory);
    expect(requests.first.body, {
      'messageID': 'msg_1',
      'parts': [
        {'type': 'text', 'text': 'hello'},
      ],
      'model': {'providerID': 'provider', 'modelID': 'model'},
      'agent': 'build',
    });
    expect(requests[1].body, {
      'messageID': 'msg_image',
      'parts': [
        {'type': 'text', 'text': 'Mô tả ảnh này'},
        {
          'type': 'file',
          'mime': 'image/png',
          'url':
              'file:///project/.remotecli-attachments/session/image%20one.png',
          'filename': 'image.png',
        },
      ],
    });
    expect(client.supportsImageInput, isTrue);
    expect(const BackendCapabilities.opencode().imageInput, isTrue);
    expect(
      const BackendCapabilities.opencode(imageInput: false).imageInput,
      isFalse,
    );
    expect(requests.sublist(2, 5).map((r) => r.body), [
      {'reply': 'once'},
      {'reply': 'always'},
      {'reply': 'reject'},
    ]);
    expect(requests[5].body, {'reply': 'reject', 'message': 'Lý do'});
    expect(requests[6].path, '/question/que_1/reply');
    expect(requests[6].body, {
      'answers': [
        ['A', 'B'],
        ['Nhãn tự nhập'],
      ],
    });
    expect(requests[7].path, '/question/que_1/reject');
    expect(requests[8].path, '/session/ses_1/abort');
    expect(requests[8].body, isNull);
    expect(requests.skip(9).map((request) => request.path), [
      '/session/status',
      '/permission',
      '/question',
    ]);
  });

  test('history limit, pending payloads and configured models/visible primary agents', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      expect(request.uri.queryParameters['directory'], '/project');
      final body = switch (request.uri.path) {
        '/session/ses_1/message' => [
          {
            'info': {'id': 'msg_1', 'role': 'user', 'future': true},
            'parts': [],
          },
        ],
        '/permission' => [
          {
            'id': 'per_1',
            'sessionID': 'ses_1',
            'permission': 'bash',
            'patterns': ['pwd'],
            'metadata': {'command': 'pwd'},
            'always': ['*'],
          },
        ],
        '/question' => [
          {
            'id': 'que_1',
            'sessionID': 'ses_1',
            'questions': [
              {
                'question': '?',
                'header': 'H',
                'options': [
                  {'label': 'A', 'description': 'd'},
                ],
                'custom': true,
              },
            ],
          },
        ],
        '/config/providers' => {
          'providers': [
            {
              'id': 'provider',
              'models': {
                'model': {'name': 'Model', 'future': 1},
              },
            },
          ],
          'default': {'provider': 'model'},
        },
        '/config' => {'model': 'provider/model', 'default_agent': 'plan'},
        '/agent' => [
          {'name': 'build', 'mode': 'primary'},
          {'name': 'plan', 'mode': 'all'},
          {'name': 'explore', 'mode': 'subagent'},
          {'name': 'internal', 'mode': 'primary', 'hidden': true},
        ],
        _ => null,
      };
      if (request.uri.path.endsWith('/message')) {
        expect(request.uri.queryParameters['limit'], '100');
      }
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    expect(
      (await client.messages('ses_1', directory: '/project')).single.info.id,
      'msg_1',
    );
    expect(
      (await client.permissionRequests(directory: '/project'))
          .single
          .metadata['command'],
      'pwd',
    );
    expect(
      (await client.questionRequests(directory: '/project'))
          .single
          .questions
          .single
          .custom,
      isTrue,
    );
    final options = await client.chatOptions(directory: '/project');
    expect(options.defaultModel!.id, 'provider/model');
    expect(options.models.single.name, 'Model');
    expect(options.defaultAgent, 'plan');
    expect(options.agents.map((a) => a.name), ['build', 'plan']);
  });
}
