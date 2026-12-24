import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_v2_adapter.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart' as chat;
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart' as lanes;
import 'package:remote_cli/features/lanes/lane_state.dart';

Object? fixture(String name) =>
    jsonDecode(File('test/fixtures/opencode_v2/$name.json').readAsStringSync());

class _FixtureClient extends OpencodeV2Client {
  _FixtureClient()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: '') {
    sessionId =
        jsonObject(jsonObject(fixture('session'))['data'])['id'] as String;
  }
  late final String sessionId;
  bool interrupted = false;
  final calls =
      <
        ({
          String method,
          String path,
          Map<String, String> query,
          Map<String, dynamic>? body,
        })
      >[];
  Object? Function(String method, String path, Map<String, String> query)?
  respond;

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    calls.add((method: method, path: path, query: query, body: body));
    if (respond != null) return respond!(method, path, query);
    if (method == 'POST' && path.endsWith('/interrupt')) interrupted = true;
    if (method == 'POST' && path.endsWith('/prompt')) interrupted = false;
    if (interrupted && method == 'GET') {
      if (path == '/session/active') return {'data': {}};
      if (path == '/permission/request' || path == '/form') return {'data': []};
    }
    if (method != 'GET') return fixture('queued_prompt');
    return switch (path) {
      '/model' => fixture('models'),
      '/model/default' => fixture('default_model'),
      '/agent' => fixture('agents'),
      '/provider' => fixture('providers'),
      '/config' => fixture('config'),
      '/session/active' => fixture('active'),
      '/permission/request' => fixture('global_permissions'),
      '/form' => fixture('global_forms'),
      _ when path.endsWith('/permission') => fixture('permissions'),
      _ when path.endsWith('/form') => fixture('forms'),
      _ when path == '/session/$sessionId' => fixture('archived_session'),
      _ => throw StateError('Unexpected fixture request: $method $path'),
    };
  }
}

void main() {
  test(
    'captured fixtures contain no developer home paths or credential fields',
    () {
      for (final file in Directory(
        'test/fixtures/opencode_v2',
      ).listSync().whereType<File>()) {
        if (!file.path.endsWith('.json')) continue;
        final source = file.readAsStringSync();
        final leaks = RegExp(
          r'/Users/|-----BEGIN .*PRIVATE KEY|"(?:authorization|password|apiKey|access_token|refresh_token)"\s*:',
          caseSensitive: false,
        ).hasMatch(source);
        expect(leaks, isFalse, reason: file.path);
      }
    },
  );
  test(
    'every event type in the checked-in v2 spec has an explicit disposition',
    () {
      final spec = jsonObject(
        jsonDecode(
          File('../docs/opencode-v2/openapi-2.4.4.json').readAsStringSync(),
        ),
      );
      final schemas = jsonObject(jsonObject(spec['components'])['schemas']);
      final alternatives = jsonObjects(jsonObject(schemas['V2Event'])['anyOf']);
      for (final alternative in alternatives) {
        final name = (alternative[r'$ref'] as String).split('/').last;
        final schema = jsonObject(schemas[name]);
        final type = jsonObject(jsonObject(schema['properties'])['type']);
        if (type['pattern'] != null) {
          continue; // rpc.* is intentionally ignored.
        }
        final value = jsonStrings(type['enum']).single;
        expect(
          v2HandledEventTypes.contains(value) ||
              v2IgnoredEventTypes.contains(value),
          isTrue,
          reason: value,
        );
      }
    },
  );

  test(
    'real failed/interrupted executions report errors or return to idle',
    () {
      final events = jsonObjects(fixture('events'));
      final adapter = OpencodeV2EventAdapter();
      final failed = events.firstWhere(
        (event) => event['type'] == 'session.execution.failed',
      );
      final mapped = OpencodeEvent.fromJson(adapter.convert(failed).single);
      final state = chat.apply(
        ChatState(sessionId: mapped.sessionID!, status: 'busy'),
        mapped,
      );
      expect(state.status, 'error');
      expect(state.sessionError, contains('Model unavailable'));
      final interrupted = events.firstWhere(
        (event) => event['type'] == 'session.execution.interrupted',
      );
      final stopped = OpencodeEvent.fromJson(
        adapter.convert(interrupted).single,
      );
      expect(stopped.type, 'session.status');
      expect(stopped.properties['status'], {
        'type': 'idle',
        'state': 'stopped',
      });
      final errorHistory = jsonObjects(
        jsonObject(fixture('failed_messages'))['data'],
      );
      final message = ChatMessage.fromJson(
        v2MessageJson(errorHistory.last, mapped.sessionID!),
      );
      expect(message.info.role, 'assistant');
      expect(message.info.error, state.sessionError);
    },
  );
  test(
    'real native history maps text, reasoning, tools, usage and model refs',
    () {
      final rows = jsonObjects(jsonObject(fixture('all_messages'))['data']);
      final messages = rows
          .map((row) => ChatMessage.fromJson(v2MessageJson(row, 'session')))
          .toList();
      final assistants = messages
          .where((message) => message.info.role == 'assistant')
          .toList();
      expect(assistants.last.text.toLowerCase(), contains('pong'));
      final tool = assistants
          .expand((m) => m.parts)
          .firstWhere((part) => part.type == 'tool');
      expect(tool.tool, 'shell');
      expect(tool.toolStatus, 'completed');
      expect(tool.input, containsPair('command', 'pwd'));
      expect(tool.toolState['output'], contains('/home/user'));
      expect(tool.data['callID'], isNotEmpty);
      expect(
        assistants.first.parts.any((part) => part.type == 'reasoning'),
        isTrue,
      );
      expect(assistants.first.info.model?.providerId, 'opencode');
      expect(assistants.first.info.model?.modelId, isNotEmpty);
      expect(assistants.first.info.completedAt, isNotNull);
      expect(assistants.first.info.totalTokens, greaterThan(0));
      expect(messages.every((m) => m.info.sessionId == 'session'), isTrue);
    },
  );

  test(
    'real SSE replays into the existing reducers and agrees with GET parts',
    () {
      final events = jsonObjects(fixture('events'));
      final sessionId =
          jsonObject(jsonObject(fixture('session'))['data'])['id'] as String;
      final adapter = OpencodeV2EventAdapter();
      var state = ChatState(sessionId: sessionId);
      var laneState = LaneState();
      var deltas = 0;
      var sawBusy = false;
      var sawPermission = false;
      var sawForm = false;
      var sawIdle = false;
      for (final raw in events.where(
        (event) => event['type'] != 'session.deleted',
      )) {
        for (final mapped in adapter.convert(raw)) {
          final event = OpencodeEvent.fromJson(mapped);
          state = chat.apply(state, event);
          laneState = lanes.apply(laneState, event);
          sawBusy |= state.busy;
          sawPermission |= state.requests.any((r) => r is PermissionRequest);
          sawForm |= state.requests.any((r) => r is QuestionRequest);
          sawIdle |= event.type == 'session.idle';
          if (event.type == 'message.part.delta') deltas++;
        }
      }
      expect(deltas, greaterThan(0));
      expect(sawBusy && sawPermission && sawForm && sawIdle, isTrue);
      expect(state.busy, isFalse);
      expect(state.requests, isEmpty);
      expect(laneState.lanes[sessionId]?.archivedAt, isNull);
      expect(laneState.lanes[sessionId]?.title, 'Renamed');
      final history = jsonObjects(jsonObject(fixture('all_messages'))['data'])
          .map((row) => ChatMessage.fromJson(v2MessageJson(row, sessionId)))
          .where((message) => message.info.role == 'assistant');
      for (final message in history) {
        final live = state.messages.firstWhere(
          (m) => m.info.id == message.info.id,
        );
        expect(live.text, message.text);
        expect(live.info.totalTokens, message.info.totalTokens);
        expect(
          live.parts.map((part) => part.id),
          message.parts.map((part) => part.id),
        );
        final liveTools = live.parts.where((p) => p.type == 'tool');
        for (final tool in liveTools) {
          final absolute = message.parts.firstWhere(
            (part) => part.id == tool.id,
          );
          expect(tool.tool, absolute.tool);
          expect(tool.toolStatus, absolute.toolStatus);
          expect(tool.toolState['output'], absolute.toolState['output']);
        }
      }
      expect(
        adapter.convert({'type': 'future.event', 'data': <String, dynamic>{}}),
        isEmpty,
      );
    },
  );

  test(
    'opaque history cursors omit order and terminate on an empty page',
    () async {
      final client = _FixtureClient();
      client.respond = (_, path, query) {
        if (path.endsWith('/message')) {
          return query.containsKey('cursor')
              ? fixture('older_messages')
              : fixture('messages');
        }
        return fixture('message_assistant');
      };
      final page = await client.messagePage(
        client.sessionId,
        directory: '/home/user',
        limit: 2,
      );
      expect(page.messages, hasLength(2));
      expect(client.calls.last.query, {'order': 'desc', 'limit': '2'});
      await client.messagePage(
        client.sessionId,
        directory: '/home/user',
        before: page.nextCursor,
      );
      expect(client.calls.last.query, {
        'cursor': page.nextCursor,
        'limit': '100',
      });
      final message = await client.message(
        client.sessionId,
        page.messages.first.info.id,
        directory: '/home/user',
      );
      expect(message.info.sessionId, client.sessionId);
      client.respond = (_, _, _) => {
        'data': <Object>[],
        'cursor': {'previous': null, 'next': null},
      };
      final empty = await client.messagePage(
        client.sessionId,
        directory: '/home/user',
      );
      expect(empty.hasMore, isFalse);
      expect(empty.limit, isNull);
    },
  );

  test(
    'unbounded history follows all v2 pages without repeating a cursor',
    () async {
      final client = _FixtureClient();
      var page = 0;
      client.respond = (_, _, _) {
        page++;
        return page == 1
            ? fixture('messages')
            : (page == 2
                  ? fixture('older_messages')
                  : {'data': [], 'cursor': {}});
      };
      final messages = await client.messages(
        client.sessionId,
        directory: '/home/user',
        limit: null,
      );
      expect(
        messages,
        hasLength(
          jsonObjects(jsonObject(fixture('all_messages'))['data']).length,
        ),
      );
      expect(client.calls, hasLength(3));
    },
  );

  test('prompt uses stable app ID, session model/agent, durable instructions and resume', () async {
    final client = _FixtureClient();
    client.setDefaultSystemPrompt(() async => 'Keep answers short.');
    const model = ChatModel(providerId: 'opencode', modelId: 'big-pickle');
    for (var i = 0; i < 2; i++) {
      await client.promptAsync(
        client.sessionId,
        directory: '/home/user',
        text: 'hello',
        messageId: 'msg_retry',
        model: model,
        agent: 'build',
      );
    }
    final prompts = client.calls
        .where((c) => c.path.endsWith('/prompt'))
        .toList();
    expect(
      prompts.map((c) => c.body),
      everyElement({'id': 'msg_retry', 'text': 'hello'}),
    );
    expect(client.calls.first.body, {'agent': 'build'});
    expect(client.calls[1].body, {
      'model': {'id': 'big-pickle', 'providerID': 'opencode'},
    });
    expect(client.calls[2].body, {'value': 'Keep answers short.'});
    await client.promptAsync(
      client.sessionId,
      directory: '/home/user',
      text: 'queued',
      noReply: true,
    );
    expect(client.calls.last.body?['resume'], isFalse);
    expect(client.calls.last.body?['id'], startsWith('msg_'));
    await client.abort(client.sessionId, directory: '/home/user');
    expect(
      client.calls.where((call) => call.path.endsWith('/interrupt')),
      hasLength(1),
    );
    client.setDefaultSystemPrompt(() async => null);
    await client.promptAsync(
      client.sessionId,
      directory: '/home/user',
      text: 'without instructions',
    );
    expect(client.calls[client.calls.length - 2].method, 'DELETE');
    expect(
      client.calls[client.calls.length - 2].path,
      endsWith('/instructions/entries/remote-cli-system'),
    );
    expect((await client.sessionStatus()).values.single.isBusy, isTrue);
  });

  test(
    'v2 image prompt uses file URI attachments and enforces size caps',
    () async {
      final client = _FixtureClient();
      expect(client.supportsImageInput, isTrue);
      final image = ChatImageAttachment(
        localPath: '/device/private/image.png',
        remotePath:
            '/home/user/workspace/.remotecli-attachments/session/image.png',
        filename: 'image.png',
        mimeType: 'image/png',
        sizeBytes: 128,
      );
      await client.promptAsync(
        client.sessionId,
        directory: '/home/user/workspace',
        text: 'Mô tả ảnh',
        messageId: 'msg_image',
        attachments: [image],
      );
      final prompt = client.calls.singleWhere(
        (call) => call.path.endsWith('/prompt'),
      );
      expect(prompt.path, '/session/${client.sessionId}/prompt');
      expect(prompt.body, {
        'id': 'msg_image',
        'text': 'Mô tả ảnh',
        'files': [
          {
            'uri': 'file:///home/user/workspace/.remotecli-attachments/session/image.png',
            'name': 'image.png',
          },
        ],
      });
      expect(prompt.body, isNot(contains('parts')));

      await expectLater(
        client.promptAsync(
          client.sessionId,
          directory: '/home/user/workspace',
          text: 'too large',
          attachments: [
            ChatImageAttachment(
              localPath: image.localPath,
              remotePath: image.remotePath,
              filename: image.filename,
              mimeType: image.mimeType,
              sizeBytes: maxChatImageBytes + 1,
            ),
          ],
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'permissions resolve an SSE-only request owner and send decision',
    () async {
      final client = _FixtureClient();
      final permission = jsonObjects(jsonObject(fixture('permissions'))['data'])
          .single;
      final mapped = PermissionRequest.fromJson(v2Permission(permission));
      expect(mapped.permission, 'bash');
      expect(mapped.patterns, ['pwd']);
      expect(mapped.always, ['pwd']);
      final sessionRequests = await client.sessionPermissions(client.sessionId);
      expect(sessionRequests.single.id, mapped.id);
      for (final reply in PermissionReply.values) {
        await client.replyPermission(mapped.id, reply, directory: '/home/user');
        expect(
          client.calls.last.path,
          '/session/${mapped.sessionId}/permission/${mapped.id}/reply',
        );
        expect(client.calls.last.body, {'decision': reply.name});
      }
      expect((await client.pendingPermissions()).single.id, mapped.id);
    },
  );

  test(
    'forms preserve field keys, labels/values, typed answers and cancellation',
    () async {
      final client = _FixtureClient();
      final form = (await client.sessionForms(client.sessionId)).single;
      expect(form.questions.first.options.single.label, 'An toàn');
      expect(form.questions[1].multiple, isTrue);
      expect(form.questions[2].options.map((o) => o.label), ['Có', 'Không']);
      final answers = [
        ['An toàn'],
        ['Unit'],
        ['Có'],
        ['2'],
        ['0.5'],
        ['ok'],
      ];
      expect(v2FormAnswer(form, answers), fixture('form_reply'));
      await client.replyQuestion(form.id, answers, directory: '/home/user');
      expect(client.calls.last.body, fixture('form_reply'));
      expect(
        client.calls.last.path,
        '/session/${form.sessionId}/form/${form.id}/reply',
      );
      await client.rejectQuestion(form.id, directory: '/home/user');
      expect(client.calls.last.method, 'DELETE');
      expect(
        client.calls.last.path,
        '/session/${form.sessionId}/form/${form.id}',
      );
      final invalid = [...answers]..[3] = ['not a number'];
      expect(() => v2FormAnswer(form, invalid), throwsFormatException);
      expect((await client.pendingQuestions()).single.id, form.id);
    },
  );

  test(
    'catalog and options adapt enabled models, agent IDs, costs and location',
    () async {
      final client = _FixtureClient();
      final options = await client.chatOptions(directory: '/home/user');
      expect(options.models, isNotEmpty);
      expect(options.agents.any((a) => a.name == 'build'), isTrue);
      expect(options.defaultAgent, 'build');
      expect(client.calls.first.query, {'location[directory]': '/home/user'});
      final wire = jsonObjects(jsonObject(fixture('models'))['data']);
      for (final model in options.models) {
        expect(
          wire.any(
            (row) =>
                row['id'] == model.modelId &&
                row['providerID'] == model.providerId &&
                row['enabled'] == true,
          ),
          isTrue,
        );
      }
      final catalog = await client.providerCatalog();
      expect(catalog.connectedIds, contains('opencode'));
      expect(catalog.freeModels, isNotEmpty);
      expect((await client.configuredProviders())['opencode'], isNotEmpty);
      expect(await client.serverConfig(), isA<Map<String, dynamic>>());
      expect(client.supportsProviderLogin, isFalse);
      expect(client.supportsDefaultModelUpdate, isFalse);
      expect(client.supportsTodos, isFalse);
      expect(
        await client.todos(client.sessionId, directory: '/home/user'),
        isEmpty,
      );
      expect(await client.supportsSessionArchive(), isTrue);
      final archived = await client.updateSession(
        client.sessionId,
        directory: '/home/user',
        title: 'Renamed',
        archivedAt: DateTime.now(),
      );
      expect(archived.archivedAt, isNotNull);
      expect(client.calls[client.calls.length - 2].body, {
        'title': 'Renamed',
        'archived': true,
      });
      await client.deleteSession(client.sessionId, directory: '/home/user');
      expect(client.calls.last.method, 'DELETE');
    },
  );
}
