import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/outbox_store.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart' as chat;
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/terminal_session_confirmation.dart';
import 'package:remote_cli/features/chat/terminal_queue_controller.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _MetadataBridge extends RcBridgeClient {
  _MetadataBridge()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  bool? live = true;
  String state = 'idle';
  String status = 'active';
  String? kind = 'interactive';
  String backend = 'claude';
  String? rejectionCode;
  int reads = 0;
  int sessionLists = 0;
  int queueReads = 0;
  bool queueCapability = false;
  bool bgAttachCapability = false;
  bool interruptCapability = true;
  bool? injectable;
  final confirmed = <bool>[];
  final history = <BridgeMessage>[];
  @override
  Stream<BridgeEvent> get events => const Stream.empty();
  @override
  Future<Map<String, dynamic>?> resumeStatus(String id) async => null;
  @override
  Future<BridgeInfo> info({bool checkAuth = false}) async =>
      BridgeInfo.fromJson({'version': 'fixture', 'pid': 1, 'backends': []});
  @override
  Future<List<BridgeAccount>> accounts({
    bool includeHidden = false,
    bool refresh = false,
  }) async => [];
  BridgeSession get row => BridgeSession.fromJson({
    'id': 'native',
    'backend': backend,
    'directory': '/project',
    'title': 'Fixture',
    'createdAt': '2026-12-06T00:00:00Z',
    'updatedAt': '2026-12-06T00:00:00Z',
    'status': status,
    if (live != null) ...{
      'origin': kind == 'headless' ? 'workflow' : 'terminal',
      'state': state,
      'liveOnTerminal': live,
      'liveKind': kind,
      if (state == 'waiting') 'waitingFor': 'Duyệt tác vụ',
    },
  });
  @override
  Future<BridgeSession> session(String id) async => row;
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
    sessionLists++;
    return BridgeSessionPage([row], null);
  }

  @override
  Future<List<BridgeMessage>> messages(
    String sessionId, {
    int limit = 100,
    String? before,
  }) async {
    reads++;
    return List.of(history);
  }

  @override
  Future<List<BridgePermission>> permissions() async => [];
  @override
  Future<BridgePromptReceipt> prompt(
    String sessionId, {
    required String id,
    required String text,
    List<BridgeAttachment> attachments = const [],
    String? model,
    bool confirmActive = false,
    bool queueIfBusy = false,
  }) async {
    confirmed.add(confirmActive);
    if (rejectionCode case final code?) {
      throw RcBridgeException(code, 'fixture rejection', status: 409);
    }
    return BridgePromptReceipt.fromJson({
      'id': id,
      'accepted': true,
      'duplicate': false,
    });
  }

  @override
  Future<TerminalQueueSnapshot> terminalQueue(String sessionId) async {
    queueReads++;
    return TerminalQueueSnapshot(injectable: injectable, items: const []);
  }

  @override
  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
    String? model,
  }) async {}

  @override
  Future<void> cancelTerminalQueueItem(String sessionId, String itemId) async {}
}

BridgeSessionClient _client(_MetadataBridge bridge) => BridgeSessionClient(
  bridge,
  AgentBackendId.values.byName(bridge.backend),
  BridgeBackendInfo.fromJson({
    'id': bridge.backend,
    'installed': true,
    'capabilities': {
      if (bridge.backend == 'codex') 'protocol': 'app-server-v2-0.161.0',
      'sessions': true,
      'prompt': true,
      'history': true,
      'interrupt': bridge.interruptCapability,
      'terminalQueue': bridge.queueCapability,
      'bgAttach': bridge.bgAttachCapability,
      if (bridge.bgAttachCapability) 'models': true,
    },
  }),
);

Future<void> _pumpDelivery(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Lane _lane(BridgeSessionClient client, _MetadataBridge bridge) => laneSnapshot(
  projects: const [],
  sessions: [client.normalizeSession(bridge.row)],
  statuses: {
    '${bridge.backend}:native': OpencodeSessionStatus(type: bridge.status),
  },
  permissions: const [],
  questions: const [],
  previous: LaneState(),
).lanes['${bridge.backend}:native']!;

void main() {
  testWidgets(
    'Codex terminal chat disables composer, shows history and resumes after exit',
    (tester) async {
      final bridge = _MetadataBridge()..backend = 'codex';
      bridge.history.add(
        BridgeMessage.fromJson({
          'id': 'denied',
          'role': 'system',
          'createdAt': '2026-12-08T00:00:00Z',
          'parts': [
            {
              'id': 'denied-text',
              'type': 'text',
              'text': 'Đã từ chối yêu cầu quyền Codex.',
            },
          ],
        }),
      );
      final client = _client(bridge);
      final lane = _lane(client, bridge);
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          progressPromptProvider.overrideWith((ref) async => null),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(
            () => FakeLanesController(
              'server',
              LaneState(lanes: {lane.id: lane}),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(bridge.close);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: ChatScreen(serverId: 'server', lane: lane),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Hãy đóng phiên terminal để tiếp tục'),
        findsOneWidget,
      );
      expect(find.text('Đã từ chối yêu cầu quyền Codex.'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .enabled,
        isFalse,
      );
      bridge.live = false;
      bridge.kind = null;
      bridge.status = 'idle';
      const key = (serverId: 'server', sessionId: 'codex:native');
      await container.read(chatControllerProvider(key).notifier).refresh();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .enabled,
        isTrue,
      );
      expect(find.byKey(const ValueKey('terminal-live-banner')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      container.dispose();
      await tester.pump();
    },
  );
  test('Codex terminal stays read only while idle and resumes after its process exits', () async {
    final bridge = _MetadataBridge()..backend = 'codex';
    final client = _client(bridge);
    client.normalizeSession(bridge.row);
    var confirmations = 0;
    client.confirmActiveSend = (_) async {
      confirmations++;
      return true;
    };
    for (final kind in ['interactive', 'headless']) {
      bridge.kind = kind;
      await expectLater(
        client.promptAsync(
          'codex:native',
          directory: '/project',
          text: 'draft',
        ),
        throwsA(isA<BridgePromptException>()),
      );
    }
    expect(bridge.confirmed, isEmpty);
    expect(confirmations, 0);
    final state = ChatState(sessionId: 'codex:native', liveOnTerminal: true);
    expect(state.externalReadOnly, isTrue);
    expect(state.terminalBusy, isTrue);
    bridge.live = false;
    bridge.kind = null;
    bridge.status = 'idle';
    await client.promptAsync(
      'codex:native',
      directory: '/project',
      text: 'draft',
    );
    expect(bridge.confirmed, [false]);
    await bridge.close();
  });
  test('live idle does not count as running, waiting counts separately, old bridge keeps defaults', () async {
    final bridge = _MetadataBridge()..state = 'running';
    final client = _client(bridge);
    expect(_lane(client, bridge).countsAsRunning, isTrue);
    bridge.state = 'waiting';
    final waiting = _lane(client, bridge);
    expect(waiting.isWaiting, isTrue);
    expect(waiting.waitingFor, 'Duyệt tác vụ');
    expect(waiting.countsAsRunning, isFalse);
    for (final state in ['idle', 'finished', 'stopped']) {
      bridge.state = state;
      bridge.status = 'idle';
      expect(_lane(client, bridge).countsAsRunning, isFalse);
    }
    bridge.live = null;
    bridge.status = 'active';
    final old = _lane(client, bridge);
    expect(old.liveOnTerminal, isNull);
    expect(old.sessionState, isNull);
    expect(old.terminalActive, isTrue);
    await bridge.close();
  });

  for (final busyState in ['running', 'waiting']) {
    test('Claude terminal $busyState skips consent and never sends', () async {
      final bridge = _MetadataBridge()..state = busyState;
      final client = _client(bridge);
      client.normalizeSession(bridge.row);
      var confirmations = 0;
      client.confirmActiveSend = (_) async {
        confirmations++;
        return true;
      };
      await expectLater(
        client.promptAsync(
          'claude:native',
          directory: '/project',
          text: 'draft',
        ),
        throwsA(
          isA<BridgePromptException>().having(
            (error) => error.userMessage,
            'message',
            terminalBusyMessage,
          ),
        ),
      );
      expect(confirmations, 0);
      expect(bridge.confirmed, isEmpty);
      await bridge.close();
    });
  }

  test(
    'Claude rechecks busy metadata before showing takeover consent',
    () async {
      final bridge = _MetadataBridge();
      final client = _client(bridge);
      client.normalizeSession(bridge.row);
      bridge.state = 'running';
      client.confirmActiveSend = (_) async =>
          fail('Busy terminal asked for consent');
      await expectLater(
        client.promptAsync(
          'claude:native',
          directory: '/project',
          text: 'draft',
        ),
        throwsA(isA<BridgePromptException>()),
      );
      expect(bridge.confirmed, isEmpty);
      await bridge.close();
    },
  );

  test(
    'Antigravity keeps active confirmation behavior with running metadata',
    () async {
      final bridge = _MetadataBridge()
        ..backend = 'antigravity'
        ..state = 'running';
      final client = _client(bridge);
      client.normalizeSession(bridge.row);
      client.confirmActiveSend = (_) async => true;
      await client.promptAsync(
        'antigravity:native',
        directory: '/project',
        text: 'draft',
      );
      expect(bridge.confirmed, [true]);
      await bridge.close();
    },
  );

  test('session updates clear terminal metadata immediately and status updates carry busy state', () {
    final live = ChatState(
      sessionId: 'claude:native',
      connected: true,
      liveOnTerminal: true,
      liveKind: 'interactive',
      sessionState: AgentSessionState.idle,
    );
    final busy = chat.apply(
      live,
      const OpencodeEvent(
        type: 'session.status',
        properties: {
          'sessionID': 'claude:native',
          'status': {'type': 'active', 'state': 'waiting'},
        },
      ),
    );
    expect(busy.terminalBusy, isTrue);
    final owned = chat.apply(
      busy,
      const OpencodeEvent(
        type: 'session.updated',
        properties: {
          'sessionID': 'claude:native',
          'info': {
            'liveOnTerminal': false,
            'liveKind': null,
            'state': 'running',
            'origin': 'app',
          },
        },
      ),
    );
    expect(owned.liveOnTerminal, isFalse);
    expect(owned.liveKind, isNull);
    expect(owned.terminalBusy, isFalse);
  });

  for (final approve in [false, true]) {
    testWidgets(
      'idle terminal takeover approve=$approve controls prompt delivery',
      (tester) async {
        final bridge = _MetadataBridge();
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        final store = FakeSecureStore();
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(store),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        client.confirmActiveSend = (_) =>
            confirmTerminalTakeover(tester.element(find.byType(ChatScreen)));
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Phiên đang mở ở terminal. Gửi tin sẽ tiếp quản phiên; terminal cũ có thể lệch trạng thái.',
          ),
          findsOneWidget,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('chat-input')))
              .enabled,
          isTrue,
        );
        await tester.enterText(
          find.byKey(const ValueKey('chat-input')),
          'Bản nháp tiếp quản',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('chat-send')));
        await _pumpDelivery(tester);
        expect(
          find.text('Tiếp quản phiên đang mở ở terminal?'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Terminal cũ có thể lệch trạng thái'),
          findsOneWidget,
        );
        expect(bridge.confirmed, isEmpty);
        await tester.tap(find.text(approve ? 'Tiếp quản' : 'Huỷ'));
        await _pumpDelivery(tester);
        expect(bridge.confirmed, approve ? [true] : isEmpty);
        if (!approve) {
          expect(
            (await OutboxStore(store).read('server')).single.text,
            'Bản nháp tiếp quản',
          );
        }
        await tester.pumpWidget(const SizedBox());
        container.dispose();
        await tester.pump();
      },
    );
  }

  for (final serverRace in [false, true]) {
    testWidgets(
      'terminal busy serverRace=$serverRace retains text without another confirmation',
      (tester) async {
        final bridge = _MetadataBridge()
          ..state = serverRace ? 'idle' : 'waiting'
          ..rejectionCode = serverRace ? 'terminal_busy' : null;
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        final store = FakeSecureStore();
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(store),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        var confirmations = 0;
        client.confirmActiveSend = (_) async {
          confirmations++;
          return true;
        };
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (!serverRace) expect(find.text(terminalBusyMessage), findsNothing);
        await tester.enterText(
          find.byKey(const ValueKey('chat-input')),
          'Giữ nguyên bản nháp',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('chat-send')));
        await _pumpDelivery(tester);
        expect(confirmations, serverRace ? 1 : 0);
        expect(bridge.confirmed, serverRace ? [true] : isEmpty);
        expect(find.text(terminalBusyMessage), findsWidgets);
        if (serverRace) {
          final saved = (await OutboxStore(store).read('server')).single;
          expect(saved.text, 'Giữ nguyên bản nháp');
          expect(saved.status, OutboxStatus.failed);
          const key = (serverId: 'server', sessionId: 'claude:native');
          expect(
            container.read(chatControllerProvider(key)).error,
            terminalBusyMessage,
          );
        } else {
          expect(
            tester
                .widget<TextField>(find.byKey(const ValueKey('chat-input')))
                .controller!
                .text,
            'Giữ nguyên bản nháp',
          );
        }
        await tester.pumpWidget(const SizedBox());
        container.dispose();
        await tester.pump();
      },
    );
  }

  test('live idle still requires confirmation, finished session and old server retain send behavior', () async {
    final bridge = _MetadataBridge()
      ..state = 'idle'
      ..status = 'idle';
    final client = _client(bridge);
    client.normalizeSession(bridge.row);
    var confirmations = 0;
    client.confirmActiveSend = (_) async {
      confirmations++;
      return false;
    };
    await expectLater(
      client.promptAsync(
        'claude:native',
        directory: '/project',
        text: 'fixture',
      ),
      throwsA(isA<OpencodeHttpException>()),
    );
    expect(confirmations, 1);
    expect(bridge.confirmed, isEmpty);
    client.confirmActiveSend = (_) async => true;
    await client.promptAsync(
      'claude:native',
      directory: '/project',
      text: 'fixture',
    );
    expect(bridge.confirmed, [true]);
    bridge.live = false;
    bridge.state = 'finished';
    client.normalizeSession(bridge.row);
    await client.promptAsync(
      'claude:native',
      directory: '/project',
      text: 'fixture',
    );
    expect(bridge.confirmed, [true, false]);
    bridge.live = null;
    bridge.status = 'active';
    client.normalizeSession(bridge.row);
    await client.promptAsync(
      'claude:native',
      directory: '/project',
      text: 'fixture',
    );
    expect(bridge.confirmed.last, isTrue);
    await bridge.close();
  });

  test(
    'headless counts as running and sends only after workflow confirmation',
    () async {
      final bridge = _MetadataBridge()
        ..live = false
        ..state = 'running'
        ..kind = 'headless';
      final client = _client(bridge);
      expect(_lane(client, bridge).countsAsRunning, isTrue);
      client.normalizeSession(bridge.row);
      client.confirmActiveSend = (_) async => false;
      await expectLater(
        client.promptAsync(
          'claude:native',
          directory: '/project',
          text: 'fixture',
        ),
        throwsA(isA<OpencodeHttpException>()),
      );
      expect(bridge.confirmed, isEmpty);
      expect(client.confirmationLiveKind, 'headless');
      client.confirmActiveSend = (_) async => true;
      await client.promptAsync(
        'claude:native',
        directory: '/project',
        text: 'fixture',
      );
      expect(bridge.confirmed, [true]);
      await bridge.close();
    },
  );

  testWidgets(
    'workflow warning names transcript conflict and waits for explicit choice',
    (tester) async {
      bool? confirmed;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => confirmed =
                  await confirmExternalSessionSend(context, headless: true),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(
        find.text('Phiên đang do workflow điều khiển — vẫn gửi?'),
        findsOneWidget,
      );
      expect(find.textContaining('ghi chồng transcript'), findsOneWidget);
      expect(confirmed, isNull);
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
      expect(confirmed, isFalse);
    },
  );

  for (final headless in [false, true]) {
    testWidgets(
      'live chat headless=$headless polls history every 45 seconds and stops after navigation',
      (tester) async {
        final bridge = _MetadataBridge()
          ..live = !headless
          ..kind = headless ? 'headless' : 'interactive';
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        final lanes = FakeLanesController(
          'server',
          LaneState(lanes: {lane.id: lane}),
        );
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(() => lanes),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        const key = (serverId: 'server', sessionId: 'claude:native');
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          find.text(
            headless ? 'Phiên đang do workflow điều khiển — chỉ xem' : 'Phiên đang mở ở terminal. Gửi tin sẽ tiếp quản phiên; terminal cũ có thể lệch trạng thái.',
          ),
          findsOneWidget,
        );
        final reads = bridge.reads;
        bridge.history.add(
          BridgeMessage.fromJson({
            'id': 'new',
            'role': 'assistant',
            'createdAt': '2026-12-06T00:00:01Z',
            'parts': [
              {'id': 'text', 'type': 'text', 'text': 'Tin mới từ terminal'},
            ],
          }),
        );
        await tester.pump(const Duration(seconds: 45));
        await tester.pump();
        expect(bridge.reads, reads + 1);
        expect(
          container.read(chatControllerProvider(key)).messages.last.text,
          'Tin mới từ terminal',
        );
        expect(container.read(chatControllerProvider(key)).loading, isFalse);
        bridge.live = false;
        bridge.kind = null;
        bridge.status = 'idle';
        bridge.state = 'finished';
        await tester.pump(const Duration(seconds: 45));
        await tester.pump();
        expect(
          find.byKey(const ValueKey('terminal-live-banner')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('workflow-live-banner')),
          findsNothing,
        );
        final stopped = bridge.reads;
        await tester.pump(const Duration(seconds: 20));
        expect(bridge.reads, stopped);
        expect(bridge.sessionLists, 0);
        bridge.live = true;
        await container
            .read(chatControllerProvider(key).notifier)
            .refresh(silent: true);
        await tester.pump();
        final beforeLeaving = bridge.reads;
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.pump(const Duration(seconds: 20));
        expect(bridge.reads, beforeLeaving);
      },
    );

    testWidgets(
      'a background session no longer offers a manual attach control',
      (tester) async {
        final bridge = _MetadataBridge()
          ..kind = 'bg'
          ..bgAttachCapability = true
          ..queueCapability = true;
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('bg-attach-button')), findsNothing);
        expect(find.text('Gắn điều khiển'), findsNothing);
        expect(find.text('Gắn'), findsNothing);
        expect(find.byTooltip('Chọn model'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        container.dispose();
        await tester.pump();
      },
    );

    testWidgets(
      'only an injectable rcc session switches the composer to the queue',
      (tester) async {
        final bridge = _MetadataBridge()
          ..queueCapability = true
          ..injectable = null;
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        const key = (serverId: 'server', sessionId: 'claude:native');
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await container
            .read(terminalQueueControllerProvider(key).notifier)
            .restored;
        await tester.pumpAndSettle();

        expect(
          find.textContaining('Phiên đang mở ở terminal. Gửi tin sẽ tiếp quản'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('rcc-queue-hint')), findsNothing);
        expect(find.text('rcc'), findsNothing);
        expect(find.byKey(const ValueKey('chat-send')), findsOneWidget);

        bridge.injectable = true;
        await container
            .read(terminalQueueControllerProvider(key).notifier)
            .refresh();
        await tester.pumpAndSettle();

        expect(find.text('rcc'), findsOneWidget);
        // The old "Gửi khi rảnh / Dừng và gửi ngay" picker is gone.
        expect(find.byKey(const ValueKey('queue-mode')), findsNothing);
        expect(find.byKey(const ValueKey('queue-send')), findsNothing);
        expect(find.text('Gửi khi rảnh'), findsNothing);
        expect(find.byKey(const ValueKey('chat-send')), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        container.dispose();
        await tester.pump();
      },
    );

    testWidgets(
      'idle queue polls every 30 seconds and stops after leaving the screen',
      (tester) async {
        final bridge = _MetadataBridge()
          ..queueCapability = true
          ..injectable = null;
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        const key = (serverId: 'server', sessionId: 'claude:native');
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await container
            .read(terminalQueueControllerProvider(key).notifier)
            .restored;
        await tester.pump();
        final before = bridge.queueReads;
        expect(find.text('rcc'), findsNothing);

        await tester.pump(const Duration(seconds: 30));
        await tester.pump(const Duration(milliseconds: 100));
        expect(bridge.queueReads, greaterThan(before));
        expect(find.text('rcc'), findsNothing);

        bridge.injectable = true;
        await tester.pump(const Duration(seconds: 30));
        await tester.pumpAndSettle();
        expect(find.text('rcc'), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        final stopped = bridge.queueReads;
        await tester.pump(const Duration(seconds: 6));
        await tester.pump(const Duration(milliseconds: 100));
        expect(bridge.queueReads, stopped);
        container.dispose();
        await tester.pump();
      },
    );

    testWidgets(
      'busy terminal without interrupt keeps the normal send button',
      (tester) async {
        final bridge = _MetadataBridge()
          ..status = 'busy'
          ..state = 'running'
          ..interruptCapability = false;
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.byKey(const ValueKey('chat-send')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-stop')), findsNothing);
        await tester.pumpWidget(const SizedBox());
        container.dispose();
        await tester.pump();
      },
    );

    testWidgets(
      'closing rcc returns to the normal send button even while injectable stays true',
      (tester) async {
        final bridge = _MetadataBridge()
          ..queueCapability = true
          ..injectable = true;
        final client = _client(bridge);
        final lane = _lane(client, bridge);
        const key = (serverId: 'server', sessionId: 'claude:native');
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            progressPromptProvider.overrideWith((ref) async => null),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(bridge.close);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await container
            .read(terminalQueueControllerProvider(key).notifier)
            .restored;
        await tester.pumpAndSettle();
        expect(find.text('rcc'), findsOneWidget);

        bridge
          ..live = false
          ..kind = null
          ..status = 'idle'
          ..state = 'idle';
        await container.read(chatControllerProvider(key).notifier).refresh();
        await tester.pumpAndSettle();

        expect(
          container.read(terminalQueueControllerProvider(key)).injectable,
          isTrue,
        );
        expect(find.text('rcc'), findsNothing);
        expect(find.byKey(const ValueKey('chat-send')), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        container.dispose();
        await tester.pump();
      },
    );
  }
}
