import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:remote_cli/core/bridge/rc_bridge_client.dart';

// The history is derived from task 028's sanitized real Claude transcript.
Future<List<Map<String, dynamic>>> claudeBridgeFixture() async {
  final rows =
      (await File('../bridge/tests/fixtures/claude_session.jsonl')
              .readAsLines())
          .where((line) => line.trim().isNotEmpty)
          .map((line) => jsonDecode(line) as Map<String, dynamic>)
          .toList();
  final messages = <String, Map<String, dynamic>>{};
  final tools = <String, Map<String, dynamic>>{};
  for (final row in rows) {
    if (row['type'] != 'user' && row['type'] != 'assistant') continue;
    final message = row['message'] as Map<String, dynamic>;
    final id = (message['id'] ?? row['uuid']) as String;
    final content = message['content'];
    final blocks = content is String
        ? [
            {'type': 'text', 'text': content},
          ]
        : content as List;
    final parts = <Map<String, dynamic>>[];
    for (final (index, raw) in blocks.indexed) {
      final block = raw as Map;
      switch (block['type']) {
        case 'text':
        case 'thinking':
          parts.add({
            'id': '$id:$index',
            'type': block['type'] == 'thinking' ? 'reasoning' : 'text',
            'text': block['text'] ?? block['thinking'],
          });
        case 'tool_use':
          final part = <String, dynamic>{
            'id': block['id'],
            'type': 'tool',
            'tool': block['name'],
            'input': block['input'],
            'status': 'running',
          };
          tools[block['id'] as String] = part;
          parts.add(part);
        case 'tool_result':
          tools[block['tool_use_id']]?.addAll({
            'output': block['content'],
            'status': block['is_error'] == true ? 'error' : 'completed',
          });
      }
    }
    if (parts.isEmpty) continue;
    final previous = messages[id];
    messages[id] = {
      'id': id,
      'role': row['type'],
      'createdAt': row['timestamp'],
      'parts': [...?previous?['parts'] as List?, ...parts],
    };
  }
  return messages.values.toList();
}

class FakeBridge {
  FakeBridge({this.permissionAutomation = false});
  final bool permissionAutomation;
  bool autoAccess = false, autoMerge = false;
  final automationWrites = <Map<String, dynamic>>[];
  final automated = <String>{};
  static const directory = '/home/user/project';
  static const sessionId = '7df7203c-3928-4c5d-a4e4-b9dbdee5899b';
  final password = 'test-bridge-private';
  late HttpServer server;
  late RcBridgeClient client;
  List<Map<String, dynamic>> history = [];
  final pending = <Map<String, dynamic>>[];
  final responses = <HttpResponse>[];
  final requests = <String>[];
  final prompts = <Map<String, dynamic>>[];
  final decisions = <String>[];
  final accepted = <String>{};
  final connected = Completer<void>();
  var executions = 0, interrupts = 0, sequence = 0;
  var status = 'idle';
  bool dropNextPrompt = false;
  bool publishPrompts = true;
  int infoFailures = 0;
  bool authRequired = false;
  bool needsRecovery = false;
  bool autoRecover = false;
  bool reportsRecovery = true;
  String? sessionModel = 'haiku';
  int permissionStatus = 200;
  int replyStatus = 200;
  Completer<void>? eventsGate;
  Completer<void>? permissionGate;

  Map<String, dynamic> get session => {
    'id': sessionId,
    'backend': 'claude',
    'title': 'Rà soát đăng nhập',
    'directory': directory,
    'createdAt': '2026-12-05T10:00:00Z',
    'updatedAt': '2026-12-05T10:01:50Z',
    'status': status,
    if (sessionModel != null) 'model': sessionModel,
    if (reportsRecovery) 'needsRecovery': needsRecovery,
  };
  Map<String, dynamic> get info => {
    'version': '1.0.0',
    'pid': 42,
    'backends': [
      {
        'id': 'claude',
        'installed': true,
        'loggedIn': true,
        'version': '2.1.337',
        if (permissionAutomation)
          'capabilities': {
            'sessions': true,
            'history': true,
            'prompt': true,
            'interrupt': true,
            'permissions': true,
            'models': true,
            'permissionAutomation': true,
          },
      },
    ],
  };

  Future<void> start() async {
    history = await claudeBridgeFixture();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: password,
      retryDelay: (_) => const Duration(milliseconds: 10),
    );
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.headers.value(HttpHeaders.authorizationHeader) !=
        'Basic ${base64Encode(utf8.encode('rc:$password'))}') {
      request.response.statusCode = 401;
      await request.response.close();
      return;
    }
    final path = request.uri.path;
    requests.add('${request.method} $path');
    if (path == '/events') {
      await eventsGate?.future;
      request.response.bufferOutput = false;
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
      );
      request.response.write(': hb\n\n');
      await request.response.flush();
      responses.add(request.response);
      if (!connected.isCompleted) connected.complete();
      return;
    }
    final raw = await utf8.decoder.bind(request).join();
    final body = raw.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    Object result = <String, dynamic>{'ok': true};
    if (path == '/info') {
      if (infoFailures > 0) {
        infoFailures--;
        request.response.statusCode = 503;
        result = {
          'error': {'code': 'temporary', 'message': 'Tạm thời không khả dụng.'},
        };
      } else {
        result = info;
      }
    } else if (permissionAutomation && path.endsWith('/automation')) {
      if (request.method == 'POST') {
        automationWrites.add(Map.of(body));
        autoAccess = body['autoAccess'] as bool? ?? autoAccess;
        autoMerge = body['autoMerge'] as bool? ?? autoMerge;
        await sweepAutomation();
      }
      result = {
        'autoAccess': autoAccess,
        'autoMerge': autoMerge,
        'autoAccessSource': 'session',
        'autoMergeSource': 'session',
      };
    } else if (permissionAutomation && path == '/automation/evaluate') {
      result = {'decision': 'ask', 'reason': 'Yêu cầu cần duyệt tay'};
    } else if (path == '/sessions') {
      result = request.method == 'POST' ? session : [session];
      if (request.method == 'POST') {
        request.response.statusCode = 201;
        await emit('session.created', session);
      }
    } else if (path == '/sessions/$sessionId') {
      result = session;
    } else if (path.endsWith('/recover')) {
      needsRecovery = false;
    } else if (path.endsWith('/messages')) {
      final before = request.uri.queryParameters['before'];
      final end = before == null
          ? history.length
          : history.indexWhere((row) => row['id'] == before);
      final limit = int.parse(request.uri.queryParameters['limit'] ?? '100');
      result = end < 0 ? [] : history.sublist((end - limit).clamp(0, end), end);
    } else if (path.endsWith('/prompt')) {
      prompts.add(body);
      var recovered = false;
      if (authRequired) {
        request.response.statusCode = 401;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'error': {
              'code': 'auth_required',
              'message': 'CLI trên server chưa đăng nhập',
            },
          }),
        );
        await request.response.close();
        return;
      }
      if (needsRecovery) {
        if (!autoRecover) {
          request.response.statusCode = 409;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'error': {
                'code': 'claude_resume_incomplete',
                'message': 'Lượt chờ quyền bị gián đoạn.',
              },
            }),
          );
          await request.response.close();
          return;
        }
        needsRecovery = false;
        recovered = true;
        await emit('session.updated', session);
        await emit('session.recovered', {
          'promptId': body['id'],
          'message': 'Đã bỏ lượt công cụ dở dang và gửi tin của bạn',
        });
      }
      final duplicate = !accepted.add(body['id'] as String);
      if (!duplicate) executions++;
      if (dropNextPrompt) {
        dropNextPrompt = false;
        (await request.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      result = {
        'id': body['id'],
        'accepted': true,
        'duplicate': duplicate,
        if (recovered) 'recovered': true,
      };
      request.response.statusCode = 202;
      if (publishPrompts) {
        final message = <String, dynamic>{
          'id': body['id'],
          'role': 'user',
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'parts': [
            {'id': '${body['id']}:0', 'type': 'text', 'text': body['text']},
          ],
        };
        if (!history.any((row) => row['id'] == body['id'])) {
          history.add(message);
        }
        await emit('message.created', message);
      }
    } else if (path.endsWith('/interrupt')) {
      interrupts++;
      status = 'idle';
      await emit('session.status', {'status': 'idle'});
    } else if (path == '/permissions') {
      await permissionGate?.future;
      request.response.statusCode = permissionStatus;
      result = permissionStatus == 200
          ? pending
          : {
              'error': {'code': 'temporary', 'message': 'Unavailable'},
            };
    } else if (path.endsWith('/reply')) {
      final id = request.uri.pathSegments[1];
      decisions.add(body['decision'] as String);
      pending.removeWhere((row) => row['id'] == id);
      request.response.statusCode = replyStatus;
      if (replyStatus == 200) {
        await emit('permission.resolved', {
          'id': id,
          'decision': body['decision'],
        });
      } else {
        result = {
          'error': {
            'code': 'permission_not_found',
            'message': 'Yêu cầu quyền đã kết thúc.',
          },
        };
      }
    } else {
      request.response.statusCode = 404;
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(result));
    await request.response.close();
  }

  Future<void> emit(
    String type,
    Map<String, dynamic> data, {
    String? eventId,
    String sessionId = FakeBridge.sessionId,
  }) async {
    if (type == 'session.status') status = data['status'] as String;
    final event = {
      'id': eventId ?? 'event-${++sequence}',
      'type': type,
      'backend': 'claude',
      'sessionId': sessionId,
      'at': DateTime.now().toUtc().toIso8601String(),
      'data': data,
    };
    for (final response in responses.toList()) {
      response.add(utf8.encode('data: ${jsonEncode(event)}\n\n'));
      await response.flush();
    }
  }

  Future<void> ask({String id = 'permission-1'}) async {
    if (automated.contains(id)) return;
    final permission = <String, dynamic>{
      'id': id,
      'backend': 'claude',
      'sessionId': sessionId,
      'tool': 'Read',
      'input': {'file_path': '$directory/sample.txt'},
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    };
    pending.add(permission);
    if (permissionAutomation && autoAccess) {
      await sweepAutomation();
      return;
    }
    await emit('permission.requested', permission);
  }

  // Model bridge ownership at the HTTP/SSE boundary, never via an app reply.
  // Policy classification itself is covered by the real Python bridge tests.
  Future<void> sweepAutomation() async {
    if (!autoAccess) return;
    for (final row in pending.toList()) {
      if (row['tool'] != 'Read') continue;
      final id = row['id'] as String;
      pending.remove(row);
      if (!automated.add(id)) continue;
      decisions.add('once');
      await emit(
        replyStatus == 404 ? 'permission.resolved' : 'permission.automated',
        {'id': id, 'decision': 'once', 'label': 'Read'},
      );
    }
  }

  Future<void> close() async {
    for (final gate in [eventsGate, permissionGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await client.close();
    await server.close(force: true);
  }

  Future<void> dropEvents() async {
    final old = responses.toList();
    responses.clear();
    for (final response in old) {
      await response.close();
    }
  }
}
