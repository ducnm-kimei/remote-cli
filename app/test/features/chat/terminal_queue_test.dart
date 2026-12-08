import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/backend_capabilities.dart';
import 'package:remote_cli/core/bridge/models.dart';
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
  final enqueues = <({String id, String text, TerminalQueueMode mode})>[];
  final cancels = <String>[];

  @override
  Future<TerminalQueueSnapshot> fetchTerminalQueue(String sessionId) async {
    if (fetchError case final error?) throw error;
    return snapshot;
  }

  @override
  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
  }) async {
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
}) => TerminalQueueItem(
  id: id,
  text: 'text $id',
  state: state,
  error: error,
  createdAt: DateTime.utc(2026, 12, 9),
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
      'Agent đang chạy.',
    );
    expect(
      terminalQueueReason(
        queued,
        liveOnTerminal: true,
        sessionState: AgentSessionState.waiting,
      ),
      'Đang chờ bạn phê duyệt quyền.',
    );
    expect(
      terminalQueueReason(queued, liveOnTerminal: true),
      'Terminal đang bận hoặc đang gõ dở.',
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

  test('enqueue defaults to idle, now uses now, and persists', () async {
    final gateway = FakeQueueGateway();
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = setup.container.read(
      terminalQueueControllerProvider(key).notifier,
    );
    await controller.restored;

    expect(await controller.enqueue('  xin chào  '), isTrue);
    expect(
      await controller.enqueue('gấp', mode: TerminalQueueMode.now),
      isTrue,
    );

    expect(gateway.enqueues.map((entry) => entry.mode), [
      TerminalQueueMode.idle,
      TerminalQueueMode.now,
    ]);
    expect(gateway.enqueues.first.text, 'xin chào');
    final state = setup.container.read(terminalQueueControllerProvider(key));
    expect(state.items.map((item) => item.text), ['xin chào', 'gấp']);
    final saved = await TerminalQueueStore(setup.store)
        .read(key.serverId, key.sessionId);
    expect(saved.map((item) => item.text), ['xin chào', 'gấp']);
  });

  test('a full queue marks the item failed with a Vietnamese reason', () async {
    final gateway = FakeQueueGateway()
      ..enqueueError = const RcBridgeException('queue_full', 'full');
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = setup.container.read(
      terminalQueueControllerProvider(key).notifier,
    );
    await controller.restored;

    expect(await controller.enqueue('chờ'), isFalse);
    final state = setup.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.state, TerminalQueueItemState.failed);
    expect(
      terminalQueueReason(state.items.single, liveOnTerminal: true),
      contains('đầy'),
    );
  });

  test('unknown items are shown but never sent again automatically', () async {
    final gateway = FakeQueueGateway()
      ..snapshot = const TerminalQueueSnapshot(injectable: false, items: []);
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = setup.container.read(
      terminalQueueControllerProvider(key).notifier,
    );
    gateway.snapshot = TerminalQueueSnapshot(
      injectable: true,
      items: [item('u', TerminalQueueItemState.unknown)],
    );
    await controller.refresh();

    final state = setup.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.state, TerminalQueueItemState.unknown);
    expect(state.injectable, isTrue);
    expect(gateway.enqueues, isEmpty);
  });

  test('cancel removes a waiting item and calls the bridge', () async {
    final gateway = FakeQueueGateway();
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final setup = setUpQueue(gateway);
    addTearDown(setup.container.dispose);
    final controller = setup.container.read(
      terminalQueueControllerProvider(key).notifier,
    );
    await controller.restored;
    await controller.enqueue('huỷ tôi');
    final id = setup.container
        .read(terminalQueueControllerProvider(key))
        .items
        .single
        .id;

    expect(await controller.cancel(id), isTrue);
    expect(gateway.cancels, [id]);
    expect(
      setup.container.read(terminalQueueControllerProvider(key)).items,
      isEmpty,
    );
    expect(
      await setup.container
          .read(terminalQueueStoreProvider)
          .read(key.serverId, key.sessionId),
      isEmpty,
    );
  });

  test('pending items survive a restart with the same storage', () async {
    final gateway = FakeQueueGateway();
    gateway.fetchError = const RcBridgeException('offline', 'offline');
    final store = FakeSecureStore();
    final first = setUpQueue(gateway, store: store);
    final firstController = first.container.read(
      terminalQueueControllerProvider(key).notifier,
    );
    await firstController.restored;
    await firstController.enqueue('giữ qua restart');
    first.container.dispose();

    final second = setUpQueue(
      FakeQueueGateway()
        ..fetchError = const RcBridgeException('offline', 'offline'),
      store: store,
    );
    addTearDown(second.container.dispose);
    final secondController = second.container.read(
      terminalQueueControllerProvider(key).notifier,
    );
    await secondController.restored;

    final state = second.container.read(terminalQueueControllerProvider(key));
    expect(state.items.single.text, 'giữ qua restart');
    expect(state.items.single.state, TerminalQueueItemState.queued);
  });
}
