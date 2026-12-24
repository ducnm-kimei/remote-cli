import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/outbox_store.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/terminal_queue_controller.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_tree_guard.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _NoHandoff extends HandoffController {
  _NoHandoff() : super('server');
  @override
  Map<String, LaneHandoffState> build() => {};
  @override
  Future<bool> beforeSend(
    String id,
    String text, {
    ChatModel? model,
    String? agent,
  }) async => false;
}

// Only the CLI's HTTP contract is simulated. The app uses its real v1/v2/bridge
// transports, shared delivery reservation, controller and durable outbox.
class _Wire {
  _Wire(this.kind, {this.shared = true, this.guarded = false});
  final String kind;
  final bool shared;
  final bool guarded;
  bool get v2 => kind == 'v2';
  bool get native => kind == 'v1' || v2;
  String get localId => native ? 'ses_chat' : 'fixture-conversation';
  String get id => native ? localId : '$kind:$localId';
  String get path =>
      native ? '${v2 ? '/api' : ''}/session/$localId' : '/sessions/$localId';
  late HttpServer server;
  late RcBridgeClient bridge;
  late OpencodeClient selected;
  late OpencodeClient client;
  Completer<void>? stopGate;
  Completer<void>? promptGate;
  final stopped = Completer<void>();
  final prompts = <Map<String, dynamic>>[];
  final accepted = <String>{};
  final history = <Map<String, dynamic>>[];
  var aborts = 0, executions = 0, delayedBusyReads = 0;
  var busy = false, stopping = false, failStop = false;
  var failPromptStatus = 0;
  final requests = <String>[];

  Map<String, dynamic> get session => {
    'id': localId,
    'backend': kind,
    'directory': '/project',
    'title': 'Fixture',
    'createdAt': '2026-12-07T00:00:00Z',
    'updatedAt': '2026-12-07T00:00:00Z',
    'status': busy ? 'busy' : 'idle',
    'state': busy ? 'running' : 'stopped',
    'account': 'fixture-account',
    'model': 'fixture-model',
  };

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) => unawaited(_handle(request)));
    bridge = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'fixture',
    );
    selected = native
        ? v2
              ? OpencodeV2Client(baseUrl: bridge.baseUrl, password: 'fixture')
              : OpencodeClient(baseUrl: bridge.baseUrl)
        : BridgeSessionClient(
            bridge,
            AgentBackendId.values.byName(kind),
            BridgeBackendInfo.fromJson({
              'id': kind,
              'installed': true,
              'capabilities': {
                'prompt': true,
                'interrupt': true,
                'history': true,
                'sessions': true,
                'models': true,
              },
            }),
          );
    reconnectClient();
  }

  void reconnectClient() {
    if (!shared) {
      client = guarded
          ? guardSessionTransport(selected, (_, _) async {})
          : selected;
      return;
    }
    client = MultiAgentClient(
      opencode: native ? selected : null,
      backends: {
        if (!native)
          AgentBackendId.values.byName(kind): selected as BridgeSessionClient,
      },
      bridge: bridge,
    );
    if (guarded) client = guardSessionTransport(client, (_, _) async {});
  }

  Future<void> _handle(HttpRequest request) async {
    final route = request.uri.path;
    requests.add('${request.method} $route');
    final text = await utf8.decoder.bind(request).join();
    final body = text.isEmpty
        ? <String, dynamic>{}
        : jsonObject(jsonDecode(text));
    Object result = <String, dynamic>{};
    if (route == '$path/abort' || route == '$path/interrupt') {
      aborts++;
      stopping = true;
      if (!stopped.isCompleted) stopped.complete();
      await stopGate?.future;
      if (failStop) {
        request.response.statusCode = 503;
        result = {
          'error': {'code': 'interrupt_failed', 'message': 'Chưa dừng được'},
        };
      } else {
        busy = false;
        stopping = false;
      }
    } else if (route == '$path/prompt' || route == '$path/prompt_async') {
      prompts.add(body);
      if (stopping || failPromptStatus != 0) {
        request.response.statusCode = failPromptStatus == 0
            ? 409
            : failPromptStatus;
        result = {
          'error': {'code': 'auth_required', 'message': 'Cần đăng nhập'},
        };
      } else {
        final pid = (body['id'] ?? body['messageID']) as String;
        final duplicate = !accepted.add(pid);
        if (!duplicate) {
          executions++;
          busy = true;
          history.add({
            'id': pid,
            'role': 'user',
            'createdAt': '2026-12-07T00:00:00Z',
            'parts': [
              {'id': '$pid:0', 'type': 'text', 'text': 'next'},
            ],
          });
        }
        await promptGate?.future;
        request.response.statusCode = 202;
        result = {'id': pid, 'accepted': true, 'duplicate': duplicate};
      }
    } else if (route == '/session/status' || route == '/api/session/active') {
      final reportsBusy = busy || delayedBusyReads-- > 0;
      final data = {
        if (reportsBusy) localId: {'type': v2 ? 'running' : 'busy'},
      };
      result = v2 ? {'data': data} : data;
    } else if (route == '/permission' ||
        route == '/question' ||
        route == '/permissions' ||
        route == '/api/permission/request' ||
        route == '/api/form') {
      result = v2 ? {'data': []} : [];
    } else if (route == path && request.method == 'GET') {
      result = session;
    } else if (route == '$path/message' || route == '$path/messages') {
      final rows = [
        for (final message in history)
          if (!native)
            message
          else if (v2)
            {
              'id': message['id'],
              'type': 'user',
              'time': {'created': 1},
              'text': 'next',
            }
          else
            {
              'info': {
                'id': message['id'],
                'sessionID': id,
                'role': 'user',
                'time': {'created': 1},
              },
              'parts': message['parts'],
            },
      ];
      result = v2 ? {'data': rows, 'cursor': {}} : rows;
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(result));
    await request.response.close();
  }

  Future<void> send(String messageId) => client.promptWithAttachments(
    id,
    directory: '/project',
    text: 'next',
    messageId: messageId,
    model: ChatModel(
      providerId: native ? 'fixture' : kind,
      modelId: 'fixture-model',
    ),
    agent: native ? 'build' : null,
    system: 'fixture instructions',
  );

  Future<void> close() async {
    if (stopGate != null && !stopGate!.isCompleted) stopGate!.complete();
    if (promptGate != null && !promptGate!.isCompleted) promptGate!.complete();
    selected.close();
    client.close();
    await bridge.close();
    await server.close(force: true);
  }
}

class _WidgetClient extends FakeChatClient {
  Completer<void>? stopGate;
  bool failStop = false;
  @override
  Future<void> abort(String sessionId, {required String directory}) async {
    aborts++;
    await stopGate?.future;
    if (failStop) throw OpencodeHttpException(503, 'POST', '/abort');
    statuses.clear();
    permissionList = [];
    questionList = [];
  }
}

class _LegacyWidgetBridge extends RcBridgeClient {
  _LegacyWidgetBridge()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');

  @override
  Stream<BridgeEvent> get events => const Stream.empty();

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async => <String, dynamic>{}; // No automation capability on this fixture.
}

void main() {
  setUp(() => HttpOverrides.global = null);
  test('only native cancellation errors become a stopped turn', () {
    for (final name in [
      'MessageAbortedError',
      'AbortError',
      'AuthenticationError',
      'UsageLimitError',
      'APIError',
    ]) {
      final event = chatEvent('session.error', {
        'error': {'name': name},
      });
      expect(
        event.type,
        name == 'MessageAbortedError' || name == 'AbortError'
            ? 'session.status'
            : 'session.error',
      );
      if (event.type == 'session.status') {
        expect(event.properties['status'], {
          'type': 'idle',
          'state': 'stopped',
        });
      }
    }
  });
  for (final variant in [
    'v1',
    'v2',
    'claude',
    'antigravity',
    'v1-direct',
    'v2-direct',
    'claude-direct',
    'antigravity-direct',
    'v1-guarded',
    'v2-guarded',
    'claude-guarded',
    'antigravity-guarded',
    'v1-direct-guarded',
    'v2-direct-guarded',
  ]) {
    final kind = variant.split('-').first;
    _Wire fixture() => _Wire(
      kind,
      shared: !variant.contains('-direct'),
      guarded: variant.contains('-guarded'),
    );
    test(
      '$variant keeps the previous HTTP reservation until its response finishes after abort',
      () async {
        final wire = fixture();
        await wire.start();
        addTearDown(wire.close);
        wire.promptGate = Completer<void>();
        final previous = wire.send('old-http');
        while (wire.prompts.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        await wire.client.abort(wire.id, directory: '/project');
        if (wire.guarded) {
          final previousClient = wire.client;
          wire.client = guardSessionTransport(previousClient, (_, _) async {
            throw StateError('Archive guard remains active');
          });
          if (wire.shared) expect(wire.client, same(previousClient));
        }
        final retry = wire.send('old-http');
        final next = wire.send('new-after-stop');
        await Future<void>.delayed(Duration.zero);
        expect(wire.prompts, hasLength(1));
        wire.promptGate!.complete();
        await Future.wait([previous, retry, next]);
        expect(wire.prompts, hasLength(2));
        expect(wire.executions, 2);
        expect(wire.accepted, {'old-http', 'new-after-stop'});
      },
    );
    test(
      '$variant waits for abort and shares the same pending delivery after caller timeout',
      () async {
        final wire = fixture();
        await wire.start();
        addTearDown(wire.close);
        await wire.send('old');
        wire.stopGate = Completer<void>();
        final stopping = wire.client.abort(wire.id, directory: '/project');
        await wire.stopped.future;
        final first = wire.send('new');
        await expectLater(
          first.timeout(Duration.zero),
          throwsA(isA<TimeoutException>()),
        );
        final duplicate = wire.send('new');
        expect(wire.executions, 1);
        expect(wire.prompts, hasLength(1));
        if (wire.native) wire.delayedBusyReads = 2;
        wire.stopGate!.complete();
        await Future.wait([stopping, first, duplicate]);
        expect(wire.aborts, 1);
        expect(wire.executions, 2);
        expect(wire.prompts, hasLength(2));
        expect(
          wire.requests.where(
            (request) =>
                request.startsWith('POST') &&
                request.contains('/sessions') &&
                !request.contains(wire.localId),
          ),
          isEmpty,
        );
        await wire.client.abort(wire.id, directory: '/project');
        await wire.send('new-cycle');
        expect(wire.aborts, 2);
        expect(wire.executions, 3);
        expect(wire.accepted, {'old', 'new', 'new-cycle'});
      },
    );

    test(
      '$variant abort failure preserves the new message for explicit retry and keeps auth errors',
      () async {
        final wire = fixture();
        await wire.start();
        addTearDown(wire.close);
        await wire.send('old');
        wire.failStop = true;
        wire.stopGate = Completer<void>();
        final stopping = wire.client.abort(wire.id, directory: '/project');
        await wire.stopped.future;
        final sending = wire.send('retry-id');
        final failures = Future.wait([
          expectLater(stopping, throwsA(isA<Exception>())),
          expectLater(sending, throwsA(isA<Exception>())),
        ]);
        wire.stopGate!.complete();
        await failures;
        expect(wire.executions, 1);
        expect(wire.prompts, hasLength(1));
        wire.failStop = false;
        await wire.client.abort(wire.id, directory: '/project');
        wire.failPromptStatus = 401;
        await expectLater(
          wire.send('retry-id'),
          throwsA(
            isA<OpencodeHttpException>().having(
              (error) => error.statusCode,
              'status',
              401,
            ),
          ),
        );
        expect(wire.executions, 1);
        wire.failPromptStatus = 0;
        await wire.send('retry-id');
        expect(wire.executions, 2);
      },
    );

    test(
      '$variant restart reconciles an accepted ID after abort without running it again',
      () async {
        final wire = fixture();
        await wire.start();
        addTearDown(wire.close);
        await wire.send('accepted-before-abort');
        await wire.client.abort(wire.id, directory: '/project');
        final storage = FakeSecureStore();
        await OutboxStore(storage).write('server', [
          OutboxItem(
            serverId: 'server',
            sessionId: wire.id,
            directory: '/project',
            messageId: 'accepted-before-abort',
            text: 'next',
            createdAt: DateTime.utc(2026),
            status: OutboxStatus.sending,
            attempts: 1,
          ),
        ]);
        wire.reconnectClient();
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(storage),
            laneClientProvider('server').overrideWithValue(wire.client),
            lanesControllerProvider('server')
                .overrideWith(() => FakeLanesController('server', LaneState())),
            handoffControllerProvider('server').overrideWith(_NoHandoff.new),
            outboxLogProvider.overrideWithValue((_) {}),
          ],
        );
        addTearDown(container.dispose);
        container.read(outboxControllerProvider('server'));
        final outbox = container.read(
          outboxControllerProvider('server').notifier,
        );
        await outbox.restored;
        await Future<void>.delayed(Duration.zero);
        await outbox.deliver('accepted-before-abort');
        expect(outbox.item('accepted-before-abort'), isNull);
        expect(wire.executions, 1);
        expect(wire.prompts, hasLength(1));
        await wire.send('after-restart');
        expect(wire.executions, 2);
      },
    );
  }

  testWidgets(
    'real chat composer persists one new message while abort is pending and sends after reconciliation without SSE',
    (tester) async {
      final native = _WidgetClient()
        ..statuses[chatKey.sessionId] = const OpencodeSessionStatus(
          type: 'busy',
        );
      final bridge = _LegacyWidgetBridge();
      final client = guardSessionTransport(
        MultiAgentClient(opencode: native, backends: {}, bridge: bridge),
        (_, _) async {},
      );
      final storage = FakeSecureStore();
      final lanes = FakeLanesController(
        'server',
        LaneState(lanes: {chatLane.id: chatLane}),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(storage),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(() => lanes),
          handoffControllerProvider('server').overrideWith(_NoHandoff.new),
          outboxLogProvider.overrideWithValue((_) {}),
          progressPromptProvider.overrideWith((ref) async => 'fixture'),
        ],
      );
      var disposed = false;
      void disposeContainer() {
        if (disposed) return;
        disposed = true;
        container.dispose();
      }

      addTearDown(() async {
        disposeContainer();
        native.close();
        client.close();
        await bridge.close();
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: ChatScreen(serverId: 'server', lane: chatLane),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      native.stopGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('chat-stop')));
      await tester.pump();
      final automation = container.read(
        sessionAutomationProvider(chatKey).notifier,
      );
      await automation.setAutoAccess(true);
      automation.snapshot([chatPermission('cancelled-late')], '/project');
      automation.setConnected(true);
      automation.completeSynchronization();
      await tester.pump();
      expect(native.replies, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Tiếp tục sau Abort',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send-busy')));
      await tester.tap(find.byKey(const ValueKey('chat-send-busy')));
      await tester.pump();
      // The session is mid-turn, so the message waits in the send queue (one
      // bubble, nothing on the wire) instead of racing the pending abort.
      final queueKey = (serverId: 'server', sessionId: chatKey.sessionId);
      final queued = container
          .read(terminalQueueControllerProvider(queueKey))
          .items;
      expect(queued, hasLength(1));
      expect(container.read(outboxControllerProvider('server')).items, isEmpty);
      expect(native.prompts, isEmpty);
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
      // Cancellation events belong to the old turn, not this waiting message.
      for (var replay = 0; replay < 2; replay++) {
        lanes.emitEvent(
          chatEvent('session.error', {
            'error': {'name': 'MessageAbortedError'},
          }),
        );
      }
      await tester.pump();
      expect(
        container.read(terminalQueueControllerProvider(queueKey)).items,
        hasLength(1),
      );
      native.stopGate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(native.aborts, 1);
      native.statuses.clear();
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'idle'},
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(native.prompts.single['text'], 'Tiếp tục sau Abort');
      expect(native.prompts.single['sessionID'], chatKey.sessionId);
      expect(native.prompts.single['directory'], '/project');
      expect(
        container.read(terminalQueueControllerProvider(queueKey)).items,
        isEmpty,
      );
      expect(
        container.read(outboxControllerProvider('server')).items.single.status,
        OutboxStatus.accepted,
      );
      expect(container.read(chatControllerProvider(chatKey)).stopping, isFalse);
      expect(native.replies, isEmpty);
      expect(
        container.read(sessionAutomationProvider(chatKey)).pending,
        isEmpty,
      );
      automation.observe(chatPermission('cancelled-late'), '/project');
      automation.completeSynchronization();
      await tester.pump();
      expect(native.replies, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      // Let the queue's delivery hold elapse so no timer outlives the test.
      await tester.pump(const Duration(seconds: 3));
      disposeContainer();
      await tester.pump();
    },
  );
}
