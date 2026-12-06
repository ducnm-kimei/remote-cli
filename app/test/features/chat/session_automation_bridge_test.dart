import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_secure_store.dart';
import 'shell_command_fixture.dart';

const _uuid = '7df7203c-3928-4c5d-a4e4-b9dbdee5899b';
const _localSession = 'default:$_uuid';
const _key = (serverId: 'server', sessionId: 'claude:$_localSession');

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Bridge automation timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// Uses the real bridge adapter, lane reducer, hub and automation controller.
// Account-prefixed wire IDs and an empty working directory reproduce task 047.
class _Bridge {
  late HttpServer server;
  late RcBridgeClient client;
  final streams = <HttpResponse>[];
  final pending = <Map<String, dynamic>>[];
  final replies = <({String path, Map<String, dynamic> body})>[];
  Completer<void>? eventGate, snapshotGate;
  int connections = 0, permissionReads = 0, sequence = 0;

  Map<String, dynamic> session(String id) => {
    'id': id,
    'backend': 'claude',
    'account': id.split(':').first,
    'title': 'Chat',
    'directory': '',
    'status': 'idle',
    'createdAt': '2026-12-06T00:00:00Z',
    'updatedAt': '2026-12-06T00:00:00Z',
  };

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: '',
      retryDelay: (_) => const Duration(milliseconds: 5),
    );
    server.listen((request) async {
      final segments = request.uri.pathSegments;
      if (request.uri.path == '/events') {
        await eventGate?.future;
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.bufferOutput = false;
        request.response.write(': connected\n\n');
        await request.response.flush();
        streams.add(request.response);
        connections++;
        return;
      }
      Object result = {'ok': true};
      if (request.uri.path == '/sessions') {
        result = [
          session(_localSession),
          session('work:$_uuid'),
          session('default:other'),
        ];
      } else if (segments.firstOrNull == 'sessions') {
        result = segments.last == 'messages' ? [] : session(segments[1]);
      } else if (request.uri.path == '/permissions') {
        permissionReads++;
        await snapshotGate?.future;
        result = pending.toList();
      } else if (segments.firstOrNull == 'permissions' &&
          segments.last == 'reply') {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        replies.add((path: request.uri.path, body: body));
        final id = segments[1];
        final permission = pending.firstWhere((p) => p['id'] == id);
        pending.remove(permission);
        await emit('permission.resolved', {
          'id': id,
          'decision': body['decision'],
        }, sessionId: permission['sessionId'] as String);
      } else {
        request.response.statusCode = 404;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(result));
      await request.response.close();
    });
  }

  Future<void> emit(
    String type,
    Map<String, dynamic> data, {
    String sessionId = _localSession,
  }) async {
    final event = {
      'id': 'e${++sequence}',
      'type': type,
      'backend': 'claude',
      'sessionId': sessionId,
      'at': DateTime.now().toUtc().toIso8601String(),
      'data': data,
    };
    for (final stream in streams.toList()) {
      stream.write('data: ${jsonEncode(event)}\n\n');
      await stream.flush();
    }
  }

  Future<void> ask(
    String id, {
    String sessionId = _localSession,
    String tool = 'Edit',
    Map<String, dynamic> input = const {'file_path': 'sample.dart'},
  }) async {
    final permission = {
      'id': id,
      'backend': 'claude',
      'sessionId': sessionId,
      'tool': tool,
      'input': input,
    };
    pending.add(permission);
    await emit('permission.requested', permission, sessionId: sessionId);
  }

  Future<void> disconnect() async {
    final old = streams.toList();
    streams.clear();
    for (final stream in old) {
      await stream.close();
    }
  }

  Future<void> close() async {
    for (final gate in [eventGate, snapshotGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await client.close();
    await server.close(force: true);
  }
}

void main() {
  late _Bridge fake;
  late ProviderContainer container;
  late SessionAutomationController automation;
  final diagnostics = <OpencodeDiagnostic>[];

  setUp(() async {
    diagnostics.clear();
    fake = _Bridge();
    await fake.start();
    final bridge = BridgeSessionClient(
      fake.client,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        opencodeDiagnosticsProvider.overrideWithValue(diagnostics.add),
        laneClientProvider('server').overrideWithValue(
          MultiAgentClient(
            opencode: null,
            backends: {AgentBackendId.claude: bridge},
            bridge: fake.client,
          ),
        ),
      ],
    );
    container.read(sessionAutomationHubProvider).attachServer('server');
    await _until(
      () =>
          fake.connections == 1 &&
          container.read(lanesControllerProvider('server')).hasSnapshot,
    );
    automation = container.read(sessionAutomationProvider(_key).notifier);
    await automation.restored;
  });

  tearDown(() async {
    container.dispose();
    await fake.close();
  });

  test('Claude default:uuid auto approves Edit/Write/Bash before chat opens, exactly once', () async {
    expect(sessionPolicyKey(_key), (
      serverId: 'server',
      backend: AgentBackendId.claude,
      sessionId: _localSession,
    ));
    await automation.setAutoAccess(true);
    for (final tool in ['Edit', 'Write', 'Bash']) {
      final id = 'default:$tool';
      await fake.ask(
        id,
        tool: tool,
        input: tool == 'Bash'
            ? {'command': 'npm test'}
            : {'file_path': 'sample.dart'},
      );
      await _until(
        () =>
            fake.replies.length == ['Edit', 'Write', 'Bash'].indexOf(tool) + 1,
      );
      await automation.settled('claude:$id');
      expect(fake.replies.last.path, '/permissions/default%3A$tool/reply');
      expect(fake.replies.last.body, {'decision': 'once'});
      expect(
        container.read(sessionAutomationProvider(_key)).visibleRequests,
        isEmpty,
      );
      await fake.emit('permission.requested', {
        'id': id,
        'backend': 'claude',
        'sessionId': _localSession,
        'tool': tool,
        'input': {'command': 'npm test'},
      });
    }
    // Mount chat only after the three real HTTP replies; no pending card returns.
    final chat = container.listen(chatControllerProvider(_key), (_, _) {});
    addTearDown(chat.close);
    await container.pump();
    expect(chat.read().requests, isEmpty);
    await container.read(lanesControllerProvider('server').notifier).refresh();
    expect(fake.replies, hasLength(3));
  });

  test('same uuid in another account, another session, and disabled flag do not POST', () async {
    await automation.setAutoAccess(true);
    for (final session in ['work:$_uuid', 'default:other']) {
      await fake.ask('p:$session', sessionId: session);
      final key = (serverId: 'server', sessionId: 'claude:$session');
      await _until(
        () => container.read(sessionAutomationProvider(key)).reasons.isNotEmpty,
      );
      expect(
        container.read(sessionAutomationProvider(key)).reasons.values.single,
        contains('đang tắt cho session này'),
      );
    }
    await automation.setAutoAccess(false);
    await fake.ask('disabled');
    await _until(
      () => container.read(sessionAutomationProvider(_key)).reasons.isNotEmpty,
    );
    expect(fake.replies, isEmpty);
    expect(
      diagnostics.where(
        (d) => d.event == 'permission.automation.policy_disabled',
      ),
      hasLength(3),
    );
    expect(
      diagnostics.every(
        (d) =>
            d.directory.isEmpty &&
            !jsonEncode(d.toJson()).contains('sample.dart'),
      ),
      isTrue,
    );
  });

  test('worktree inspection through permission.requested replies once without transcript changes', () async {
    await automation.setAutoAccess(true);
    final chat = container.listen(chatControllerProvider(_key), (_, _) {});
    addTearDown(chat.close);
    await container.pump();
    await _until(
      () =>
          container.read(sessionAutomationProvider(_key)).activity ==
          'Đang tự duyệt',
    );
    final before = chat.read();
    await fake.ask(
      'inspection',
      tool: 'Bash',
      input: {'command': workshopInspectionCommand},
    );
    await _until(() => fake.replies.isNotEmpty);
    await automation.settled('claude:inspection');
    await fake.emit('permission.requested', {
      'id': 'inspection',
      'backend': 'claude',
      'sessionId': _localSession,
      'tool': 'Bash',
      'input': {'command': workshopInspectionCommand},
    });
    await container.read(lanesControllerProvider('server').notifier).refresh();
    expect(fake.replies.single.path, '/permissions/inspection/reply');
    expect(fake.replies.single.body, {'decision': 'once'});
    expect(
      container.read(sessionAutomationProvider(_key)).visibleRequests,
      isEmpty,
    );
    expect(chat.read().requests, isEmpty);
    expect(chat.read().messages, before.messages);
    expect(chat.read().progressEntries, before.progressEntries);
    expect(
      chat.read().agentTimeline.items.map((item) => item.id),
      before.agentTimeline.items.map((item) => item.id),
    );
  });

  test('request concurrent with enabling access sends once', () async {
    await Future.wait([
      automation.setAutoAccess(true),
      fake.ask('toggle-race'),
    ]);
    await _until(() => fake.replies.isNotEmpty);
    await automation.settled('claude:toggle-race');
    await container.read(lanesControllerProvider('server').notifier).refresh();
    expect(fake.replies.single.body, {'decision': 'once'});
    expect(
      container.read(sessionAutomationProvider(_key)).visibleRequests,
      isEmpty,
    );
  });

  test('opening an empty-directory bridge chat cannot leave automation waiting forever', () async {
    await automation.setAutoAccess(true);
    final chat = container.listen(chatControllerProvider(_key), (_, _) {});
    addTearDown(chat.close);
    await container.pump();
    await _until(
      () =>
          container.read(sessionAutomationProvider(_key)).activity ==
          'Đang tự duyệt',
    );
    await fake.ask('chat-open');
    await _until(() => fake.replies.isNotEmpty);
    await automation.settled('claude:chat-open');
    expect(fake.replies.single.body, {'decision': 'once'});
    expect(chat.read().requests, isEmpty);
  });

  test('reconnect without chat waits for fresh permissions; expired ID is not posted', () async {
    await automation.setAutoAccess(true);
    container.read(automationForegroundProvider.notifier).set(false);
    await fake.ask('expired');
    await _until(
      () => container.read(sessionAutomationProvider(_key)).pending.isNotEmpty,
    );
    fake.eventGate = Completer<void>();
    await fake.disconnect();
    await _until(
      () => !container.read(sessionAutomationProvider(_key)).connected,
    );
    fake.pending.clear();
    await fake.ask(
      'after-reconnect',
    ); // Buffered by the bridge snapshot during the gap.
    container.read(automationForegroundProvider.notifier).set(true);
    await automation.settled('claude:expired');
    expect(fake.replies, isEmpty);
    // A successful HTTP refresh while SSE is still down must not resume POSTs.
    await container.read(lanesControllerProvider('server').notifier).refresh();
    await container.pump();
    expect(fake.replies, isEmpty);
    fake.snapshotGate = Completer<void>();
    final reads = fake.permissionReads;
    fake.eventGate!.complete();
    await _until(() => fake.permissionReads > reads && fake.connections == 2);
    expect(fake.replies, isEmpty);
    expect(
      container.read(sessionAutomationProvider(_key)).activity,
      'Tạm dừng: đang đồng bộ lại sau mất kết nối',
    );
    fake.snapshotGate!.complete();
    await _until(() => fake.replies.length == 1);
    await automation.settled('claude:after-reconnect');
    expect(fake.replies.single.path, '/permissions/after-reconnect/reply');
    expect(fake.replies.single.body, {'decision': 'once'});
    expect(
      container.read(sessionAutomationProvider(_key)).visibleRequests,
      isEmpty,
    );
  });
}
