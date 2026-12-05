import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/outbox_store.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _Handoff extends HandoffController {
  _Handoff() : super('server');
  Completer<void>? gate;
  int calls = 0;
  @override
  Map<String, LaneHandoffState> build() => {};
  @override
  Future<bool> beforeSend(
    String id,
    String text, {
    ChatModel? model,
    String? agent,
  }) async {
    calls++;
    await gate?.future;
    return false;
  }
}

class _Client extends FakeChatClient {
  Object? promptError;
  bool failHistory = false;
  bool paginated = false;
  final cursors = <String?>[];

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    if (!paginated) {
      return super.messagePage(
        sessionId,
        directory: directory,
        limit: limit,
        before: before,
      );
    }
    cursors.add(before);
    final offset = int.parse(before ?? '0');
    final size = limit ?? 100;
    return MessagePage(
      messages: history.skip(offset).take(size).toList(),
      nextCursor: offset + size < history.length ? '${offset + size}' : null,
      limit: null,
    );
  }

  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) async {
    await super.promptAsync(
      sessionId,
      directory: directory,
      text: text,
      messageId: messageId,
      model: model,
      agent: agent,
      system: system,
    );
    if (promptError case final error?) throw error;
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async {
    if (failHistory) throw TimeoutException('private-error-marker');
    return super.messages(sessionId, directory: directory, limit: limit);
  }
}

class _Storage extends FakeSecureStore {
  Completer<void>? gate;
  @override
  Future<void> write(String key, String value) async {
    if (key.startsWith('chat.outbox.')) await gate?.future;
    await super.write(key, value);
  }
}

Future<void> _flush() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late ProviderContainer container;
  late _Client client;
  late _Handoff handoff;
  late FakeConnectionManager manager;
  late FakeLanesController lanes;
  late _Storage storage;
  late List<Map<String, Object?>> logs;
  Completer<String?>? systemGate;
  DateTime? testNow;

  ProviderContainer create({bool ready = true}) {
    handoff = _Handoff();
    lanes = FakeLanesController(
      'server',
      LaneState(
        projects: [OpencodeProject(id: 'p', worktree: '/project')],
        lanes: {chatLane.id: chatLane},
      ),
    );
    manager = FakeConnectionManager({
      'server': ServerConnection(
        status: ready ? ConnectionStatus.ready : ConnectionStatus.idle,
      ),
    })..clients['server'] = client;
    return ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(storage),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('server').overrideWith(() => lanes),
        handoffControllerProvider('server').overrideWith(() => handoff),
        outboxLogProvider.overrideWithValue(logs.add),
        outboxClockProvider.overrideWithValue(
          () => testNow ?? DateTime.now().toUtc(),
        ),
        progressPromptProvider.overrideWith(
          (ref) async =>
              systemGate == null ? 'progress-system' : systemGate!.future,
        ),
      ],
    );
  }

  setUp(() {
    client = _Client();
    storage = _Storage();
    logs = [];
    systemGate = null;
    testNow = null;
    container = create();
    addTearDown(() => container.dispose());
  });

  OutboxController outbox() =>
      container.read(outboxControllerProvider('server').notifier);
  OutboxState queue() => container.read(outboxControllerProvider('server'));
  ChatController chat() =>
      container.read(chatControllerProvider(chatKey).notifier);
  Future<ProviderSubscription<dynamic>> open() async {
    final subscription = container.listen(
      chatControllerProvider(chatKey),
      (_, _) {},
    );
    await _flush();
    return subscription;
  }

  Future<void> reconnect() async {
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.reconnecting),
    );
    await _flush();
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    await _flush();
  }

  test('dispose immediately before handoff completes still sends once and reopens accepted', () async {
    final subscription = await open();
    handoff.gate = Completer<void>();
    final sending = chat().send('Nội dung không mất');
    final id = queue().items.single.messageId;
    subscription.close();
    await _flush();
    // ignore: deprecated_member_use
    expect(container.exists(chatControllerProvider(chatKey)), isFalse);
    expect(handoff.calls, 1);
    expect(client.prompts, isEmpty);
    expect((await OutboxStore(storage).read('server')).single.messageId, id);
    handoff.gate!.complete();
    expect(await sending, isTrue);
    expect(client.prompts.single['messageID'], id);
    await open();
    final message = container
        .read(chatControllerProvider(chatKey))
        .messages
        .single;
    expect(message.info.id, id);
    expect(message.text, 'Nội dung không mất');
    expect(message.delivery, MessageDelivery.accepted);
    expect(client.prompts, hasLength(1));
  });

  test(
    'dispose during system prompt or HTTP never cancels the retained send',
    () async {
      final subscription = await open();
      systemGate = Completer<String?>();
      final sending = chat().send('hello');
      final id = queue().items.single.messageId;
      subscription.close();
      await _flush();
      expect(client.prompts, isEmpty);
      client.promptGate = Completer<void>();
      systemGate!.complete('system');
      await _flush();
      expect(client.prompts.single['messageID'], id);
      final reopened = await open();
      expect(
        container
            .read(chatControllerProvider(chatKey))
            .messages
            .single
            .delivery,
        MessageDelivery.sending,
      );
      reopened.close();
      client.promptGate!.complete();
      expect(await sending, isTrue);
      expect(queue().items.single.status, OutboxStatus.accepted);
      expect(client.prompts, hasLength(1));
    },
  );

  test(
    'offline queue survives leaving chat and ready drains it only once',
    () async {
      final subscription = await open();
      await manager.disconnect('server');
      await _flush();
      expect(await chat().send('Gửi khi mất mạng'), isTrue);
      final id = queue().items.single.messageId;
      expect(queue().items.single.status, OutboxStatus.queued);
      expect(client.prompts, isEmpty);
      subscription.close();
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await _flush();
      lanes.emitEvent(chatEvent('reconnected'));
      await _flush();
      expect(client.prompts.single['messageID'], id);
      expect(queue().items.single.status, OutboxStatus.accepted);
    },
  );

  for (final exists in [true, false]) {
    test(
      'timeout reconnect checks history before retry (exists=$exists)',
      () async {
        await open();
        client.promptError = TimeoutException('private-error-marker');
        expect(await chat().send('private-text-marker'), isFalse);
        final id = queue().items.single.messageId;
        expect(queue().items.single.status, OutboxStatus.uncertain);
        client.promptError = null;
        if (exists) {
          client.history = [
            textMessage(id, 'private-text-marker', role: 'user'),
          ];
        }
        await reconnect();
        expect(
          client.prompts.map((prompt) => prompt['messageID']),
          exists ? [id] : [id, id],
        );
        if (exists) {
          expect(queue().items, isEmpty);
          expect(
            container
                .read(chatControllerProvider(chatKey))
                .messages
                .single
                .delivery,
            MessageDelivery.confirmed,
          );
        } else {
          expect(queue().items.single.status, OutboxStatus.accepted);
          expect(queue().items.single.attempts, 2);
        }
        expect(jsonEncode(logs), isNot(contains('private-text-marker')));
        expect(jsonEncode(logs), isNot(contains('private-error-marker')));
      },
    );
  }

  test(
    'failed history check cannot authorize resending an uncertain prompt',
    () async {
      await open();
      client.promptError = TimeoutException('');
      await chat().send('hello');
      client.promptError = null;
      client.failHistory = true;
      await reconnect();
      expect(client.prompts, hasLength(1));
      expect(queue().items.single.status, OutboxStatus.uncertain);
      client.failHistory = false;
      await reconnect();
      expect(client.prompts, hasLength(2));
    },
  );

  test('uncertain reconciliation follows every history cursor before deciding to resend', () async {
    final subscription = await open();
    client.promptError = TimeoutException('');
    await chat().send('older pending');
    final id = queue().items.single.messageId;
    subscription.close();
    await _flush();
    client.paginated = true;
    client.promptError = null;
    client.history = [
      for (var index = 0; index < 205; index++)
        textMessage('history-$index', 'history'),
      textMessage(id, 'older pending', role: 'user'),
    ];
    await reconnect();
    expect(client.cursors, [null, '100', '200']);
    expect(client.prompts, hasLength(1));
    expect(queue().items, isEmpty);
  });

  test(
    'disconnect during handoff requeues before HTTP and sends once on ready',
    () async {
      await open();
      handoff.gate = Completer<void>();
      final sending = chat().send('Wait for handoff');
      await _flush();
      final id = queue().items.single.messageId;
      await manager.disconnect('server');
      await _flush();
      expect(queue().items.single.status, OutboxStatus.queued);
      expect(client.prompts, isEmpty);
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await _flush();
      handoff.gate!.complete();
      await sending;
      await _flush();
      expect(client.prompts.single['messageID'], id);
      expect(queue().items.single.status, OutboxStatus.accepted);
    },
  );

  test('messages in one session serialize their HTTP attempts', () async {
    await open();
    client.promptGate = Completer<void>();
    final first = chat().send('first');
    await _flush();
    await chat().send('second');
    await _flush();
    expect(client.prompts.single['text'], 'first');
    expect(queue().items.last.status, OutboxStatus.queued);
    client.promptGate!.complete();
    await first;
    await _flush();
    expect(client.prompts.map((prompt) => prompt['text']), ['first', 'second']);
    expect(
      queue().items.every((item) => item.status == OutboxStatus.accepted),
      isTrue,
    );
  });

  test('restart retains accepted items and confirms them from server history without a resend', () async {
    await open();
    await chat().send('accepted');
    final id = queue().items.single.messageId;
    container.dispose();
    client.history = [textMessage(id, 'accepted', role: 'user')];
    container = create();
    container.read(outboxControllerProvider('server'));
    await _flush();
    expect(queue().items, isEmpty);
    expect(client.prompts, hasLength(1));
    expect(await OutboxStore(storage).read('server'), isEmpty);
  });

  test('recreating the provider container restores queued, failed and interrupted items', () async {
    await open();
    await manager.disconnect('server');
    await _flush();
    await chat().send('Khôi phục sau khi tắt app');
    final original = queue().items.single;
    final store = OutboxStore(storage);
    await store.write('server', [
      original,
      OutboxItem(
        serverId: 'server',
        sessionId: chatKey.sessionId,
        messageId: 'interrupted',
        directory: '/project',
        text: 'in flight',
        model: chatModel,
        agent: 'plan',
        createdAt: DateTime.utc(2026),
        status: OutboxStatus.sending,
        attempts: 1,
      ),
      OutboxItem(
        serverId: 'server',
        sessionId: chatKey.sessionId,
        messageId: 'failed',
        directory: '/project',
        text: 'fix me',
        createdAt: DateTime.utc(2026),
        status: OutboxStatus.failed,
        attempts: 1,
      ),
    ]);
    container.dispose();
    container = create(ready: false);
    await open();
    expect(queue().items.map((item) => item.status), [
      OutboxStatus.queued,
      OutboxStatus.uncertain,
      OutboxStatus.failed,
    ]);
    expect(queue().items.first.messageId, original.messageId);
    expect(queue().items[1].model!.id, chatModel.id);
    expect(queue().items[1].agent, 'plan');
    expect(
      container.read(chatControllerProvider(chatKey)).messages,
      hasLength(3),
    );
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    await _flush();
    expect(client.prompts.map((prompt) => prompt['messageID']).toSet(), {
      original.messageId,
      'interrupted',
    });
    expect(queue().items.last.status, OutboxStatus.failed);
  });

  test(
    'SSE confirmation removes persisted outbox and defeats late HTTP timeout',
    () async {
      await open();
      client.promptGate = Completer<void>();
      client.promptError = TimeoutException('');
      final sending = chat().send('hello');
      await _flush();
      final id = queue().items.single.messageId;
      lanes.emitEvent(
        chatEvent('message.updated', {
          'info': {'id': id, 'role': 'user', 'sessionID': chatKey.sessionId},
        }),
      );
      client.promptGate!.complete();
      expect(await sending, isTrue);
      await _flush();
      expect(queue().items, isEmpty);
      expect(await OutboxStore(storage).read('server'), isEmpty);
      client.history = [textMessage(id, 'hello', role: 'user')];
      await chat().refresh();
      expect(
        container.read(chatControllerProvider(chatKey)).messages.single.info.id,
        id,
      );
      expect(
        container
            .read(chatControllerProvider(chatKey))
            .messages
            .single
            .delivery,
        MessageDelivery.confirmed,
      );
    },
  );

  test('4xx/model errors wait for explicit retry, and edit preserves existing draft', () async {
    await open();
    client.promptError = OpencodeHttpException(
      400,
      'POST',
      '/session/ses_chat/prompt_async',
    );
    await chat().send('Sửa nội dung này');
    final id = queue().items.single.messageId;
    await reconnect();
    expect(client.prompts, hasLength(1));
    expect(queue().label(chatKey.sessionId), 'Gửi lỗi');
    client.promptError = null;
    expect(await chat().retry(id), isTrue);
    expect(client.prompts.map((prompt) => prompt['messageID']), [id, id]);
    lanes.emitEvent(
      chatEvent('session.error', {
        'error': {'name': 'ModelNotFoundError'},
      }),
    );
    expect(queue().items.single.status, OutboxStatus.failed);
    await reconnect();
    expect(client.prompts, hasLength(2));
    container
        .read(chatPreferencesProvider(chatKey).notifier)
        .draft('Bản nháp khác');
    await chat().editFailed(id);
    expect(
      container.read(chatPreferencesProvider(chatKey)).draft,
      'Bản nháp khác\n\nSửa nội dung này',
    );
    expect(queue().items, isEmpty);
    expect(container.read(chatControllerProvider(chatKey)).messages, isEmpty);
    expect(await OutboxStore(storage).read('server'), isEmpty);
  });

  test(
    'storage is committed before handoff, HTTP and clearing the draft',
    () async {
      await open();
      storage.gate = Completer<void>();
      container.read(chatPreferencesProvider(chatKey).notifier).draft('hello');
      final sending = chat().send('hello');
      await _flush();
      expect(handoff.calls, 0);
      expect(client.prompts, isEmpty);
      expect(container.read(chatPreferencesProvider(chatKey)).draft, 'hello');
      storage.gate!.complete();
      expect(await sending, isTrue);
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
      expect((await OutboxStore(storage).read('server')).single.text, 'hello');
    },
  );

  test('storage failure keeps draft and prevents network; a new draft is not erased', () async {
    await open();
    storage.failNextWriteForKey = OutboxStore.key('server');
    container.read(chatPreferencesProvider(chatKey).notifier).draft('hello');
    expect(await chat().send('hello'), isFalse);
    expect(client.prompts, isEmpty);
    expect(container.read(chatPreferencesProvider(chatKey)).draft, 'hello');
    expect(queue().storageError, isNotNull);
    storage.gate = Completer<void>();
    final sending = chat().send('next');
    container
        .read(chatPreferencesProvider(chatKey).notifier)
        .draft('Đang gõ tin khác');
    storage.gate!.complete();
    await sending;
    expect(
      container.read(chatPreferencesProvider(chatKey)).draft,
      'Đang gõ tin khác',
    );
  });

  test(
    'new-session first prompt is queued without opening a chat controller',
    () async {
      container.read(lanesControllerProvider('server'));
      await _flush();
      final laneController = container.read(
        lanesControllerProvider('server').notifier,
      );
      final session = await laneController.createLane('/project');
      client.promptGate = Completer<void>();
      await laneController.queueFirstMessage(
        session,
        'Tin đầu tiên',
        model: chatModel,
        agent: 'plan',
      );
      await _flush();
      expect(
        // ignore: deprecated_member_use
        container.exists(
          chatControllerProvider((serverId: 'server', sessionId: session.id)),
        ),
        isFalse,
      );
      expect(
        (await OutboxStore(storage).read('server')).single.text,
        'Tin đầu tiên',
      );
      expect(client.prompts.single['sessionID'], session.id);
      expect(
        client.prompts.single['messageID'],
        queue().items.single.messageId,
      );
      client.promptGate!.complete();
      await _flush();
    },
  );

  testWidgets(
    'accepted prompt becomes uncertain after ten minutes without confirmation',
    (tester) async {
      testNow = DateTime.utc(2026);
      // A widget test's fake timer advances without waiting ten real minutes.
      container.read(outboxControllerProvider('server'));
      await tester.pump();
      final queued = outbox().enqueue(
        sessionId: chatKey.sessionId,
        directory: '/project',
        text: 'hello',
        model: chatModel,
        agent: 'build',
      );
      await tester.pump();
      final id = await queued;
      await tester.pump();
      expect(queue().items.single.status, OutboxStatus.accepted);
      testNow = testNow!.add(OutboxController.confirmationTimeout);
      await tester.pump(OutboxController.confirmationTimeout);
      expect(queue().items.single.status, OutboxStatus.uncertain);
      expect(queue().items.single.messageId, id);
      expect(client.prompts, hasLength(1));
      container.dispose();
      container = create(ready: false);
    },
  );
}
