import 'dart:async';

// fake_async is already pulled in by flutter_test; avoid a new dependency.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/backend_capabilities.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/storage/terminal_queue_store.dart';
import 'package:remote_cli/core/terminal/terminal_queue_gateway.dart';
import 'package:remote_cli/features/chat/terminal_queue_controller.dart';

import '../../support/fake_secure_store.dart';

class FakeQueueGateway implements TerminalQueueGateway {
  TerminalQueueSnapshot snapshot = const TerminalQueueSnapshot(
    injectable: true,
  );
  Object? fetchError;
  Object? enqueueError;
  Object? cancelError;
  Completer<void>? fetchGate;
  Completer<void>? enqueueGate;
  int fetchCount = 0;
  final enqueues = <({String id, String text, TerminalQueueMode mode})>[];
  final cancels = <String>[];

  @override
  Future<TerminalQueueSnapshot> fetchTerminalQueue(String sessionId) async {
    fetchCount++;
    if (fetchGate case final gate?) await gate.future;
    if (fetchError case final error?) throw error;
    return snapshot;
  }

  @override
  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
    String? model,
  }) async {
    if (enqueueGate case final gate?) await gate.future;
    if (enqueueError case final error?) throw error;
    enqueues.add((id: id, text: text, mode: mode));
  }

  @override
  Future<void> cancelTerminalQueueItem(String sessionId, String itemId) async {
    if (cancelError case final error?) throw error;
    cancels.add(itemId);
  }
}

const key = (serverId: 'server-1', sessionId: 'claude:session-1');

TerminalQueueItem item(
  String id,
  TerminalQueueItemState state, {
  String? error,
  TerminalQueueMode mode = TerminalQueueMode.idle,
  String? reason,
}) => TerminalQueueItem(
  id: id,
  text: 'text $id',
  state: state,
  error: error,
  mode: mode,
  reason: reason,
  createdAt: DateTime.utc(2026, 12, 9),
);

ChatMessage userMessage(String id, String text, {DateTime? createdAt}) =>
    ChatMessage(
      info: MessageInfo(
        id: id,
        sessionId: key.sessionId,
        role: 'user',
        createdAt: createdAt,
      ),
      parts: [
        ChatPart({'type': 'text', 'text': text}),
      ],
    );

({ProviderContainer container, FakeSecureStore store}) setUpQueue(
  FakeQueueGateway gateway, {
  FakeSecureStore? store,
}) {
  final storage = store ?? FakeSecureStore();
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(storage),
      terminalQueueGatewayProvider(key).overrideWithValue(gateway),
    ],
  );
  return (container: container, store: storage);
}

Future<TerminalQueueController> restoredController(
  ({ProviderContainer container, FakeSecureStore store}) setup,
) async {
  final controller = setup.container.read(
    terminalQueueControllerProvider(key).notifier,
  );
  await controller.restored;
  return controller;
}

void main() {
  test('bridge reports terminalQueue only when the capability is present', () {
    expect(
      BackendCapabilities.bridge(AgentBackendId.claude, {
        'terminalQueue': true,
      }).terminalQueue,
      isTrue,
    );
    expect(
      BackendCapabilities.bridge(AgentBackendId.claude, const {}).terminalQueue,
      isFalse,
    );
    expect(
      BackendCapabilities.bridge(AgentBackendId.claude, null).terminalQueue,
      isFalse,
    );
    expect(const BackendCapabilities.opencode().terminalQueue, isFalse);
  });

  test('queue mode needs a live terminal and injectable true', () {
    expect(
      terminalQueueActive(
        capability: true,
        liveOnTerminal: true,
        injectable: true,
      ),
      isTrue,
    );
    expect(
      terminalQueueActive(
        capability: true,
        liveOnTerminal: false,
        injectable: true,
      ),
      isFalse,
    );
    expect(
      terminalQueueActive(
        capability: true,
        liveOnTerminal: true,
        injectable: false,
      ),
      isFalse,
    );
    expect(
      terminalQueueActive(
        capability: true,
        liveOnTerminal: true,
        injectable: null,
      ),
      isFalse,
    );
    expect(
      terminalQueueActive(
        capability: false,
        liveOnTerminal: true,
        injectable: true,
      ),
      isFalse,
    );
  });

  test('restart turns sending into unknown and never resends it', () {
    final recovered = recoverTerminalQueueItems([
      item('queued', TerminalQueueItemState.queued),
      item('sending', TerminalQueueItemState.sending),
      item('unknown', TerminalQueueItemState.unknown),
      item('failed', TerminalQueueItemState.failed),
    ]);
    expect(recovered[0].state, TerminalQueueItemState.queued);
    expect(recovered[1].state, TerminalQueueItemState.unknown);
    expect(recovered[1].error, contains('chưa chắc'));
    expect(recovered[2].state, TerminalQueueItemState.unknown);
    expect(recovered[3].state, TerminalQueueItemState.failed);
  });

  test('reason follows session state and item state', () {
    final queued = item('q', TerminalQueueItemState.queued);
    expect(
      terminalQueueReason(
        queued,
        liveOnTerminal: true,
        sessionState: AgentSessionState.running,
      ),
      'Agent đang chạy; sẽ gửi khi rảnh.',
    );
    expect(
      terminalQueueReason(
        item('n', TerminalQueueItemState.queued, mode: TerminalQueueMode.now),
        liveOnTerminal: true,
        sessionState: AgentSessionState.running,
      ),
      'Đang dừng lượt hiện tại để gửi ngay…',
    );
    expect(
      terminalQueueReason(
        item('s', TerminalQueueItemState.sending),
        liveOnTerminal: true,
      ),
      'Đang gửi tới terminal…',
    );
    expect(
      terminalQueueReason(
        queued,
        liveOnTerminal: true,
        sessionState: AgentSessionState.waiting,
      ),
      'Agent đang chờ bạn phản hồi.',
    );
    expect(
      terminalQueueReason(
        queued,
        liveOnTerminal: true,
        waitingForPermission: true,
        waitingForQuestion: true,
      ),
      'Đang chờ bạn phê duyệt quyền.',
    );
    expect(
      terminalQueueReason(
        queued,
        liveOnTerminal: true,
        waitingForQuestion: true,
      ),
      'Đang chờ bạn trả lời câu hỏi.',
    );
    expect(
      terminalQueueReason(queued, liveOnTerminal: true),
      'Đang chuyển vào terminal…',
    );
    expect(
      terminalQueueReason(
        item('u', TerminalQueueItemState.unknown),
        liveOnTerminal: true,
      ),
      contains('không tự gửi lại'),
    );
    expect(
      terminalQueueReason(
        item('f', TerminalQueueItemState.failed, error: 'lỗi riêng'),
        liveOnTerminal: true,
      ),
      'lỗi riêng',
    );
  });

  test('bridge reason and mode are parsed and shown in Vietnamese', () {
    final parsed = TerminalQueueItem.fromJson({
      'id': 'now',
      'text': 'gấp',
      'state': 'queued',
      'mode': 'now',
      'reason': 'terminal_draft',
      'createdAt': '2026-12-09T00:00:00.000Z',
    });
    expect(parsed.mode, TerminalQueueMode.now);
    expect(parsed.reason, 'terminal_draft');
    expect(
      terminalQueueReason(parsed, liveOnTerminal: true),
      'Terminal đang có chữ gõ dở nên chưa dừng được.',
    );
    expect(
      terminalQueueReason(
        item(
          'p',
          TerminalQueueItemState.queued,
          mode: TerminalQueueMode.now,
          reason: 'permission_prompt',
        ),
        liveOnTerminal: true,
      ),
      'Terminal đang chờ phê duyệt quyền nên chưa dừng được.',
    );
    expect(
      terminalQueueReason(
        item(
          'w',
          TerminalQueueItemState.queued,
          mode: TerminalQueueMode.now,
          reason: 'waiting_response',
        ),
        liveOnTerminal: true,
      ),
      'Lượt chạy chưa có phản hồi nên chưa dừng được.',
    );
  });

  test(
    'enqueue starts in sending, defaults to idle, and persists it',
    () async {
      final gateway = FakeQueueGateway();
      gateway.fetchError = const RcBridgeException('offline', 'offline');
      final setup = setUpQueue(gateway);
      addTearDown(setup.container.dispose);
      final controller = await restoredController(setup);

      final pending = controller.enqueue('  xin chào  ');
      final initial = setup.container.read(
        terminalQueueControllerProvider(key),
      );
      expect(initial.items.single.state, TerminalQueueItemState.sending);
      expect(await pending, isTrue);
      expect(
        await controller.enqueue('gấp', mode: TerminalQueueMode.now),
        isTrue,
      );

      expect(gateway.enqueues.map((entry) => entry.mode), [
        TerminalQueueMode.idle,
        TerminalQueueMode.now,
      ]);
      expect(gateway.enqueues.first.text, 'xin chào');
      final saved = await TerminalQueueStore(setup.store)
          .read(key.serverId, key.sessionId);
      expect(saved.map((item) => item.text), ['xin chào', 'gấp']);
      expect(saved.map((item) => item.mode), [
        TerminalQueueMode.idle,
        TerminalQueueMode.now,
      ]);
      expect(saved.first.state, TerminalQueueItemState.sending);
    },
  );

  test(
    'a bridge rejection removes the item so the composer restores text',
    () async {
      final gateway = FakeQueueGateway()
        ..enqueueError = const RcBridgeException(
          'terminal_unavailable',
          'terminal gone',
          status: 409,
        );
      gateway.fetchError = const RcBridgeException('offline', 'offline');
      final setup = setUpQueue(gateway);
      addTearDown(setup.container.dispose);
      final controller = await restoredController(setup);
      final before = gateway.fetchCount;

      expect(await controller.enqueue('chờ'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(gateway.fetchCount, greaterThan(before));
      final state = setup.container.read(terminalQueueControllerProvider(key));
      expect(state.items, isEmpty);
      expect(state.error, contains('Terminal không còn mở'));
      expect(
        await TerminalQueueStore(setup.store).read(key.serverId, key.sessionId),
        isEmpty,
      );
    },
  );

  test('an unknown POST result becomes unknown and keeps the text out of the composer', () async {
    final gateway = FakeQueueGateway()
      ..enqueueError = TimeoutException('network timeout');
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = await restoredController(setup);

    expect(await controller.enqueue('có thể đã gửi'), isTrue);
    final state = setup.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.state, TerminalQueueItemState.unknown);
    expect(state.items.single.error, contains('Chưa xác nhận'));
    final saved = await TerminalQueueStore(setup.store)
        .read(key.serverId, key.sessionId);
    expect(saved.single.state, TerminalQueueItemState.unknown);
  });

  test('refresh adopts the bridge state for an id it already knows', () async {
    final gateway = FakeQueueGateway()
      ..enqueueError = TimeoutException('network timeout');
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = await restoredController(setup);
    await controller.enqueue('chưa rõ');
    await controller.refresh();
    final id = setup.container
        .read(terminalQueueControllerProvider(key))
        .items
        .single
        .id;

    gateway.fetchError = null;
    gateway.snapshot = TerminalQueueSnapshot(
      injectable: true,
      items: [item(id, TerminalQueueItemState.queued)],
    );
    await controller.refresh();

    final state = setup.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.id, id);
    expect(state.items.single.state, TerminalQueueItemState.queued);
  });

  test(
    'old delivered history is not adopted on refresh or after linger',
    () async {
      final old = item('old', TerminalQueueItemState.delivered);
      final gateway = FakeQueueGateway()
        ..snapshot = TerminalQueueSnapshot(injectable: true, items: [old]);
      final setup = setUpQueue(gateway);
      addTearDown(setup.container.dispose);
      final controller = await restoredController(setup);

      await controller.refresh();
      expect(
        setup.container.read(terminalQueueControllerProvider(key)).items,
        isEmpty,
      );
      await controller.refresh();
      expect(
        setup.container.read(terminalQueueControllerProvider(key)).items,
        isEmpty,
      );
    },
  );

  test('queued item is shown on delivered transition', () async {
    final gateway = FakeQueueGateway()
      ..snapshot = TerminalQueueSnapshot(
        injectable: true,
        items: [item('transition', TerminalQueueItemState.queued)],
      );
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = await restoredController(setup);
    await controller.refresh();
    gateway.snapshot = TerminalQueueSnapshot(
      injectable: true,
      items: [item('transition', TerminalQueueItemState.delivered)],
    );
    await controller.refresh();
    final state = setup.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.state, TerminalQueueItemState.delivered);
    expect(state.deliveredAt, contains('transition'));
  });

  test('delivered bubble expires without refresh and stays gone', () {
    fakeAsync((async) {
      final delivered = item('timer', TerminalQueueItemState.delivered);
      final gateway = FakeQueueGateway()
        ..snapshot = TerminalQueueSnapshot(
          injectable: true,
          items: [item('timer', TerminalQueueItemState.queued)],
        );
      final setup = setUpQueue(gateway);
      final controller = setup.container.read(
        terminalQueueControllerProvider(key).notifier,
      );
      async.flushMicrotasks();
      gateway.snapshot = TerminalQueueSnapshot(
        injectable: true,
        items: [delivered],
      );
      final refresh = controller.refresh();
      async.flushMicrotasks();
      expect(
        setup.container.read(terminalQueueControllerProvider(key)).items,
        hasLength(1),
      );

      async.elapse(deliveredBubbleLinger);
      async.flushMicrotasks();
      expect(
        setup.container.read(terminalQueueControllerProvider(key)).items,
        isEmpty,
      );
      final afterExpiry = controller.refresh();
      async.flushMicrotasks();
      expect(
        setup.container.read(terminalQueueControllerProvider(key)).items,
        isEmpty,
      );
      setup.container.dispose();
      // Keep futures observed to avoid unhandled asynchronous errors.
      unawaited(refresh);
      unawaited(afterExpiry);
    });
  });

  test('unknown item reconciles to one recent transcript message and persists removal', () async {
    final gateway = FakeQueueGateway()
      ..snapshot = TerminalQueueSnapshot(
        injectable: true,
        items: [item('uncertain', TerminalQueueItemState.unknown)],
      );
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = await restoredController(setup);
    final uncertain = item('uncertain', TerminalQueueItemState.unknown);
    gateway.snapshot = TerminalQueueSnapshot(
      injectable: true,
      items: [uncertain],
    );
    await controller.refresh(
      messages: [
        userMessage(
          'real',
          '  ${uncertain.text}  ',
          createdAt: uncertain.createdAt.subtract(const Duration(seconds: 10)),
        ),
      ],
    );

    expect(
      setup.container.read(terminalQueueControllerProvider(key)).items,
      isEmpty,
    );
    expect(
      await TerminalQueueStore(setup.store).read(key.serverId, key.sessionId),
      isEmpty,
    );
  });

  test('one transcript message resolves only one matching unknown item', () {
    final first = item('first', TerminalQueueItemState.unknown);
    final second = TerminalQueueItem(
      id: 'second',
      text: first.text,
      state: TerminalQueueItemState.unknown,
      createdAt: first.createdAt,
    );
    final resolved = reconcileUnknownQueueItems(
      [first, second],
      [
        userMessage(
          'real',
          first.text,
          createdAt: first.createdAt.add(const Duration(seconds: 1)),
        ),
      ],
    );
    expect(resolved, [second]);
    expect(
      reconcileUnknownQueueItems(
        [first],
        [
          userMessage(
            'old',
            first.text,
            createdAt: first.createdAt.subtract(const Duration(seconds: 11)),
          ),
        ],
      ),
      [first],
    );
    expect(
      reconcileUnknownQueueItems([first], [userMessage('no-time', first.text)]),
      [first],
    );
  });

  test(
    'transcript message resolves the same item across refreshes only',
    () async {
      final first = item('first', TerminalQueueItemState.unknown);
      final second = TerminalQueueItem(
        id: 'second',
        text: first.text,
        state: TerminalQueueItemState.unknown,
        createdAt: first.createdAt,
      );
      final transcript = [
        userMessage(
          'real',
          first.text,
          createdAt: first.createdAt.add(const Duration(seconds: 1)),
        ),
      ];
      final gateway = FakeQueueGateway()
        ..snapshot = TerminalQueueSnapshot(
          injectable: true,
          items: [first, second],
        );
      final setup = setUpQueue(gateway);
      addTearDown(setup.container.dispose);
      final controller = await restoredController(setup);

      await controller.refresh(messages: transcript);
      await controller.refresh(messages: transcript);

      final state = setup.container.read(terminalQueueControllerProvider(key));
      expect(state.items.map((entry) => entry.id), ['second']);
      final saved = await TerminalQueueStore(setup.store)
          .read(key.serverId, key.sessionId);
      expect(saved.map((entry) => entry.id), ['second']);
    },
  );

  test(
    'refresh during POST keeps the sending item and does not overlap',
    () async {
      final gateway = FakeQueueGateway();
      gateway.fetchError = const RcBridgeException('offline', 'offline');
      final setup = setUpQueue(gateway);
      addTearDown(setup.container.dispose);
      final controller = await restoredController(setup);
      final gate = Completer<void>();
      gateway.enqueueGate = gate;

      final pending = controller.enqueue('đang gửi');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(
        setup.container
            .read(terminalQueueControllerProvider(key))
            .items
            .single
            .state,
        TerminalQueueItemState.sending,
      );
      await controller.refresh();
      expect(
        setup.container
            .read(terminalQueueControllerProvider(key))
            .items
            .single
            .state,
        TerminalQueueItemState.sending,
      );

      final fetchGate = Completer<void>();
      gateway.fetchGate = fetchGate;
      gateway.fetchCount = 0;
      final first = controller.refresh();
      final second = controller.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(gateway.fetchCount, 1);
      fetchGate.complete();
      await Future.wait([first, second]);

      gate.complete();
      expect(await pending, isTrue);
    },
  );

  test('cancel of a local-only item treats 404 as removed', () async {
    final gateway = FakeQueueGateway();
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = await restoredController(setup);
    await controller.enqueue('chỉ trên máy');
    final id = setup.container
        .read(terminalQueueControllerProvider(key))
        .items
        .single
        .id;
    gateway.cancelError = const RcBridgeException(
      'queue_item_not_found',
      'not found',
      status: 404,
    );

    expect(await controller.cancel(id), isTrue);
    expect(
      setup.container.read(terminalQueueControllerProvider(key)).items,
      isEmpty,
    );
    expect(
      await TerminalQueueStore(setup.store).read(key.serverId, key.sessionId),
      isEmpty,
    );
  });

  test('pending items survive a restart with the same storage', () async {
    final gateway = FakeQueueGateway();
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final store = FakeSecureStore();
    final first = setUpQueue(gateway, store: store);
    final firstController = await restoredController(first);
    await firstController.enqueue('giữ qua restart');
    first.container.dispose();

    final second = setUpQueue(
      FakeQueueGateway()
        ..fetchError = const RcBridgeException('offline', 'offline'),
      store: store,
    );
    addTearDown(second.container.dispose);
    await restoredController(second);

    final state = second.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.text, 'giữ qua restart');
    expect(state.items.single.state, TerminalQueueItemState.unknown);
  });
}
