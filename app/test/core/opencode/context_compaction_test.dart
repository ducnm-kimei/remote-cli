import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';

class _BridgeClient extends BridgeSessionClient {
  _BridgeClient(super.bridge, super.backend, super.info);
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {};
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      [];
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async =>
      [];
}

void main() {
  late HttpServer server;
  late Uri baseUrl;
  late List<({String method, Uri uri, Object? body, String? auth})> requests;
  var busy = false;
  var waiting = false;
  Completer<void>? gate;
  setUp(() async {
    requests = [];
    busy = waiting = false;
    gate = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add((
        method: request.method,
        uri: request.uri,
        body: body.isEmpty ? null : jsonDecode(body),
        auth: request.headers.value(HttpHeaders.authorizationHeader),
      ));
      final path = request.uri.path;
      Object response;
      if (path.endsWith('/session/status')) {
        response = busy
            ? {
                'ses_1': {'type': 'busy'},
              }
            : {};
      } else if (path.endsWith('/session/active')) {
        response = {
          'data': busy
              ? {
                  'ses_1': {'type': 'running'},
                }
              : {},
        };
      } else if (path.endsWith('/permission')) {
        response = waiting
            ? [
                {'id': 'per_1', 'sessionID': 'ses_1'},
              ]
            : [];
      } else if (path.endsWith('/question')) {
        response = [];
      } else if (path.endsWith('/permission-request')) {
        response = {'data': []};
      } else if (path.endsWith('/form')) {
        response = {'data': []};
      } else if (path.endsWith('/summarize') || path.endsWith('/compact')) {
        if (gate != null) await gate!.future;
        response = path.startsWith('/api/')
            ? {
                'data': {'id': 'msg_compact'},
              }
            : true;
      } else {
        response = {'data': []};
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
  });

  const model = ChatModel(providerId: 'provider', modelId: 'model');
  test(
    'OpenCode v1 sends the native manual summarize request only on demand',
    () async {
      final client = OpencodeClient(baseUrl: baseUrl);
      expect(requests, isEmpty);
      await client.compactSession('ses_1', directory: '/project', model: model);
      final command = requests.singleWhere((row) => row.method == 'POST');
      expect(command.uri.path, '/session/ses_1/summarize');
      expect(command.uri.queryParameters, {'directory': '/project'});
      expect(command.body, {
        'providerID': 'provider',
        'modelID': 'model',
        'auto': false,
      });
    },
  );

  test('OpenCode v2 uses the authenticated native compact inbox without steering active work', () async {
    final client = OpencodeV2Client(baseUrl: baseUrl, password: 'fixture');
    await client.compactSession('ses_1', directory: '/project', model: model);
    final command = requests.singleWhere((row) => row.method == 'POST');
    expect(command.uri.path, '/api/session/ses_1/compact');
    expect(
      command.auth,
      'Basic ${base64Encode(utf8.encode('opencode:fixture'))}',
    );
    expect(command.body, {'id': startsWith('msg_'), 'delivery': 'queue'});
  });

  test(
    'fresh busy status and pending permissions prevent native compaction',
    () async {
      final client = OpencodeClient(baseUrl: baseUrl);
      busy = true;
      await expectLater(
        client.compactSession('ses_1', directory: '/project', model: model),
        throwsStateError,
      );
      busy = false;
      waiting = true;
      await expectLater(
        client.compactSession('ses_1', directory: '/project', model: model),
        throwsStateError,
      );
      expect(requests.where((row) => row.method == 'POST'), isEmpty);
    },
  );

  test('an in-flight compaction cannot be queued again', () async {
    final client = OpencodeClient(baseUrl: baseUrl);
    gate = Completer<void>();
    final first = client.compactSession(
      'ses_1',
      directory: '/project',
      model: model,
    );
    expect(
      () => client.compactSession('ses_1', directory: '/project', model: model),
      throwsStateError,
    );
    gate!.complete();
    await first;
    expect(requests.where((row) => row.method == 'POST'), hasLength(1));
  });

  for (final backend in [
    AgentBackendId.claude,
    AgentBackendId.antigravity,
    AgentBackendId.codex,
  ]) {
    for (final enabled in [false, true]) {
      test(
        '${backend.name}: native compaction follows explicit bridge capability $enabled',
        () async {
          final wire = RcBridgeClient(baseUrl: baseUrl, password: 'fixture');
          addTearDown(wire.close);
          final client = _BridgeClient(
            wire,
            backend,
            BridgeBackendInfo.fromJson({
              'id': backend.name,
              'installed': true,
              'capabilities': {
                'compact': enabled,
                if (backend == AgentBackendId.codex)
                  'protocol': 'app-server-v2-0.161.0',
              },
            }),
          );
          expect(client.supportsContextCompaction, enabled);
          final id = '${backend.name}:local-session';
          if (enabled) {
            await client.compactSession(id, directory: '/project');
            expect(requests.single.uri.path, '/sessions/local-session/compact');
            expect(requests.single.body, {});
          } else {
            expect(client.contextCompactionUnavailableReason, isNotEmpty);
            expect(
              () => client.compactSession(id, directory: '/project'),
              throwsUnsupportedError,
            );
            expect(requests, isEmpty);
          }
        },
      );
    }
  }
}
