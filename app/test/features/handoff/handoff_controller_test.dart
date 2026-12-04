import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/provider_profile.dart';
import 'package:remote_cli/features/servers/provider_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'handoff_service_test.dart' show SummaryRunner;

Future<void> flush() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

ChatMessage usageMessage({String? error, int tokens = 200000, int turns = 1}) =>
    ChatMessage(
      info: MessageInfo(
        id: 'a',
        sessionId: chatLane.id,
        role: 'assistant',
        model: chatModel,
        agent: 'plan',
        tokens: {'input': tokens},
        error: error,
      ),
      parts: List.generate(turns, (_) => ChatPart({'type': 'step-finish'})),
    );

void main() {
  late ProviderContainer container;
  late FakeSecureStore store;
  late FakeChatClient client;
  late SummaryRunner runner;
  late FakeLanesController lanes;
  HandoffController controller() =>
      container.read(handoffControllerProvider('server').notifier);
  setUp(() async {
    client = FakeChatClient()
      ..history = [
        textMessage('u', 'unfinished task', role: 'user'),
        usageMessage(),
      ];
    store = FakeSecureStore();
    runner = SummaryRunner();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
        handoffServiceProvider.overrideWithValue(
          HandoffService(runner: runner),
        ),
      ],
    );
    await container.read(handoffRepositoryProvider.future);
    container.read(lanesControllerProvider('server'));
    addTearDown(container.dispose);
  });
  test('idle proactively marks threshold but transfers only with the next user request', () async {
    controller().onEvent(chatEvent('session.idle'));
    await flush();
    expect(
      container
          .read(handoffControllerProvider('server'))[chatLane.id]
          ?.decision
          .trigger,
      HandoffTrigger.budget,
    );
    expect(runner.calls, 0);
    expect(await controller().beforeSend(chatLane.id, 'new request'), true);
    expect(runner.calls, 1);
    expect(client.prompts.first['sessionID'], 'ses_created');
    expect(
      client.prompts.first['text'],
      contains('### Yêu cầu đang dở\nnew request'),
    );
    expect(client.prompts.first['model'], chatModel.toJson());
    expect(client.prompts.first['agent'], 'plan');
    expect(
      (await container.read(handoffRepositoryProvider.future))
          .outgoing('server', chatLane.id)
          ?.accepted,
      true,
    );
  });
  test('assistant limit error learns provider and automatically continues pending request', () async {
    client.history = [
      textMessage('u', 'unfinished task', role: 'user'),
      usageMessage(tokens: 0, error: 'reached 100 model turns'),
    ];
    controller().onEvent(
      chatEvent('message.updated', {
        'info': {
          'id': 'a',
          'sessionID': chatLane.id,
          'role': 'assistant',
          'error': {
            'data': {'message': 'reached 100 model turns'},
          },
        },
      }),
    );
    await flush();
    expect(runner.calls, 1);
    expect(
      (await container.read(handoffRepositoryProvider.future))
          .limits['xingchi'],
      100,
    );
    expect(store.values, contains('provider_limits.v1'));
    expect(client.prompts.first['text'], contains('unfinished task'));
    controller().onEvent(
      chatEvent('session.error', {
        'error': {'message': 'reached 100 model turns'},
      }),
    );
    await flush();
    expect(runner.calls, 1);
  });
  test(
    'busy lane never transfers; session error is retried when idle',
    () async {
      client.statuses = {
        chatLane.id: const OpencodeSessionStatus(type: 'busy'),
      };
      controller().onEvent(
        chatEvent('session.error', {'error': 'context window exhausted'}),
      );
      await flush();
      expect(runner.calls, 0);
      expect(await controller().transfer(chatLane.id, manual: true), null);
      client.statuses = {};
      controller().onEvent(chatEvent('session.idle'));
      await flush();
      expect(runner.calls, 1);
      expect(client.aborts, 0);
    },
  );
  test('declared provider profile maxTurns applies; persisted learned limit also applies', () async {
    await container.read(providerRepositoryProvider.future);
    await container
        .read(providerRepositoryProvider.notifier)
        .save(
          const ProviderProfile(
            id: 'profile',
            name: 'Custom',
            providerKey: 'xingchi',
            npm: '@ai-sdk/openai-compatible',
            baseURL: 'https://example.test/v1',
            models: ['gpt-6.1-sol'],
            maxTurns: 100,
          ),
          secret: 'test-placeholder',
        );
    client.history = [usageMessage(tokens: 10, turns: 90)];
    expect(
      (await controller().inspect(chatLane.id)).trigger,
      HandoffTrigger.turns,
    );
    await container
        .read(handoffRepositoryProvider.notifier)
        .limit('xingchi', 200);
    expect((await controller().inspect(chatLane.id)).needed, false);
  });
  test('child and temporary sessions are excluded; disabled automation leaves normal sends', () async {
    lanes.emit(
      LaneState(lanes: {chatLane.id: chatLane}, childSessionIds: {chatLane.id}),
    );
    expect((await controller().inspect(chatLane.id)).needed, false);
    expect(await controller().transfer(chatLane.id, manual: true), null);
    lanes.emit(
      LaneState(
        lanes: {chatLane.id: chatLane.copyWith(title: 'handoff (tạm)-1')},
      ),
    );
    expect((await controller().inspect(chatLane.id)).needed, false);
    lanes.emit(LaneState(lanes: {chatLane.id: chatLane}));
    await container
        .read(handoffRepositoryProvider.notifier)
        .settings(const HandoffSettings(enabled: false));
    expect(await controller().beforeSend(chatLane.id, 'normal'), false);
    expect(runner.calls, 0);
  });
  test('simultaneous sends cannot duplicate transfer or silently consume second text', () async {
    runner.gate = Completer<String>();
    final first = controller().beforeSend(chatLane.id, 'first');
    await flush();
    expect(
      container
          .read(handoffControllerProvider('server'))[chatLane.id]
          ?.transferring,
      true,
    );
    await expectLater(
      controller().beforeSend(chatLane.id, 'second'),
      throwsStateError,
    );
    runner.gate!.complete('summary');
    expect(await first, true);
    expect(runner.calls, 1);
    expect(
      client.prompts.where((p) => p['sessionID'] == 'ses_created'),
      hasLength(1),
    );
  });
  test(
    'sends sharing an in-flight inspection retain the second request',
    () async {
      final history = Completer<List<ChatMessage>>();
      client.historyGate = history;
      runner.gate = Completer<String>();
      final first = controller().beforeSend(chatLane.id, 'first');
      final second = controller()
          .beforeSend(chatLane.id, 'second')
          .then<Object>((value) => value, onError: (Object error) => error);
      history.complete(client.history);
      await flush();
      runner.gate!.complete('summary');
      expect(await first, true);
      expect(await second, isA<StateError>());
      expect(runner.calls, 1);
      final prompt = client.prompts.first['text'] as String;
      expect(prompt, contains('### Yêu cầu đang dở\nfirst'));
      expect(prompt, isNot(contains('second')));
    },
  );
  test('restart recovers an interrupted handoff once with its original request and message ID', () async {
    client.failPrompt = true;
    await expectLater(
      controller().beforeSend(chatLane.id, 'keep this pending request'),
      throwsStateError,
    );
    final retained = (await container.read(handoffRepositoryProvider.future))
        .outgoing('server', chatLane.id)!;
    expect(retained.accepted, false);
    expect(runner.calls, 1);
    expect(client.prompts, hasLength(1));
    container.dispose();

    client.failPrompt = false;
    client.promptGate = Completer<void>();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
        handoffServiceProvider.overrideWithValue(
          HandoffService(runner: runner),
        ),
      ],
    );
    addTearDown(container.dispose);
    final completions = <String?>[];
    final subscription = container
        .read(lanesControllerProvider('server').notifier)
        .transitions
        .listen((transition) => completions.add(transition.event.sessionID));
    addTearDown(subscription.cancel);
    final first = controller().recoverPending();
    final duplicate = controller().recoverPending();
    await flush();
    expect(
      container
          .read(handoffControllerProvider('server'))[chatLane.id]
          ?.transferring,
      true,
    );
    expect(client.prompts, hasLength(2));
    expect(client.prompts.last['messageID'], retained.messageId);
    expect(client.prompts.last['text'], contains('keep this pending request'));
    client.promptGate!.complete();
    await Future.wait([first, duplicate]);
    await controller().recoverPending();
    expect(runner.calls, 1);
    expect(client.prompts, hasLength(2));
    expect(completions, [retained.newId]);
    expect(
      (await container.read(handoffRepositoryProvider.future))
          .outgoing('server', chatLane.id)
          ?.accepted,
      true,
    );
    expect(
      container
          .read(handoffControllerProvider('server'))[chatLane.id]
          ?.link
          ?.newId,
      retained.newId,
    );
  });
}
