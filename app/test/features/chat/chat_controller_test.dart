import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/pending_reply_controller.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_state.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _FakeHandoffController extends HandoffController {
  _FakeHandoffController(super.serverId);

  Completer<void>? beforeSendGate;
  Object? beforeSendError;
  bool moved = false;
  int compactedCalls = 0;

  @override
  Map<String, LaneHandoffState> build() => {};

  @override
  Future<HandoffDecision> compacted(
    String id, {
    ChatModel? selectedModel,
  }) async {
    compactedCalls++;
    return const HandoffDecision();
  }

  @override
  Future<bool> beforeSend(
    String id,
    String text, {
    ChatModel? model,
    String? agent,
  }) async {
    final gate = beforeSendGate;
    if (gate != null) await gate.future;
    if (beforeSendError case final error?) throw error;
    return moved;
  }
}

Future<void> flush() async {
  for (var index = 0; index < 8; index++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late ProviderContainer container;
  late FakeChatClient client;
  late FakeLanesController lanes;
  late _FakeHandoffController handoff;
  ChatState state() => container.read(chatControllerProvider(chatKey));
  ChatController controller() =>
      container.read(chatControllerProvider(chatKey).notifier);

  setUp(() {
    client = FakeChatClient();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    handoff = _FakeHandoffController('server');
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
        handoffControllerProvider('server').overrideWith(() => handoff),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> start() async {
    container.listen(chatControllerProvider(chatKey), (_, _) {});
    await flush();
  }

  test('compaction requires a tap and blocks duplicate actions and sends while pending', () async {
    await start();
    expect(client.compactions, 0);
    client.compactionGate = Completer<void>();
    final operation = controller().compact();
    expect(state().compacting, isTrue);
    await expectLater(controller().compact(), throwsStateError);
    expect(await controller().send('next'), isFalse);
    expect(client.compactions, 1);
    client.compactionGate!.complete();
    await operation;
    expect(state().compacting, isFalse);
    expect(client.prompts, isEmpty);
  });

  test('compaction refuses running sessions and pending permissions', () async {
    await start();
    lanes.emitEvent(
      chatEvent('session.status', {
        'status': {'type': 'busy'},
      }),
    );
    await expectLater(controller().compact(), throwsStateError);
    lanes.emitEvent(
      chatEvent('session.status', {
        'status': {'type': 'idle'},
      }),
    );
    lanes.emitEvent(
      chatEvent('permission.asked', {
        'id': 'per_1',
        'permission': 'bash',
        'patterns': ['pwd'],
      }),
    );
    // Native requests are hidden while the bridge evaluates them, but must
    // already block compaction during that asynchronous window.
    await expectLater(controller().compact(), throwsStateError);
    await container
        .read(sessionAutomationProvider(chatKey).notifier)
        .settled('per_1');
    expect(state().requests, hasLength(1));
    await expectLater(controller().compact(), throwsStateError);
    expect(client.compactions, 0);
  });

  test('queued compaction is not treated as finished', () async {
    await start();
    client.compactionOutcome = ContextCompactionOutcome.queued;
    final outcome = await controller().compact();
    expect(outcome, ContextCompactionOutcome.queued);
    expect(client.compactions, 1);
    expect(handoff.compactedCalls, 0);
  });

  test('compaction stays in the current session when idle despite recovery or terminal state', () async {
    await start();
    lanes.emitEvent(
      chatEvent('session.updated', {
        'info': {'needsRecovery': true, 'liveOnTerminal': true},
      }),
    );
    await flush();
    expect(state().resumeBlocked, isTrue);
    expect(state().liveOnTerminal, isTrue);
    await controller().compact();
    expect(client.compactions, 1);
    expect(client.prompts, isEmpty);
    expect(lanes.creations, isEmpty);
    expect(state().compacting, isFalse);
  });

  test('loads directory-scoped history, pending requests and config; reconnect refreshes', () async {
    client.history = [textMessage('msg_a', 'old')];
    client.permissionList = [
      chatPermission(),
      PermissionRequest(
        id: 'per_other',
        sessionId: 'other',
        permission: 'read',
      ),
    ];
    await start();
    expect(state().messages.single.text, 'old');
    expect(state().requests.map((r) => r.id), ['per_1']);
    expect(state().options.defaultModel!.id, chatModel.id);
    expect(client.historyDirectories, ['/project']);
    lanes.emitEvent(chatEvent('reconnecting'));
    expect(state().connected, isFalse);
    client.history = [textMessage('msg_a', 'recovered')];
    client.permissionList = [];
    lanes.emitEvent(chatEvent('reconnected'));
    await flush();
    expect(state().messages.single.text, 'recovered');
    expect(state().requests, isEmpty);
    expect(state().connected, isTrue);
  });

  test(
    'initial todo GET, live replay and prompt system follow persisted setting',
    () async {
      client.todoLists[chatKey.sessionId] = const [
        OpencodeTodo(content: 'Viết model', status: TodoStatus.inProgress),
      ];
      await start();
      expect(state().progress.current!.content, 'Viết model');
      expect(state().progressEntries, isEmpty);
      expect(client.todoRequests.single, (
        sessionId: chatKey.sessionId,
        directory: '/project',
      ));
      final gate = Completer<List<ChatMessage>>();
      client.historyGate = gate;
      final refresh = controller().refresh();
      lanes.emitEvent(
        chatEvent('todo.updated', {
          'todos': [
            {'content': 'Viết model', 'status': 'completed'},
            {'content': 'Viết test', 'status': 'in_progress'},
          ],
        }),
      );
      gate.complete([]);
      await refresh;
      expect(state().progress.activity, '2/2 · Viết test');
      expect(state().progressEntries, hasLength(1));
      expect(await controller().send('Làm tiếp'), true);
      expect(client.prompts.last['system'], progressSystemPrompt);
      await container
          .read(settingsControllerProvider.notifier)
          .setAgentStepProgress(false);
      expect(await controller().send('Tiếp nữa'), true);
      expect(client.prompts.last['system'], isNull);
    },
  );

  test(
    'buffers refresh events and reconciles deltas already included in history',
    () async {
      client.history = [textMessage('msg_a', 'po')];
      await start();
      final gate = Completer<List<ChatMessage>>();
      client.historyGate = gate;
      final refresh = controller().refresh();
      lanes.emitEvent(
        chatEvent('message.part.delta', {
          'messageID': 'msg_a',
          'partID': 'prt_msg_a',
          'field': 'text',
          'delta': 'ng',
        }),
      );
      expect(state().messages.single.text, 'pong');
      gate.complete([textMessage('msg_a', 'pong')]);
      await refresh;
      expect(state().messages.single.text, 'pong');
    },
  );

  test('send adds and clears its optimistic message before handoff inspection completes', () async {
    await start();
    final gate = Completer<void>();
    handoff.beforeSendGate = gate;
    container.read(chatPreferencesProvider(chatKey).notifier).draft('hello');

    final sending = controller().send('hello');
    expect(state().messages.single.delivery, MessageDelivery.sending);
    expect(state().messages.single.text, 'hello');
    // The draft is cleared only after the optimistic message is persisted.
    expect(container.read(chatPreferencesProvider(chatKey)).draft, 'hello');
    await flush();
    expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
    expect(client.prompts, isEmpty);

    gate.complete();
    expect(await sending, isTrue);
    expect(client.prompts.single['text'], 'hello');
  });

  test('a moved send is removed from the old lane', () async {
    await start();
    handoff.moved = true;
    container.read(chatPreferencesProvider(chatKey).notifier).draft('hello');

    expect(await controller().send('hello'), isTrue);
    expect(state().messages, isEmpty);
    expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
    expect(client.prompts, isEmpty);
  });

  test(
    'a handoff inspection error retains a failed message for retry',
    () async {
      await start();
      handoff.beforeSendError = StateError('temporary inspection failure');
      container.read(chatPreferencesProvider(chatKey).notifier).draft('hello');

      expect(await controller().send('hello'), isFalse);
      expect(state().messages.single.delivery, MessageDelivery.failed);
      expect(state().messages.single.text, 'hello');
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
      expect(client.prompts, isEmpty);
    },
  );

  test(
    'retry waits optimistically and handles handoff error or move',
    () async {
      await start();
      client.failPrompt = true;
      expect(await controller().send('retry this'), isFalse);
      final id = state().messages.single.info.id;
      expect(state().messages.single.delivery, MessageDelivery.failed);

      final gate = Completer<void>();
      handoff.beforeSendGate = gate;
      final retrying = controller().retry(id);
      expect(state().messages.single.delivery, MessageDelivery.sending);
      gate.complete();
      expect(await retrying, isFalse);
      expect(state().messages.single.delivery, MessageDelivery.failed);
      expect(state().messages.single.text, 'retry this');

      handoff.beforeSendGate = null;
      handoff.beforeSendError = StateError('inspection failed');
      client.failPrompt = false;
      expect(await controller().retry(id), isFalse);
      expect(state().messages.single.delivery, MessageDelivery.failed);
      expect(state().messages.single.text, 'retry this');

      handoff.beforeSendError = null;
      handoff.moved = true;
      expect(await controller().retry(id), isTrue);
      expect(state().messages, isEmpty);
      expect(client.prompts, hasLength(2));
    },
  );

  test(
    'optimistic failure can retry with stable ID and chosen model/agent',
    () async {
      await start();
      client.failPrompt = true;
      client.promptGate = Completer<void>();
      refPreferences() =>
          container.read(chatPreferencesProvider(chatKey).notifier);
      refPreferences().draft('hello');
      refPreferences().model(const ChatModel(providerId: 'p', modelId: 'm'));
      refPreferences().agent('plan');
      final send = controller().send('hello');
      await flush();
      expect(state().messages.single.delivery, MessageDelivery.sending);
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
      client.promptGate!.complete();
      expect(await send, isFalse);
      expect(state().messages.single.delivery, MessageDelivery.failed);
      final id = state().messages.single.info.id;
      client.failPrompt = false;
      client.promptGate = null;
      expect(await controller().retry(id), isTrue);
      expect(client.prompts.map((p) => p['messageID']), [id, id]);
      expect(client.prompts.last['model'], {'providerID': 'p', 'modelID': 'm'});
      expect(client.prompts.last['agent'], 'plan');
      lanes.emitEvent(
        chatEvent('message.updated', {
          'info': {'id': id, 'sessionID': chatKey.sessionId, 'role': 'user'},
        }),
      );
      expect(state().messages.single.delivery, MessageDelivery.confirmed);
      await controller().refresh();
      // A history page cannot prove that a confirmed message was deleted.
      expect(state().messages.single.info.id, id);
      expect(state().messages.single.delivery, MessageDelivery.confirmed);
    },
  );

  test('last assistant supplies model/agent and SSE confirmation wins over HTTP failure', () async {
    client.history = [textMessage('msg_a', 'answer')];
    await start();
    client.failPrompt = true;
    client.promptGate = Completer<void>();
    final send = controller().send('next');
    await flush();
    final id = client.prompts.single['messageID'];
    lanes.emitEvent(
      chatEvent('message.updated', {
        'info': {'id': id, 'sessionID': chatKey.sessionId, 'role': 'user'},
      }),
    );
    client.promptGate!.complete();
    expect(await send, isTrue);
    expect(client.prompts.single['model'], chatModel.toJson());
    expect(client.prompts.single['agent'], 'build');
    expect(
      state().messages.where((m) => m.info.id == id).single.delivery,
      MessageDelivery.confirmed,
    );
  });

  test(
    'reply locks choices through SSE acknowledgement; failure enables retry',
    () async {
      client.permissionList = [chatPermission()];
      await start();
      client.replyGate = Completer<void>();
      final sending = controller().replyPermission(
        chatPermission(),
        PermissionReply.once,
      );
      expect(state().replying['per_1'], 'once');
      await controller().replyPermission(
        chatPermission(),
        PermissionReply.always,
      );
      expect(client.replies, hasLength(1));
      client.replyGate!.complete();
      await sending;
      expect(state().requests, hasLength(1));
      lanes.emitEvent(chatEvent('permission.replied', {'requestID': 'per_1'}));
      expect(state().requests, isEmpty);
      expect(state().replying, isEmpty);
      client.replyGate = null;
      client.failReply = true;
      // A failed delivery is kept for retry instead of throwing and losing the
      // answer.
      await controller().replyQuestion(chatQuestion(), [
        ['A'],
      ]);
      expect(state().replying, isEmpty);
      final pending = container.read(pendingReplyControllerProvider(chatKey));
      expect(pending.items['que_1']?.waiting, isTrue);
      client.failReply = false;
      await container
          .read(pendingReplyControllerProvider(chatKey).notifier)
          .retry('que_1');
      expect(client.replies.last['answers'], [
        ['A'],
      ]);
      expect(
        container.read(pendingReplyControllerProvider(chatKey)).items,
        isEmpty,
      );
      await controller().stop();
      expect(client.aborts, 1);
      expect(state().stopping, isFalse);
    },
  );

  test('two open chat controllers use the same lane SSE transport', () async {
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    });
    manager.clients['server'] = client;
    final streams = <FakeSseClient>[];
    final shared = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final stream = FakeSseClient(uri);
          streams.add(stream);
          return stream;
        }),
      ],
    );
    addTearDown(shared.dispose);
    shared.listen(chatControllerProvider(chatKey), (_, _) {});
    shared.listen(
      chatControllerProvider((serverId: 'server', sessionId: 'other')),
      (_, _) {},
    );
    await flush();
    expect(streams, hasLength(1));
    streams.single.emit(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_a',
        'field': 'text',
        'delta': 'pong',
      }),
    );
    expect(
      shared.read(chatControllerProvider(chatKey)).messages.single.text,
      'pong',
    );
    expect(
      shared
          .read(
            chatControllerProvider((serverId: 'server', sessionId: 'other')),
          )
          .messages,
      isEmpty,
    );
  });

  test('transport replacement unlocks replies and safely resends interrupted prompts', () async {
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    });
    manager.clients['server'] = client;
    final recovering = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    addTearDown(recovering.dispose);
    recovering.listen(chatControllerProvider(chatKey), (_, _) {});
    await flush();
    final notifier = recovering.read(chatControllerProvider(chatKey).notifier);
    client.promptGate = Completer<void>();
    client.replyGate = Completer<void>();
    client.failPrompt = true;
    client.failReply = true;
    final sending = notifier.send('retry after reconnect');
    await flush();
    final reply = notifier.replyPermission(
      chatPermission(),
      PermissionReply.once,
    );
    final replyFailure = expectLater(reply, completes);
    await manager.disconnect('server');
    await flush();
    var current = recovering.read(chatControllerProvider(chatKey));
    expect(current.replying, isEmpty);
    expect(current.messages.single.delivery, MessageDelivery.uncertain);
    client.promptGate!.complete();
    client.replyGate!.complete();
    expect(await sending, isFalse);
    await replyFailure;
    final replacement = FakeChatClient()..permissionList = [chatPermission()];
    manager.clients['server'] = replacement;
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    await flush();
    current = recovering.read(chatControllerProvider(chatKey));
    expect(current.connected, isTrue);
    expect(current.requests.single.id, 'per_1');
    expect(current.messages.single.delivery, MessageDelivery.accepted);
    expect(
      replacement.prompts.single['messageID'],
      current.messages.single.info.id,
    );
    expect(replacement.prompts, hasLength(1));
    await notifier.replyPermission(chatPermission(), PermissionReply.reject);
    // The choice made while the old tunnel was failing is delivered once the
    // replacement client is up; a second tap on the same card is ignored.
    expect(replacement.replies.single['reply'], 'once');
  });
}
