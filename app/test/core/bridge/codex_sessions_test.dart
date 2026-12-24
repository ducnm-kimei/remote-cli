import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

// The wire fake exercises the real app adapter without a CLI or filesystem history.
class CodexWire extends RcBridgeClient {
  CodexWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final calls = <(String, String, Map<String, dynamic>?)>[];
  final histories = <String?>[];
  final pages = <String?>[];
  final pending = <Map<String, dynamic>>[];
  final stream = StreamController<BridgeEvent>.broadcast();
  String title = 'Codex fixture';
  bool archived = false;
  bool external = false;

  @override
  Stream<BridgeEvent> get events => stream.stream;

  @override
  Future<void> close() async {
    await stream.close();
    await super.close();
  }

  Map<String, dynamic> sessionRow(String id) => {
    'id': id,
    'backend': 'codex',
    'title': title,
    'archived': archived,
    'directory': '/fixture',
    'createdAt': '2026-12-08T00:00:00Z',
    'createdAtTrusted': true,
    'updatedAt': '2026-12-08T00:00:00Z',
    'status': external ? 'active' : 'idle',
    'liveOnTerminal': external,
    'liveKind': external ? 'interactive' : null,
    'state': external ? 'running' : 'idle',
  };

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    void Function(HttpHeaders)? onResponse,
  }) async {
    calls.add((method, path, body));
    if (path == '/models') {
      expect(query, {'backend': 'codex'});
      return [
        {
          'model': 'fixture-model',
          'displayName': 'Fixture Vision',
          'inputModalities': ['text', 'image'],
          'isDefault': true,
        },
        {
          'model': 'fixture-text',
          'displayName': 'Fixture Text',
          'inputModalities': ['text'],
          'isDefault': false,
        },
      ];
    }
    if (path == '/permissions') return pending.toList();
    if (path.startsWith('/permissions/') && path.endsWith('/reply')) {
      pending.removeWhere(
        (row) => row['id'] == Uri.decodeComponent(path.split('/')[2]),
      );
      return {'ok': true};
    }
    if (path == '/sessions' && method == 'POST') {
      expect(body!['backend'], 'codex');
      expect(body['directory'], '/fixture');
      expect(body.keys, isNot(contains('model')));
      return sessionRow('cdx:native');
    }
    if (path == '/sessions/cdx%3Anative/prompt') {
      return {'id': body!['id'], 'accepted': true, 'duplicate': false};
    }
    if (path.endsWith('/interrupt')) return {'ok': true};
    if (path == '/sessions/cdx%3Anative') {
      if (method == 'PATCH') {
        title = body?['title'] as String? ?? title;
        archived = body?['archived'] as bool? ?? archived;
      }
      if (method == 'DELETE') {
        expect(body, {'confirmed': true});
        return {'ok': true};
      }
      return sessionRow('cdx:native');
    }
    throw StateError('Unexpected fixture request: $method $path');
  }

  @override
  Future<BridgeSessionPage> sessionPage({
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
    bool archived = false,
    bool refresh = false,
  }) async {
    expect(backend, 'codex');
    if (archived) return const BridgeSessionPage([], null);
    pages.add(before);
    return BridgeSessionPage([
      BridgeSession.fromJson(
        sessionRow(before == null ? 'cdx:native' : 'cdx:older'),
      ),
    ], before == null ? 'next' : null);
  }

  @override
  Future<List<BridgeMessage>> messages(
    String sessionId, {
    int limit = 100,
    String? before,
  }) async {
    expect(sessionId, 'cdx:native');
    histories.add(before);
    return [
      BridgeMessage.fromJson({
        'id': before == null ? 'answer' : 'older',
        'role': 'assistant',
        'createdAt': '2026-12-08T00:00:00Z',
        'completedAt': '2026-12-08T00:00:02Z',
        'turnComplete': true,
        'finish': 'end_turn',
        'parts': [
          {'id': 'text', 'type': 'text', 'text': 'Fixture answer'},
        ],
      }),
    ];
  }
}

void main() {
  late CodexWire wire;
  late BridgeSessionClient client;
  setUp(() {
    wire = CodexWire();
    client = BridgeSessionClient(
      wire,
      AgentBackendId.codex,
      BridgeBackendInfo.fromJson({
        'id': 'codex',
        'installed': true,
        'capabilities': {
          'protocol': 'app-server-v2-0.161.0',
          'sessions': true,
          'history': true,
          'prompt': true,
          'interrupt': true,
          'permissions': true,
          'models': true,
          'rename': true,
          'delete': true,
          'imageInput': true,
          'archive': true,
          'complete': true,
        },
      }),
    );
  });
  tearDown(() async => wire.close());

  test(
    'Codex limits the list and keeps pagination for native history',
    () async {
      final created = await client.createSession('/fixture');
      expect(created.id, 'codex:cdx:native');
      expect(created.backend, AgentBackendId.codex);
      expect((await client.sessions('')).single.id, created.id);
      expect(client.hasMore, isFalse);
      expect(await client.loadMore(), isEmpty);
      expect(client.hasMore, isFalse);
      expect(wire.pages, [null]); // One window; no older page is requested.
      final history = await client.messagePage(
        created.id,
        directory: '/fixture',
        limit: 1,
      );
      expect(history.messages.single.info.turnComplete, isTrue);
      await client.messagePage(
        created.id,
        directory: '/fixture',
        before: history.nextCursor,
      );
      expect(wire.histories, [null, 'answer']);
      await client.promptAsync(
        created.id,
        directory: '/fixture',
        text: 'Continue',
        messageId: 'prompt',
      );
      await client.abort(created.id, directory: '/fixture');
      expect(wire.calls.any((call) => call.$2.endsWith('/interrupt')), isTrue);
    },
  );

  test('tool progress and item completion preserve ordering until the turn completes', () {
    final session = client.normalizeSession(
      BridgeSession.fromJson(wire.sessionRow('cdx:native')),
    );
    var state = laneSnapshot(
      projects: [],
      sessions: [session],
      statuses: {},
      permissions: [],
      questions: [],
      previous: LaneState(),
    );
    var sequence = 0;
    void receive(String type, Map<String, dynamic> data) {
      for (final event in client.normalizeEvent(
        BridgeEvent.fromJson({
          'id': '${++sequence}',
          'type': type,
          'backend': 'codex',
          'sessionId': 'cdx:native',
          'at': '2026-12-08T00:00:03Z',
          'data': data,
        }),
      )) {
        state = apply(state, event);
      }
    }

    receive('message.created', {
      'id': 'answer',
      'role': 'assistant',
      'createdAt': '2026-12-08T00:00:00Z',
      'parts': [],
    });
    receive('part.delta', {
      'messageId': 'answer',
      'partId': 'text',
      'type': 'text',
      'delta': 'Done',
    });
    receive('part.updated', {
      'messageId': 'answer',
      'part': {
        'id': 'tool',
        'type': 'tool',
        'tool': 'commandExecution',
        'status': 'completed',
        'output': 'ok',
      },
    });
    expect(state.lanes[session.id]!.lastAssistantResponse, isNull);
    receive('message.completed', {
      'messageId': 'answer',
      'completedAt': '2026-12-08T00:00:02Z',
      'turnComplete': true,
      'finish': 'end_turn',
    });
    expect(state.lanes[session.id]!.lastAssistantResponse?.id, 'answer');
    receive('session.error', {
      'code': 'codex_protocol_unsupported',
      'message': 'Giao thức Codex chưa được hỗ trợ',
    });
    expect(client.capabilities.prompt, isFalse);
    expect(client.capabilities.interrupt, isFalse);
  });
}
