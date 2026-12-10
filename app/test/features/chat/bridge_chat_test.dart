import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_bridge.dart';
import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../lanes/stale_lane_controller_test.dart' show ManualTimer;

class _Transport extends Notifier<OpencodeClient?> {
  @override
  OpencodeClient? build() => null;
  void use(OpencodeClient? client) => state = client;
}

final _transport = NotifierProvider<_Transport, OpencodeClient?>(
  _Transport.new,
);

Future<void> until(bool Function() done) async {
  final caller = StackTrace.current;
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Timed out waiting for bridge state: $caller');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late FakeBridge fake;
  late ProviderContainer container;
  late MultiAgentClient client;
  late ProviderSubscription<ChatState> chat;
  var now = DateTime.now().toUtc();
  ManualTimer? timer;
  const id = 'claude:${FakeBridge.sessionId}';
  const key = (serverId: 'server', sessionId: id);

  setUp(() async {
    now = DateTime.now().toUtc();
    fake = FakeBridge();
    await fake.start();
    final bridge = BridgeSessionClient(
      fake.client,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson((fake.info['backends'] as List).first),
    );
    final oc = FakeChatClient()
      ..projectList = [OpencodeProject(id: 'p', worktree: FakeBridge.directory)]
      ..sessionLists = {
        FakeBridge.directory: [
          OpencodeSession(
            id: FakeBridge.sessionId,
            directory: FakeBridge.directory,
            projectId: 'p',
            title: 'Sửa API',
          ),
        ],
      };
    client = MultiAgentClient(
      opencode: oc,
      backends: {AgentBackendId.claude: bridge},
      bridge: fake.client,
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server')
            .overrideWith((ref) => ref.watch(_transport)),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
        staleLaneClockProvider.overrideWithValue(() => now),
        staleLaneTimerFactoryProvider.overrideWithValue(
          (_, callback) => timer = ManualTimer(callback),
        ),
      ],
    );
    container.read(_transport.notifier).use(client);
    await container.read(settingsControllerProvider.future);
    container.read(lanesControllerProvider('server'));
    await fake.connected.future;
    await until(
      () => container.read(lanesControllerProvider('server')).hasSnapshot,
    );
    chat = container.listen(chatControllerProvider(key), (_, _) {});
    await until(() => !chat.read().loading && chat.read().messages.isNotEmpty);
  });
  tearDown(() async {
    chat.close();
    container.dispose();
    await fake.close();
  });

  test(
    'shows the bridge session model without sending it until chosen',
    () async {
      expect(chat.read().sessionModel, 'haiku');
      expect(chat.read().sessionChatModel?.modelId, 'haiku');
      final controller = container.read(chatControllerProvider(key).notifier);
      expect(await controller.send('pong'), isTrue);
      await until(
        () => container.read(outboxControllerProvider('server')).items.isEmpty,
      );
      expect(fake.prompts, hasLength(1));
      expect(fake.prompts.single.containsKey('model'), isFalse);
    },
  );

  test('uses the chosen model over the bridge session model', () async {
    final controller = container.read(chatControllerProvider(key).notifier);
    await controller.selectModel(
      const ChatModel(providerId: 'claude', modelId: 'sonnet'),
    );
    expect(
      container.read(chatPreferencesProvider(key)).model?.modelId,
      'sonnet',
    );
    expect(chat.read().sessionModel, 'haiku');
    expect(await controller.send('pong'), isTrue);
    await until(
      () => container.read(outboxControllerProvider('server')).items.isEmpty,
    );
    expect(fake.prompts.single['model'], 'sonnet');
  });

  test(
    'accepts a session model id outside the picker list and updates',
    () async {
      fake.sessionModel = 'claude-sonnet-5-5';
      await fake.emit('session.updated', fake.session);
      await until(() => chat.read().sessionModel == 'claude-sonnet-5-5');
      expect(chat.read().sessionChatModel?.modelId, 'claude-sonnet-5-5');

      fake.sessionModel = null;
      await fake.emit('session.updated', fake.session);
      await until(() => chat.read().sessionModel == null);
      expect(chat.read().sessionChatModel, isNull);
    },
  );

  test('Claude history uses measured input and cache for budget warnings with no guessed model window', () async {
    expect(chat.read().lastAssistant?.tokens, isEmpty); // Legacy bridge.
    fake.history.last['tokens'] = {
      'input': 2,
      'output': 8,
      'reasoning': 0,
      'cache': {'read': 2014, 'write': 222},
    };
    await container.read(chatControllerProvider(key).notifier).reload();
    expect(chat.read().lastAssistant?.contextTokens, 2238);
    await container.read(handoffRepositoryProvider.future);
    await container
        .read(handoffRepositoryProvider.notifier)
        .settings(const HandoffSettings(budget: 2000));
    final sessionLists = fake.requests
        .where((path) => path == 'GET /sessions')
        .length;
    final decision = await container
        .read(handoffControllerProvider('server').notifier)
        .inspect(id);
    expect(decision.contextTokens, 2238);
    expect(decision.contextLimit, 0);
    expect(decision.trigger, HandoffTrigger.budget);
    expect(decision.warning, isTrue);
    expect(decision.busy, isFalse);
    for (final status in ['busy', 'active']) {
      fake.status = status;
      final live = await container
          .read(handoffControllerProvider('server').notifier)
          .inspect(id);
      expect(live.contextTokens, 2238);
      expect(live.trigger, HandoffTrigger.budget);
      expect(live.busy, isTrue, reason: status);
      expect(live.canTransfer, isFalse, reason: status);
    }
    expect(
      fake.requests.where((path) => path == 'GET /sessions').length,
      sessionLists,
    );
    expect(fake.requests.any((path) => path.contains('/provider')), isFalse);
  });

  test('SSE usage snapshots replace counters, survive completion and trigger a Claude idle warning', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    final message = <String, dynamic>{
      'id': 'usage-answer',
      'role': 'assistant',
      'createdAt': now,
      'parts': [
        {'id': 'usage-text', 'type': 'text', 'text': 'Done'},
      ],
    };
    final tokens = <String, dynamic>{
      'input': 2,
      'output': 99,
      'reasoning': 83,
      'cache': {'read': 150000, 'write': 687},
    };
    await fake.emit('session.status', {'status': 'busy'});
    await fake.emit('message.created', message);
    for (var i = 0; i < 2; i++) {
      await fake.emit('message.updated', {
        'messageId': message['id'],
        'tokens': tokens,
      });
    }
    await until(() => chat.read().lastAssistant?.contextTokens == 150689);
    final answer = chat.read().lastAssistant!;
    expect(answer.totalTokens, 150871);
    expect(
      chat.read().messages.where((m) => m.info.id == message['id']),
      hasLength(1),
    );
    fake.history.add({...message, 'tokens': tokens});
    await fake.emit('message.completed', {
      'messageId': message['id'],
      'completedAt': now,
      'turnComplete': true,
      'interrupted': false,
      'tokens': tokens,
    });
    await fake.emit('session.status', {'status': 'idle'});
    await until(
      () =>
          container
              .read(handoffControllerProvider('server'))[id]
              ?.decision
              .trigger ==
          HandoffTrigger.budget,
    );
    expect(chat.read().lastAssistant?.tokens, tokens);
  });

  test('HTTP/SSE merges colliding IDs, loads fixture, outbox sends model and streams completion', () async {
    final lanes = container.read(lanesControllerProvider('server'));
    expect(lanes.lanes.keys, containsAll([FakeBridge.sessionId, id]));
    expect(lanes.lanes[id]!.backend, AgentBackendId.claude);
    expect(
      chat.read().messages.any(
        (message) => message.parts.any((part) => part.type == 'reasoning'),
      ),
      isTrue,
    );
    expect(
      chat.read().messages.any(
        (message) => message.parts.any(
          (part) => part.tool == 'Read' && part.toolStatus == 'completed',
        ),
      ),
      isTrue,
    );
    final controller = container.read(chatControllerProvider(key).notifier);
    await controller.selectModel(
      const ChatModel(providerId: 'claude', modelId: 'haiku'),
    );
    expect(await controller.send('pong'), isTrue);
    expect(fake.prompts, hasLength(1));
    await until(
      () => container.read(outboxControllerProvider('server')).items.isEmpty,
    );
    expect(fake.prompts.single['model'], 'haiku');
    expect(fake.prompts.single['id'], isNotEmpty);
    await fake.emit('session.status', {'status': 'busy'});
    await fake.emit('message.created', {
      'id': 'answer',
      'role': 'assistant',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'parts': [],
    });
    await fake.emit('part.delta', {
      'messageId': 'answer',
      'partId': 'think',
      'type': 'reasoning',
      'delta': 'Kiểm tra',
    });
    await fake.emit('part.delta', {
      'messageId': 'answer',
      'partId': 'text',
      'type': 'text',
      'delta': 'pong',
    }, eventId: 'one-delta');
    await fake.emit('part.delta', {
      'messageId': 'answer',
      'partId': 'text',
      'type': 'text',
      'delta': 'pong',
    }, eventId: 'one-delta');
    final completedAt = DateTime.now().toUtc();
    await fake.emit('message.completed', {
      'messageId': 'answer',
      'interrupted': false,
      'completedAt': completedAt.toIso8601String(),
      'turnComplete': true,
      'finish': 'end_turn',
    });
    await until(
      () => chat.read().messages.any(
        (message) =>
            message.info.id == 'answer' && message.info.completedAt != null,
      ),
    );
    final answer = chat.read().messages.firstWhere(
      (message) => message.info.id == 'answer',
    );
    expect(answer.text, 'pong');
    expect(answer.parts.first.type, 'reasoning');
    expect(
      answer.info.completedAt?.millisecondsSinceEpoch,
      completedAt.millisecondsSinceEpoch,
    );
    expect(
      container
          .read(lanesControllerProvider('server'))
          .lanes[id]!
          .lastAssistantResponse
          ?.id,
      'answer',
    );
    await fake.emit('session.status', {'status': 'idle'});
    await until(() => !chat.read().busy);
  });

  test('automatic bridge permission replies once with the local wire ID and ignores replay after resolution', () async {
    final automation = container.read(sessionAutomationProvider(key).notifier);
    await automation.setAutoAccess(true);
    await fake.ask();
    await until(
      () =>
          fake.decisions.isNotEmpty &&
          chat.read().requests.isEmpty &&
          container
                  .read(sessionAutomationProvider(key))
                  .attempts['claude:permission-1']
                  ?.status ==
              AutoPermissionStatus.approved,
    );
    await automation.settled('claude:permission-1');
    expect(fake.decisions, ['once']);
    expect(fake.requests, contains('POST /permissions/permission-1/reply'));
    expect(chat.read().requests, isEmpty);
    expect(chat.read().progressEntries, isEmpty);
    expect(chat.read().progressAnchors, isEmpty);
    await fake.emit('permission.requested', {
      'id': 'permission-1',
      'backend': 'claude',
      'sessionId': FakeBridge.sessionId,
      'tool': 'Read',
      'input': {'file_path': '${FakeBridge.directory}/sample.txt'},
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
    await until(
      () => !container.read(lanesControllerProvider('server')).isLoading,
    );
    await container.read(lanesControllerProvider('server').notifier).refresh();
    expect(fake.decisions, ['once']);
    expect(chat.read().requests, isEmpty);
  });

  test('Auto access waits through SSE loss and approves only the fresh pending snapshot once', () async {
    final automation = container.read(sessionAutomationProvider(key).notifier);
    await automation.setAutoAccess(true);
    container.read(automationForegroundProvider.notifier).set(false);
    await fake.emit('session.status', {'status': 'busy'});
    await fake.ask();
    await fake.ask(id: 'expired-during-gap');
    await until(() => chat.read().busy && chat.read().requests.length == 2);

    fake.eventsGate = Completer<void>();
    await fake.dropEvents();
    await until(() => chat.read().synchronizing && chat.read().error != null);
    container.read(automationForegroundProvider.notifier).set(true);
    await automation.settled('claude:permission-1');
    await container.pump();
    expect(fake.decisions, isEmpty);
    expect(chat.read().thinking, isFalse);
    expect(chat.read().requests, hasLength(2));
    expect(chat.read().canReply, isFalse);

    fake.pending.removeWhere((row) => row['id'] == 'expired-during-gap');
    fake.permissionGate = Completer<void>();
    final reads = fake.requests
        .where((path) => path == 'GET /permissions')
        .length;
    fake.eventsGate!.complete();
    await until(
      () =>
          chat.read().synchronizing &&
          fake.requests.where((path) => path == 'GET /permissions').length >
              reads,
    );
    await container.pump();
    await automation.settled('claude:permission-1');
    expect(fake.decisions, isEmpty);
    expect(chat.read().canReply, isFalse);

    fake.permissionGate!.complete();
    await until(
      () =>
          fake.decisions.length == 1 &&
          chat.read().canReply &&
          chat.read().requests.isEmpty &&
          container
                  .read(sessionAutomationProvider(key))
                  .attempts['claude:permission-1']
                  ?.status ==
              AutoPermissionStatus.approved,
    );
    await automation.settled('claude:permission-1');
    expect(fake.decisions, ['once']);
    expect(chat.read().progressEntries, isEmpty);
    expect(chat.read().progressAnchors, isEmpty);
    expect(
      fake.requests.where((path) => path.startsWith('POST /permissions/')),
      ['POST /permissions/permission-1/reply'],
    );
    expect(container.read(sessionAutomationProvider(key)).attempts.keys, [
      'claude:permission-1',
    ]);

    await fake.emit('permission.requested', {
      'id': 'permission-1',
      'backend': 'claude',
      'sessionId': FakeBridge.sessionId,
      'tool': 'Read',
    });
    await container.read(lanesControllerProvider('server').notifier).refresh();
    await container.read(chatControllerProvider(key).notifier).reload();
    expect(fake.decisions, ['once']);
    expect(chat.read().requests, isEmpty);
  });

  test('temporary approval progress resets across a real SSE reconnect without replaying history', () async {
    final progress = container.listen(
      autoApprovalProgressProvider(key),
      (_, _) {},
    );
    final automation = container.read(sessionAutomationProvider(key).notifier);
    await automation.setAutoAccess(true);
    await fake.emit('session.status', {'status': 'busy'});
    final working = <String, dynamic>{
      'id': 'working',
      'role': 'assistant',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'parts': [
        {
          'id': 'working-tool',
          'type': 'tool',
          'tool': 'Bash',
          'status': 'running',
          'input': {'command': 'pwd'},
        },
      ],
    };
    fake.history.add(working);
    await fake.emit('message.created', working);
    await until(() => chat.read().thinking);
    await fake.ask();
    await until(() => progress.read() == 1);
    expect(chat.read().progressEntries, isEmpty);

    fake.eventsGate = Completer<void>();
    await fake.dropEvents();
    await until(() => chat.read().synchronizing && chat.read().error != null);
    expect(progress.read(), 0);
    fake.eventsGate!.complete();
    await until(() => chat.read().canReply && chat.read().busy);
    expect(progress.read(), 0);
    await fake.emit('permission.requested', {
      'id': 'permission-1',
      'backend': 'claude',
      'sessionId': FakeBridge.sessionId,
      'tool': 'Read',
    });
    await automation.settled('claude:permission-1');
    expect(progress.read(), 0);
    await fake.ask(id: 'after-reconnect');
    await until(() => progress.read() == 1);
    await fake.emit('session.status', {'status': 'idle'});
    await until(() => !chat.read().busy);
    expect(progress.read(), 0);
    await container.read(chatControllerProvider(key).notifier).reload();
    expect(progress.read(), 0);
    expect(chat.read().progressEntries, isEmpty);
    expect(chat.read().progressAnchors, isEmpty);
    expect(fake.decisions, ['once', 'once']);
  });

  test('Auto access removes a 404 request and never retries its replay after reconnect', () async {
    final automation = container.read(sessionAutomationProvider(key).notifier);
    await automation.setAutoAccess(true);
    fake.replyStatus = 404;
    await fake.ask();
    await until(
      () => container
          .read(sessionAutomationProvider(key))
          .resolved
          .contains('claude:permission-1'),
    );
    await automation.settled('claude:permission-1');
    expect(fake.decisions, ['once']);
    expect(chat.read().requests, isEmpty);
    expect(chat.read().replying, isEmpty);
    expect(chat.read().progressEntries, isEmpty);

    fake.eventsGate = Completer<void>();
    await fake.dropEvents();
    await until(() => chat.read().synchronizing && chat.read().error != null);
    fake.eventsGate!.complete();
    await until(() => chat.read().canReply);
    await fake.emit('permission.requested', {
      'id': 'permission-1',
      'backend': 'claude',
      'sessionId': FakeBridge.sessionId,
      'tool': 'Read',
    });
    await automation.setAutoAccess(false);
    await automation.setAutoAccess(true);
    await container.read(lanesControllerProvider('server').notifier).refresh();
    await container.read(chatControllerProvider(key).notifier).reload();
    await automation.settled('claude:permission-1');
    expect(fake.decisions, ['once']);
    expect(
      fake.requests.where((path) => path.startsWith('POST /permissions/')),
      ['POST /permissions/permission-1/reply'],
    );
    expect(chat.read().requests, isEmpty);
    expect(chat.read().progressEntries, isEmpty);
    expect(container.read(sessionAutomationProvider(key)).error, isNull);
  });

  test('once/always/reject replies use bridge IDs; stop interrupts; notifications deduplicate', () async {
    final notices = <NotificationIntent>[];
    final dedup = NotificationDeduplicator();
    final subscription = container
        .read(lanesControllerProvider('server').notifier)
        .transitions
        .listen((transition) {
          final intent = const NotificationPolicy().evaluate(
            event: transition.event,
            before: transition.before,
            after: transition.after,
            context: NotificationContext(
              serverId: 'server',
              foreground: false,
              now: transition.event.receivedAt ?? now,
            ),
          );
          if (intent != null && dedup.accept(intent, transition)) {
            notices.add(intent);
          }
        });
    addTearDown(subscription.cancel);
    final controller = container.read(chatControllerProvider(key).notifier);
    for (final reply in PermissionReply.values) {
      await fake.ask();
      await until(() => chat.read().requests.isNotEmpty);
      await controller.replyPermission(
        chat.read().requests.single as PermissionRequest,
        reply,
      );
      await until(() => chat.read().requests.isEmpty);
    }
    expect(fake.decisions, ['once', 'always', 'reject']);
    await fake.emit('session.status', {'status': 'busy'});
    await until(() => chat.read().busy);
    await controller.stop();
    await until(() => !chat.read().busy);
    expect(fake.interrupts, 1);
    await fake.emit('session.status', {'status': 'idle'});
    await fake.emit('session.error', {
      'code': 'runner_error',
      'message': 'CLI gặp lỗi',
    }, eventId: 'same-error');
    await fake.emit('session.error', {
      'code': 'runner_error',
      'message': 'CLI gặp lỗi',
    }, eventId: 'same-error');
    await until(
      () => notices.any((notice) => notice.kind == NotificationKind.error),
    );
    expect(
      notices.where((notice) => notice.kind == NotificationKind.idle),
      hasLength(1),
    );
    expect(
      notices.where((notice) => notice.kind == NotificationKind.error),
      hasLength(1),
    );
    expect(
      notices.where((notice) => notice.kind == NotificationKind.permission),
      isNotEmpty,
    );
    expect(
      notices.every((notice) => notice.target.backend == AgentBackendId.claude),
      isTrue,
    );
  });

  test('uncertain delivery reconciles and retries the same durable ID after reconnect', () async {
    fake.dropNextPrompt = true;
    final controller = container.read(chatControllerProvider(key).notifier);
    expect(await controller.send('giữ nguyên nội dung'), isFalse);
    final pending = container
        .read(outboxControllerProvider('server'))
        .items
        .single;
    expect(pending.status, OutboxStatus.uncertain);
    container.read(_transport.notifier).use(null);
    await until(() => !chat.read().connected);
    container.read(_transport.notifier).use(client);
    await until(
      () =>
          fake.prompts.length == 2 &&
          container.read(outboxControllerProvider('server')).items.isEmpty,
    );
    expect(fake.prompts.map((prompt) => prompt['id']).toSet(), {
      pending.messageId,
    });
    expect(fake.executions, 1);
    expect(
      chat.read().messages.where(
        (message) => message.info.id == pending.messageId,
      ),
      hasLength(1),
    );
  });

  test('SSE gap recovers a missed permission at the tail and reconciles idle after restart', () async {
    final controller = container.read(chatControllerProvider(key).notifier);
    await fake.emit('session.status', {'status': 'busy'});
    await until(() => chat.read().busy);
    final transitions = <bool>[];
    final subscription = container.listen(
      chatControllerProvider(key),
      (_, state) => transitions.add(!state.synchronizing),
    );
    addTearDown(subscription.close);
    // Close SSE and create a request without publishing its event.
    await fake.dropEvents();
    fake.pending.add({
      'id': 'missed',
      'backend': 'claude',
      'sessionId': FakeBridge.sessionId,
      'tool': 'Bash',
      'input': {'command': 'pwd'},
    });
    await until(() => transitions.contains(false));
    await until(() => chat.read().canReply && chat.read().requests.isNotEmpty);
    expect(chat.read().requests.single.sessionId, id);
    expect(
      chat
          .read()
          .agentTimeline
          .items
          .whereType<RequestTimelineItem>()
          .single
          .request
          .id,
      'claude:missed',
    );
    fake.pending.clear();
    fake.status = 'idle';
    await fake.dropEvents();
    await until(
      () =>
          chat.read().canReply &&
          chat.read().requests.isEmpty &&
          !chat.read().busy,
    );
    expect(chat.read().requestNotice, 'Yêu cầu quyền đã kết thúc');
    expect(chat.read().sessionError, isNull);
    await controller.reload();
    expect(chat.read().busy, isFalse);
  });

  test(
    'permission 404 clears the spinner and resyncs instead of silently failing',
    () async {
      await fake.ask();
      await until(() => chat.read().requests.isNotEmpty);
      fake.replyStatus = 404;
      await container
          .read(chatControllerProvider(key).notifier)
          .replyPermission(
            chat.read().requests.single as PermissionRequest,
            PermissionReply.once,
          );
      expect(chat.read().replying, isEmpty);
      expect(chat.read().requestNotice, contains('hết hạn'));
      await until(() => chat.read().requests.isEmpty);
    },
  );

  test('manual 404 stays resolved through metadata refresh and Auto access only approves remaining requests', () async {
    await fake.ask();
    await fake.ask(id: 'still-pending');
    await until(() => chat.read().requests.length == 2);
    final controller = container.read(chatControllerProvider(key).notifier);
    final expired = chat.read().requests.firstWhere(
      (request) => request.id == 'claude:permission-1',
    ) as PermissionRequest;
    fake.replyStatus = 404;
    await controller.replyPermission(expired, PermissionReply.once);
    await until(() {
      final lanes = container.read(lanesControllerProvider('server'));
      return !lanes.isLoading &&
          lanes.permissions.keys.toList().singleOrNull ==
              'claude:still-pending';
    });
    await controller.reload();
    await container.pump();
    expect(chat.read().replying, isEmpty);
    expect(chat.read().requests.map((request) => request.id), [
      'claude:still-pending',
    ]);
    expect(
      container
          .read(lanesControllerProvider('server'))
          .lanes[id]!
          .pendingPermission,
      1,
    );
    fake.replyStatus = 200;
    await container
        .read(sessionAutomationProvider(key).notifier)
        .setAutoAccess(true);
    await container
        .read(sessionAutomationProvider(key).notifier)
        .settled('claude:still-pending');
    await until(() => chat.read().requests.isEmpty);
    expect(
      fake.requests.where((path) => path.startsWith('POST /permissions/')),
      [
        'POST /permissions/permission-1/reply',
        'POST /permissions/still-pending/reply',
      ],
    );
  });

  test(
    'permissions endpoint failure retains independently loaded history',
    () async {
      fake.permissionStatus = 400;
      fake.history.add({
        'id': 'new-history',
        'role': 'assistant',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'parts': [
          {'id': 'new-text', 'type': 'text', 'text': 'Lịch sử vẫn đọc được'},
        ],
      });
      await container.read(chatControllerProvider(key).notifier).reload();
      expect(chat.read().messages.last.text, 'Lịch sử vẫn đọc được');
      expect(chat.read().error, contains('GET /permission'));
    },
  );

  test(
    'recovery is offered from session snapshot and keeps existing history',
    () async {
      fake.needsRecovery = true;
      final controller = container.read(chatControllerProvider(key).notifier);
      await controller.reload();
      expect(chat.read().resumeBlocked, isTrue);
      final count = chat.read().messages.length;
      await controller.recoverSession();
      expect(chat.read().resumeBlocked, isFalse);
      expect(chat.read().messages, hasLength(count));
      expect(
        fake.requests,
        contains('POST /sessions/${FakeBridge.sessionId}/recover'),
      );
    },
  );

  test(
    'HTTP auth_required reaches chat and retry keeps the durable outbox ID',
    () async {
      fake.authRequired = true;
      final controller = container.read(chatControllerProvider(key).notifier);
      expect(await controller.send('giữ lại khi cần đăng nhập'), isFalse);
      await until(() => chat.read().authRequired);
      final pending = container
          .read(outboxControllerProvider('server'))
          .items
          .single;
      expect(pending.status, OutboxStatus.failed);
      expect(pending.text, 'giữ lại khi cần đăng nhập');
      fake.authRequired = false;
      expect(await controller.retry(pending.messageId), isTrue);
      await until(
        () => container.read(outboxControllerProvider('server')).items.isEmpty,
      );
      expect(fake.prompts.map((row) => row['id']).toSet(), {pending.messageId});
      expect(fake.executions, 1);
    },
  );

  test(
    '409 recovery retry auto-heals with the same outbox ID and clears the card',
    () async {
      fake.needsRecovery = true;
      final controller = container.read(chatControllerProvider(key).notifier);
      expect(await controller.send('gửi lại sau khi phục hồi'), isFalse);
      await until(() => chat.read().resumeBlocked);
      final pending = container
          .read(outboxControllerProvider('server'))
          .items
          .single;
      expect(pending.status, OutboxStatus.failed);
      expect(fake.executions, 0);
      fake.autoRecover = true;
      expect(await controller.retry(pending.messageId), isTrue);
      await until(
        () =>
            !chat.read().resumeBlocked &&
            container.read(outboxControllerProvider('server')).items.isEmpty,
      );
      expect(chat.read().sessionError, isNull);
      expect(fake.prompts.map((row) => row['id']).toSet(), {pending.messageId});
      expect(fake.executions, 1);
      expect(fake.requests.where((path) => path.endsWith('/recover')), isEmpty);
      expect(
        chat.read().progressEntries.where(
          (entry) =>
              entry.text == 'Đã bỏ lượt công cụ dở dang và gửi tin của bạn',
        ),
        hasLength(1),
      );
    },
  );

  test('reload clears a recovery error when the transcript is clean even with error status', () async {
    final controller = container.read(chatControllerProvider(key).notifier);
    fake.needsRecovery = true;
    await fake.emit('session.error', {
      'code': 'claude_resume_incomplete',
      'message': 'Lượt chờ quyền bị gián đoạn.',
    });
    await until(() => chat.read().resumeBlocked);
    fake.needsRecovery = false;
    fake.status = 'error';
    await controller.reload();
    expect(chat.read().resumeBlocked, isFalse);
    expect(chat.read().sessionError, isNull);
  });

  test('older bridge without recovery field still sends and reloads', () async {
    fake.reportsRecovery = false;
    final controller = container.read(chatControllerProvider(key).notifier);
    await controller.reload();
    expect(chat.read().resumeBlocked, isFalse);
    expect(await controller.send('server cũ'), isTrue);
    await until(
      () => container.read(outboxControllerProvider('server')).items.isEmpty,
    );
    expect(fake.executions, 1);
    expect(chat.read().resumeBlocked, isFalse);
  });

  test(
    'auth rejection before chat mounts is retained for the next chat route',
    () async {
      fake.publishPrompts = false;
      final controller = container.read(chatControllerProvider(key).notifier);
      expect(await controller.send('send from another route'), isTrue);
      final pending = container
          .read(outboxControllerProvider('server'))
          .items
          .single;
      chat.close();
      await container.pump();
      await fake.emit('session.error', {
        'code': 'auth_required',
        'message': 'Claude Code trên server chưa đăng nhập',
      });
      await until(
        () =>
            container
                .read(outboxControllerProvider('server'))
                .items
                .single
                .status ==
            OutboxStatus.failed,
      );
      chat = container.listen(chatControllerProvider(key), (_, _) {});
      await until(() => chat.read().authRequired);
      expect(
        chat.read().messages.any(
          (message) =>
              message.info.id == pending.messageId &&
              message.text == pending.text,
        ),
        isTrue,
      );
    },
  );

  test('SSE auth rejection leaves accepted user in outbox through refresh and resends the same ID', () async {
    fake.publishPrompts = false;
    final controller = container.read(chatControllerProvider(key).notifier);
    expect(await controller.send('auth pending'), isTrue);
    final pending = container
        .read(outboxControllerProvider('server'))
        .items
        .single;
    final row = {
      'id': pending.messageId,
      'role': 'user',
      'pending': true,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'parts': [
        {'id': '${pending.messageId}:0', 'type': 'text', 'text': pending.text},
      ],
    };
    fake.history.add(row);
    await fake.emit('message.created', row);
    await controller.reload();
    expect(
      container.read(outboxControllerProvider('server')).items.single.messageId,
      pending.messageId,
    );
    fake.history.remove(row);
    fake.accepted.remove(pending.messageId);
    await fake.emit('session.error', {
      'code': 'auth_required',
      'message': 'Claude Code trên server chưa đăng nhập',
      'promptId': pending.messageId,
    });
    await until(() => chat.read().authRequired);
    await until(
      () =>
          container
              .read(outboxControllerProvider('server'))
              .items
              .single
              .status ==
          OutboxStatus.failed,
    );
    fake.publishPrompts = true;
    expect(await controller.retry(pending.messageId), isTrue);
    await until(
      () => container.read(outboxControllerProvider('server')).items.isEmpty,
    );
    expect(fake.prompts.map((row) => row['id']).toSet(), {pending.messageId});
  });

  test(
    'bridge stale lane uses the shared watchdog and interrupts only once',
    () async {
      await fake.emit('session.status', {'status': 'busy'});
      // Initial SSE handshakes can still be refreshing the snapshot. The shared
      // watchdog intentionally skips checks until that catch-up has completed.
      await container
          .read(lanesControllerProvider('server').notifier)
          .refresh();
      await until(() {
        final lanes = container.read(lanesControllerProvider('server'));
        return chat.read().busy &&
            timer?.isActive == true &&
            lanes.hasSnapshot &&
            !lanes.isLoading &&
            !lanes.reconnecting &&
            lanes.lanes[id]?.lastActivityAt != null;
      });
      now = container
          .read(lanesControllerProvider('server'))
          .lanes[id]!
          .lastActivityAt!
          .add(const Duration(minutes: 61));
      timer!.fire();
      await until(() => fake.interrupts == 1);
      await until(
        () => container
            .read(lanesControllerProvider('server'))
            .lanes[id]!
            .staleNotices
            .isNotEmpty,
      );
      timer!.fire();
      expect(fake.interrupts, 1);
      expect(
        chat.read().progressEntries.single.text,
        contains('không phản hồi'),
      );
    },
  );

  test('Antigravity stays hidden without capabilities and respects advertised subset', () {
    final absent = BridgeSessionClient(
      fake.client,
      AgentBackendId.antigravity,
      BridgeBackendInfo.fromJson({'id': 'antigravity', 'installed': true}),
    );
    expect(absent.capabilities.prompt, isFalse);
    final limited = BridgeSessionClient(
      fake.client,
      AgentBackendId.antigravity,
      BridgeBackendInfo.fromJson({
        'id': 'antigravity',
        'installed': true,
        'capabilities': {'sessions': true, 'history': true, 'prompt': true},
      }),
    );
    expect(limited.capabilities.prompt, isTrue);
    expect(limited.capabilities.permissions, isFalse);
    expect(limited.capabilities.models, isFalse);
    expect(limited.capabilities.interrupt, isFalse);
  });
}
