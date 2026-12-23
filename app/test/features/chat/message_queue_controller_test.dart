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

import '../../support/fake_chat.dart';
import '../../support/fake_secure_store.dart';
import 'terminal_queue_test.dart' show FakeQueueGateway;

const _local = (serverId: 'server-1', sessionId: 'ses_local');
const _bridge = (serverId: 'server-1', sessionId: 'claude:native');

class _Host implements LocalQueueHost {
  bool isIdle = false;
  bool persist = true;
  final events = <String>[];

  @override
  bool get idle => isIdle;

  @override
  Future<bool> send(
    String text, {
    List<Map<String, dynamic>> attachments = const [],
    String? model,
    required void Function() onPersisted,
  }) async {
    events.add('send:$text');
    if (persist) onPersisted();
    return persist;
  }

  @override
  Future<void> abort() async {
    events.add('abort');
    isIdle = true;
  }
}

ProviderContainer _container(
  TerminalQueueKey key, {
  FakeSecureStore? store,
  TerminalQueueGateway? gateway,
}) => ProviderContainer(
  overrides: [
    secureStoreProvider.overrideWithValue(store ?? FakeSecureStore()),
    localQueueHoldProvider.overrideWithValue(Duration.zero),
    terminalQueueGatewayProvider(key).overrideWithValue(gateway),
  ],
);

Future<void> _settle() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

TerminalQueueItem _item(
  String id,
  TerminalQueueItemState state, {
  String? text,
}) => TerminalQueueItem(
  id: id,
  text: text ?? 'text $id',
  state: state,
  createdAt: DateTime.utc(2026, 12, 23),
);

void main() {
  group('opencode local queue', () {
    late ProviderContainer container;
    late TerminalQueueController queue;
    late _Host host;

    Future<void> start({FakeSecureStore? shared}) async {
      container = _container(_local, store: shared ?? FakeSecureStore());
      addTearDown(container.dispose);
      queue = container.read(terminalQueueControllerProvider(_local).notifier);
      await queue.restored;
      host = _Host();
      queue.attachHost(host);
    }

    TerminalQueueState state() =>
        container.read(terminalQueueControllerProvider(_local));

    test('a busy session keeps messages queued and sends nothing', () async {
      await start();
      expect(await queue.enqueue('một'), isTrue);
      expect(await queue.enqueue('hai'), isTrue);
      await _settle();
      expect(host.events, isEmpty);
      expect(state().items.map((item) => item.state), [
        TerminalQueueItemState.queued,
        TerminalQueueItemState.queued,
      ]);
    });

    test('idle session delivers in order and the bubble is replaced', () async {
      await start();
      await queue.enqueue('một');
      await queue.enqueue('hai');
      host.isIdle = true;
      await queue.pumpLocal();
      await _settle();
      expect(host.events, ['send:một', 'send:hai']);
      expect(state().items, isEmpty);
    });

    test('cancel removes the message and it is never sent', () async {
      await start();
      await queue.enqueue('huỷ tôi');
      final id = state().items.single.id;
      expect(await queue.cancel(id), isTrue);
      host.isIdle = true;
      await queue.pumpLocal();
      await _settle();
      expect(host.events, isEmpty);
      expect(state().items, isEmpty);
      expect(
        await TerminalQueueStore(container.read(secureStoreProvider))
            .read(_local.serverId, _local.sessionId),
        isEmpty,
      );
    });

    test('send now aborts the running turn, then sends that message', () async {
      await start();
      await queue.enqueue('đầu');
      await queue.enqueue('gấp');
      final urgent = state().items.last.id;
      expect(await queue.sendNow(urgent), isTrue);
      expect(host.events, ['abort', 'send:gấp']);
      expect(state().items.map((item) => item.text), ['đầu']);
    });

    test('send now on an idle session does not abort', () async {
      await start();
      await queue.enqueue('nhanh');
      host.isIdle = true;
      // Keep the pump from delivering first so sendNow is what sends.
      final id = state().items.single.id;
      expect(await queue.sendNow(id), isTrue);
      expect(host.events, ['send:nhanh']);
    });

    test('waiting messages survive a restart and then deliver', () async {
      final shared = FakeSecureStore();
      await start(shared: shared);
      await queue.enqueue('qua restart');
      container.dispose();

      await start(shared: shared);
      expect(state().items.single.text, 'qua restart');
      expect(state().items.single.state, TerminalQueueItemState.queued);
      host.isIdle = true;
      await queue.pumpLocal();
      await _settle();
      expect(host.events, ['send:qua restart']);
    });

    test('a message caught mid-send by a restart is not resent', () async {
      final shared = FakeSecureStore();
      await TerminalQueueStore(shared).write(
        _local.serverId,
        _local.sessionId,
        [_item('s', TerminalQueueItemState.sending)],
      );
      await start(shared: shared);
      host.isIdle = true;
      await queue.pumpLocal();
      await _settle();
      expect(state().items.single.state, TerminalQueueItemState.unknown);
      expect(host.events, isEmpty);
      // Cancelling an unknown item is still allowed (the UI asks first).
      expect(await queue.cancel('s'), isTrue);
    });

    test(
      'a send which never reached the outbox fails and can be retried by hand',
      () async {
        await start();
        await queue.enqueue('lỗi');
        host
          ..persist = false
          ..isIdle = true;
        await queue.pumpLocal();
        await _settle();
        expect(state().items.single.state, TerminalQueueItemState.failed);
        // No automatic resend.
        await queue.pumpLocal();
        await _settle();
        expect(host.events, ['send:lỗi']);

        host.persist = true;
        expect(await queue.retry(state().items.single.id), isTrue);
        await _settle();
        expect(host.events, ['send:lỗi', 'send:lỗi']);
        expect(state().items, isEmpty);
      },
    );

    test('images are kept on the item and handed to the send path', () async {
      await start();
      await queue.enqueue(
        'ảnh',
        attachments: [
          const ChatImageAttachment(
            localPath: '/tmp/a.png',
            filename: 'a.png',
            mimeType: 'image/png',
            sizeBytes: 3,
          ).toJson(),
        ],
      );
      final saved = await TerminalQueueStore(
        container.read(secureStoreProvider),
      ).read(_local.serverId, _local.sessionId);
      expect(saved.single.attachments.single['filename'], 'a.png');
    });
  });

  group('bridge queue', () {
    test(
      'send now drops the waiting copy and queues the text with mode now',
      () async {
        final gateway = FakeQueueGateway();
        gateway.fetchError = const RcBridgeException('offline', 'offline');
        final container = _container(_bridge, gateway: gateway);
        addTearDown(container.dispose);
        final queue = container.read(
          terminalQueueControllerProvider(_bridge).notifier,
        );
        await queue.restored;
        await queue.enqueue('chờ');
        final id = container
            .read(terminalQueueControllerProvider(_bridge))
            .items
            .single
            .id;
        // The bridge reports it as waiting.
        gateway.fetchError = null;
        gateway.snapshot = TerminalQueueSnapshot(
          injectable: true,
          items: [_item(id, TerminalQueueItemState.queued, text: 'chờ')],
        );
        await _settle();
        await queue.refresh();

        expect(await queue.sendNow(id), isTrue);
        expect(gateway.cancels, [id]);
        expect(gateway.enqueues.last.text, 'chờ');
        expect(gateway.enqueues.last.mode, TerminalQueueMode.now);
      },
    );

    test('a copy already being delivered is not sent twice', () async {
      final gateway = FakeQueueGateway()
        ..cancelError = const RcBridgeException(
          'queue_item_sending',
          'sending',
          status: 409,
        );
      gateway.fetchError = const RcBridgeException('offline', 'offline');
      final container = _container(_bridge, gateway: gateway);
      addTearDown(container.dispose);
      final queue = container.read(
        terminalQueueControllerProvider(_bridge).notifier,
      );
      await queue.restored;
      await queue.enqueue('đang giao');
      final id = container
          .read(terminalQueueControllerProvider(_bridge))
          .items
          .single
          .id;
      gateway.enqueues.clear();
      gateway.fetchError = null;
      gateway.snapshot = TerminalQueueSnapshot(
        injectable: true,
        items: [_item(id, TerminalQueueItemState.queued, text: 'đang giao')],
      );
      await _settle();
      await queue.refresh();

      expect(await queue.sendNow(id), isFalse);
      expect(gateway.enqueues, isEmpty);
    });

    test(
      'failed items are resent only on request, never automatically',
      () async {
        final gateway = FakeQueueGateway()
          ..snapshot = TerminalQueueSnapshot(
            injectable: true,
            items: [
              _item(
                'f',
                TerminalQueueItemState.failed,
                text: 'hỏng',
              ).copyWith(error: 'agy terminal chưa hỗ trợ'),
            ],
          );
        final container = _container(_bridge, gateway: gateway);
        addTearDown(container.dispose);
        final queue = container.read(
          terminalQueueControllerProvider(_bridge).notifier,
        );
        await queue.restored;
        await queue.refresh();
        expect(gateway.enqueues, isEmpty);
        gateway.snapshot = const TerminalQueueSnapshot(injectable: true);
        expect(await queue.retry('f'), isTrue);
        expect(gateway.enqueues.single.text, 'hỏng');
        expect(gateway.cancels, ['f']);
      },
    );
  });

  group('routing', () {
    bool route({
      bool local = false,
      bool messageQueue = false,
      bool terminalQueue = false,
      bool busy = false,
      AgentSessionState? sessionState,
      bool hasRequests = false,
      bool liveOnTerminal = false,
      String? liveKind,
      bool? injectable,
      bool waiting = false,
    }) => routeThroughQueue(
      local: local,
      messageQueue: messageQueue,
      terminalQueue: terminalQueue,
      busy: busy,
      sessionState: sessionState,
      hasRequests: hasRequests,
      liveOnTerminal: liveOnTerminal,
      liveKind: liveKind,
      injectable: injectable,
      hasWaitingItems: waiting,
    );

    test('messageQueue backends queue every active session', () {
      expect(route(messageQueue: true, busy: true), isTrue);
      expect(
        route(messageQueue: true, sessionState: AgentSessionState.running),
        isTrue,
      );
      expect(route(messageQueue: true, liveOnTerminal: true), isTrue);
      expect(route(messageQueue: true, liveKind: 'bg'), isTrue);
      expect(route(messageQueue: true, hasRequests: true), isTrue);
      expect(route(messageQueue: true), isFalse);
      expect(route(messageQueue: true, waiting: true), isTrue);
    });

    test('opencode queues locally only while busy or when others wait', () {
      expect(route(local: true), isFalse);
      expect(route(local: true, busy: true), isTrue);
      expect(route(local: true, waiting: true), isTrue);
      expect(route(local: true, liveOnTerminal: true), isFalse);
    });

    test('an older bridge keeps the terminal-only behaviour', () {
      expect(
        route(terminalQueue: true, liveOnTerminal: true, injectable: true),
        isTrue,
      );
      expect(
        route(terminalQueue: true, liveOnTerminal: true, injectable: null),
        isFalse,
      );
      expect(route(terminalQueue: true, busy: true), isFalse);
      expect(route(terminalQueue: true, waiting: true), isFalse);
    });

    test('capability parsing keeps terminalQueue and adds messageQueue', () {
      final old = BackendCapabilities.bridge(AgentBackendId.claude, {
        'terminalQueue': true,
      });
      expect(old.terminalQueue, isTrue);
      expect(old.messageQueue, isFalse);
      expect(old.hasQueueEndpoint, isTrue);
      for (final backend in [
        AgentBackendId.claude,
        AgentBackendId.antigravity,
      ]) {
        final next = BackendCapabilities.bridge(backend, {
          'messageQueue': true,
        });
        expect(next.messageQueue, isTrue);
        expect(next.hasQueueEndpoint, isTrue);
      }
      expect(
        BackendCapabilities.bridge(AgentBackendId.codex, {
          'protocol': 'app-server-v2-0.174.0',
          'messageQueue': true,
        }).messageQueue,
        isTrue,
      );
      expect(const BackendCapabilities.opencode().messageQueue, isFalse);
    });
  });

  group('bubbles', () {
    test('a delivered bubble stays until the real message is in the chat', () {
      final delivered = _item(
        'd',
        TerminalQueueItemState.delivered,
        text: 'xin chào',
      );
      final now = DateTime.utc(2026, 12, 23, 0, 0, 3);
      final seen = {'d': DateTime.utc(2026, 12, 23, 0, 0, 1)};
      expect(
        visibleQueueItems(
          [delivered],
          messages: const [],
          deliveredAt: seen,
          now: now,
        ),
        hasLength(1),
      );
      expect(
        visibleQueueItems(
          [delivered],
          messages: [
            textMessage(
              'u1',
              'xin chào',
              role: 'user',
              created: DateTime.utc(
                2026,
                12,
                23,
                0,
                0,
                2,
              ).millisecondsSinceEpoch,
            ),
          ],
          deliveredAt: seen,
          now: now,
        ),
        isEmpty,
      );
      // An older identical message does not hide it, and time eventually does.
      expect(
        visibleQueueItems(
          [delivered],
          messages: [textMessage('old', 'xin chào', role: 'user')],
          deliveredAt: seen,
          now: now,
        ),
        hasLength(1),
      );
      expect(
        visibleQueueItems(
          [delivered],
          messages: const [],
          deliveredAt: seen,
          now: now.add(const Duration(seconds: 30)),
        ),
        isEmpty,
      );
    });

    test('waiting, unknown and failed bubbles are always visible', () {
      final items = [
        for (final state in [
          TerminalQueueItemState.queued,
          TerminalQueueItemState.sending,
          TerminalQueueItemState.unknown,
          TerminalQueueItemState.failed,
        ])
          _item(state.name, state),
      ];
      expect(
        visibleQueueItems(items, messages: const [], deliveredAt: const {}),
        hasLength(4),
      );
    });

    test('reasons name why a message waits', () {
      final queued = _item('q', TerminalQueueItemState.queued);
      expect(
        terminalQueueReason(
          queued,
          liveOnTerminal: false,
          sessionState: AgentSessionState.running,
          local: true,
        ),
        'Agent đang chạy; sẽ gửi khi rảnh.',
      );
      expect(
        terminalQueueReason(
          queued,
          liveOnTerminal: false,
          sessionState: AgentSessionState.waiting,
          local: true,
        ),
        'Đang chờ bạn phê duyệt quyền.',
      );
      expect(
        terminalQueueReason(
          queued.copyWith(reason: 'terminal_draft'),
          liveOnTerminal: true,
        ),
        'Terminal đang có chữ gõ dở; sẽ gửi khi ô nhập trống.',
      );
      expect(
        terminalQueueReason(
          _item('s', TerminalQueueItemState.sending),
          liveOnTerminal: false,
          local: true,
        ),
        'Đang giao tin…',
      );
    });
  });
}
