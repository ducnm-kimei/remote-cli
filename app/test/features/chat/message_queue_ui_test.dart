import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/terminal_queue_controller.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

/// A bridge whose queue endpoint behaves like task 173: items wait until the
/// test marks them delivered.
class _QueueBridge extends RcBridgeClient {
  _QueueBridge()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  String backend = 'claude';
  String status = 'busy';
  String state = 'running';
  bool live = true;
  bool messageQueue = true;
  bool legacyQueue = true;
  bool? injectable = true;
  final history = <BridgeMessage>[];
  final items = <Map<String, dynamic>>[];
  final enqueues = <({String id, String text, String mode})>[];
  final cancels = <String>[];
  final prompts = <String>[];
  Object? cancelError;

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
    'createdAt': '2026-12-23T00:00:00Z',
    'updatedAt': '2026-12-23T00:00:00Z',
    'status': status,
    'origin': 'terminal',
    'state': state,
    'liveOnTerminal': live,
    'liveKind': live ? 'interactive' : null,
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
  }) async => BridgeSessionPage([row], null);
  @override
  Future<List<BridgeMessage>> messages(
    String sessionId, {
    int limit = 100,
    String? before,
  }) async => List.of(history);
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
    prompts.add(text);
    return BridgePromptReceipt.fromJson({
      'id': id,
      'accepted': true,
      'duplicate': false,
    });
  }

  @override
  Future<TerminalQueueSnapshot> terminalQueue(String sessionId) async =>
      TerminalQueueSnapshot.fromJson({
        'injectable': ?injectable,
        'items': items,
      });

  @override
  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
    String? model,
  }) async {
    enqueues.add((id: id, text: text, mode: mode.name));
    items.add({
      'id': id,
      'text': text,
      'state': 'queued',
      'mode': mode.name,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
  }

  @override
  Future<void> cancelTerminalQueueItem(String sessionId, String itemId) async {
    if (cancelError case final error?) throw error;
    cancels.add(itemId);
    items.removeWhere((item) => item['id'] == itemId);
  }
}

BridgeSessionClient _client(_QueueBridge bridge) => BridgeSessionClient(
  bridge,
  AgentBackendId.values.byName(bridge.backend),
  BridgeBackendInfo.fromJson({
    'id': bridge.backend,
    'installed': true,
    'capabilities': {
      if (bridge.backend == 'codex') 'protocol': 'app-server-v2-0.174.0',
      'sessions': true,
      'prompt': true,
      'history': true,
      'interrupt': true,
      'models': true,
      'bgAttach': true,
      'terminalQueue': bridge.legacyQueue,
      'messageQueue': bridge.messageQueue,
    },
  }),
);

Lane _lane(BridgeSessionClient client, _QueueBridge bridge) => laneSnapshot(
  projects: const [],
  sessions: [client.normalizeSession(bridge.row)],
  statuses: {
    '${bridge.backend}:native': OpencodeSessionStatus(type: bridge.status),
  },
  permissions: const [],
  questions: const [],
  previous: LaneState(),
).lanes['${bridge.backend}:native']!;

const _key = (serverId: 'server', sessionId: 'claude:native');

Future<ProviderContainer> _show(
  WidgetTester tester,
  _QueueBridge bridge,
) async {
  tester.view.physicalSize = const Size(390, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = _client(bridge);
  final lane = _lane(client, bridge);
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(FakeSecureStore()),
      progressPromptProvider.overrideWith((ref) async => null),
      laneClientProvider('server').overrideWithValue(client),
      lanesControllerProvider('server').overrideWith(
        () => FakeLanesController('server', LaneState(lanes: {lane.id: lane})),
      ),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: IosTheme.material(Brightness.light),
        home: ChatScreen(serverId: 'server', lane: lane),
      ),
    ),
  );
  await _pump(tester);
  await container.read(terminalQueueControllerProvider(_key).notifier).restored;
  await _pump(tester);
  return container;
}

/// A running session animates forever, so pumpAndSettle would never return.
Future<void> _pump(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _type(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(const ValueKey('chat-input')), text);
  await tester.pump();
  final busySend = find.byKey(const ValueKey('chat-send-busy'));
  await tester.tap(
    busySend.evaluate().isNotEmpty
        ? busySend
        : find.byKey(const ValueKey('chat-send')),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

Future<void> _leave(WidgetTester tester, ProviderContainer container) async {
  await tester.pumpWidget(const SizedBox());
  container.dispose();
  await tester.pump();
}

void main() {
  testWidgets(
    'send on a busy session shows a waiting bubble with two actions',
    (tester) async {
      final bridge = _QueueBridge();
      final container = await _show(tester, bridge);
      await _type(tester, 'làm tiếp việc B');
      await _pump(tester);

      expect(bridge.prompts, isEmpty, reason: 'must not use the direct path');
      expect(bridge.enqueues.single.text, 'làm tiếp việc B');
      expect(bridge.enqueues.single.mode, 'idle');
      final id = bridge.enqueues.single.id;
      expect(find.byKey(ValueKey('queue-item-$id')), findsOneWidget);
      expect(find.text('Đang chờ'), findsOneWidget);
      expect(find.text('làm tiếp việc B'), findsOneWidget);
      for (final key in ['queue-send-now-$id', 'queue-cancel-$id']) {
        final size = tester.getSize(find.byKey(ValueKey(key)));
        expect(size.width, greaterThanOrEqualTo(44), reason: key);
        expect(size.height, greaterThanOrEqualTo(44), reason: key);
      }
      // The input stays usable while the bubble waits.
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .enabled,
        isTrue,
      );
      await _leave(tester, container);
    },
  );

  testWidgets('the old attach control and send-mode picker are gone', (
    tester,
  ) async {
    final bridge = _QueueBridge()..live = true;
    final container = await _show(tester, bridge);
    expect(find.byKey(const ValueKey('bg-attach-button')), findsNothing);
    expect(find.text('Gắn điều khiển'), findsNothing);
    expect(find.text('Gửi khi rảnh'), findsNothing);
    expect(find.text('Dừng và gửi ngay'), findsNothing);
    expect(find.byKey(const ValueKey('queue-mode')), findsNothing);
    expect(find.byType(CupertinoSlidingSegmentedControl<bool>), findsNothing);
    await tester.tap(find.byIcon(Icons.more_horiz_rounded));
    await _pump(tester);
    expect(find.text('Gắn điều khiển'), findsNothing);
    await tester.tap(find.text('Huỷ'));
    await _pump(tester);
    await _leave(tester, container);
  });

  testWidgets('Gửi ngay on a running turn asks first, then queues mode now', (
    tester,
  ) async {
    final bridge = _QueueBridge();
    final container = await _show(tester, bridge);
    await _type(tester, 'gấp');
    final id = bridge.enqueues.single.id;

    await tester.tap(find.byKey(ValueKey('queue-send-now-$id')));
    await _pump(tester);
    expect(find.text('Dừng lượt đang chạy để gửi ngay?'), findsOneWidget);
    // Declining changes nothing.
    await tester.tap(find.text('Chờ'));
    await _pump(tester);
    expect(bridge.cancels, isEmpty);

    await tester.tap(find.byKey(ValueKey('queue-send-now-$id')));
    await _pump(tester);
    await tester.tap(find.text('Dừng và gửi'));
    await _pump(tester);
    expect(bridge.cancels, [id]);
    expect(bridge.enqueues.last.text, 'gấp');
    expect(bridge.enqueues.last.mode, 'now');
    await _leave(tester, container);
  });

  testWidgets('Gửi ngay on an idle session does not ask', (tester) async {
    final bridge = _QueueBridge()
      ..status = 'idle'
      ..state = 'idle';
    final container = await _show(tester, bridge);
    // A message left over from before: waiting although the session is idle.
    bridge.items.add({
      'id': 'left-over',
      'text': 'còn lại',
      'state': 'queued',
      'mode': 'idle',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
    await container
        .read(terminalQueueControllerProvider(_key).notifier)
        .refresh();
    await _pump(tester);
    await tester.tap(find.byKey(const ValueKey('queue-send-now-left-over')));
    await _pump(tester);
    expect(find.text('Dừng lượt đang chạy để gửi ngay?'), findsNothing);
    expect(bridge.enqueues.last.mode, 'now');
    await _leave(tester, container);
  });

  testWidgets('Huỷ removes the bubble; an uncertain one asks first', (
    tester,
  ) async {
    final bridge = _QueueBridge();
    final container = await _show(tester, bridge);
    await _type(tester, 'bỏ');
    final id = bridge.enqueues.single.id;
    await tester.tap(find.byKey(ValueKey('queue-cancel-$id')));
    await _pump(tester);
    expect(bridge.cancels, [id]);
    expect(find.byKey(ValueKey('queue-item-$id')), findsNothing);

    bridge.items.add({
      'id': 'maybe',
      'text': 'chưa rõ',
      'state': 'unknown',
      'mode': 'idle',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
    await container
        .read(terminalQueueControllerProvider(_key).notifier)
        .refresh();
    await _pump(tester);
    expect(find.byKey(const ValueKey('queue-send-now-maybe')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('queue-cancel-maybe')));
    await _pump(tester);
    expect(find.text('Huỷ tin chưa chắc đã giao?'), findsOneWidget);
    expect(bridge.cancels, [id], reason: 'not cancelled before confirming');
    await tester.tap(find.text('Huỷ tin'));
    await _pump(tester);
    expect(bridge.cancels, [id, 'maybe']);
    await _leave(tester, container);
  });

  testWidgets(
    'a failed item shows the bridge reason and resends only by hand',
    (tester) async {
      final bridge = _QueueBridge();
      final container = await _show(tester, bridge);
      bridge.items.add({
        'id': 'agy',
        'text': 'cho agy',
        'state': 'failed',
        'error': 'agy terminal chưa hỗ trợ nhập tin',
        'mode': 'idle',
        'deliverer': 'none',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      });
      await container
          .read(terminalQueueControllerProvider(_key).notifier)
          .refresh();
      await _pump(tester);
      expect(find.text('agy terminal chưa hỗ trợ nhập tin'), findsOneWidget);
      expect(find.byKey(const ValueKey('queue-cancel-agy')), findsOneWidget);
      expect(bridge.enqueues, isEmpty, reason: 'never resent automatically');
      await tester.pump(const Duration(seconds: 40));
      expect(bridge.enqueues, isEmpty);

      await tester.tap(find.byKey(const ValueKey('queue-retry-agy')));
      await _pump(tester);
      expect(bridge.enqueues.single.text, 'cho agy');
      expect(bridge.cancels, ['agy']);
      await _leave(tester, container);
    },
  );

  testWidgets(
    'delivery swaps the bubble for the real message without a duplicate',
    (tester) async {
      final bridge = _QueueBridge();
      final container = await _show(tester, bridge);
      await _type(tester, 'tin sẽ giao');
      final id = bridge.enqueues.single.id;
      expect(find.byKey(ValueKey('queue-item-$id')), findsOneWidget);

      // Delivered, but the history has not caught up: the bubble stays.
      bridge.items.single['state'] = 'delivered';
      await container
          .read(terminalQueueControllerProvider(_key).notifier)
          .refresh();
      await tester.pump();
      expect(find.text('Đã giao'), findsOneWidget);
      expect(find.text('tin sẽ giao'), findsOneWidget);

      // The real message arrives: exactly one copy remains.
      bridge.history.add(
        BridgeMessage.fromJson({
          'id': 'real',
          'role': 'user',
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'parts': [
            {'id': 'real-text', 'type': 'text', 'text': 'tin sẽ giao'},
          ],
        }),
      );
      await container.read(chatControllerProvider(_key).notifier).refresh();
      await _pump(tester);
      expect(find.text('tin sẽ giao'), findsOneWidget);
      expect(find.byKey(ValueKey('queue-item-$id')), findsNothing);
      await _leave(tester, container);
    },
  );

  testWidgets('an idle session sends straight away (no bubble)', (
    tester,
  ) async {
    final bridge = _QueueBridge()
      ..status = 'idle'
      ..state = 'idle'
      ..live = false;
    final container = await _show(tester, bridge);
    await _type(tester, 'rảnh thì gửi luôn');
    await _pump(tester);
    expect(bridge.enqueues, isEmpty);
    expect(bridge.prompts, ['rảnh thì gửi luôn']);
    await _leave(tester, container);
  });

  testWidgets(
    'an older bridge (terminalQueue only) still queues for a live terminal',
    (tester) async {
      final bridge = _QueueBridge()..messageQueue = false;
      final container = await _show(tester, bridge);
      await _type(tester, 'bridge cũ');
      await _pump(tester);
      expect(bridge.enqueues.single.text, 'bridge cũ');
      expect(bridge.enqueues.single.mode, 'idle');
      expect(bridge.prompts, isEmpty);
      final id = bridge.enqueues.single.id;
      expect(find.byKey(ValueKey('queue-item-$id')), findsOneWidget);
      expect(find.byKey(ValueKey('queue-send-now-$id')), findsOneWidget);
      await _leave(tester, container);
    },
  );

  testWidgets(
    'an older bridge does not queue when the terminal cannot take input',
    (tester) async {
      final bridge = _QueueBridge()
        ..messageQueue = false
        ..injectable = null;
      final container = await _show(tester, bridge);
      await _type(tester, 'không queue');
      await _pump(tester);
      expect(bridge.enqueues, isEmpty);
      await _leave(tester, container);
    },
  );
}
