import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/pending_reply_store.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/pending_reply_controller.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _Handoff extends HandoffController {
  _Handoff() : super('server');
  @override
  Map<String, LaneHandoffState> build() => {};
}

/// Answers cards with a scripted sequence of failures before succeeding.
class _ReplyClient extends FakeChatClient {
  final failures = <Object>[];
  int attempts = 0;

  Future<void> _maybeFail() async {
    attempts++;
    if (failures.isNotEmpty) throw failures.removeAt(0);
  }

  @override
  Future<void> replyQuestion(
    String requestId,
    List<List<String>> answers, {
    required String directory,
  }) async {
    replies.add({'id': requestId, 'answers': answers});
    await _maybeFail();
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    replies.add({'id': requestId, 'reply': reply.name});
    await _maybeFail();
  }
}

Future<void> _flush([int times = 10]) async {
  for (var i = 0; i < times; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  late _ReplyClient client;
  late FakeLanesController lanes;
  late FakeSecureStore store;
  late ProviderContainer container;

  ProviderContainer build() => ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(store),
      pendingReplyBaseDelayProvider.overrideWithValue(
        const Duration(milliseconds: 1),
      ),
      laneClientProvider('server').overrideWithValue(client),
      lanesControllerProvider('server').overrideWith(() => lanes),
      handoffControllerProvider('server').overrideWith(_Handoff.new),
    ],
  );

  ChatController chat() =>
      container.read(chatControllerProvider(chatKey).notifier);
  PendingReplyController pendingReplyController() =>
      container.read(pendingReplyControllerProvider(chatKey).notifier);
  PendingReplyState pending() =>
      container.read(pendingReplyControllerProvider(chatKey));

  Future<void> open() async {
    container.listen(chatControllerProvider(chatKey), (_, _) {});
    await _flush();
  }

  setUp(() {
    store = FakeSecureStore();
    client = _ReplyClient();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = build();
    addTearDown(() => container.dispose());
  });

  test(
    'REPRO fixed: answering is not blocked while busy with background work',
    () async {
      await open();
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'busy'},
        }),
      );
      // A stream gap while subagents run leaves the chat "synchronizing".
      lanes.emitEvent(
        chatEvent('backend.disconnected', {'backend': 'opencode'}),
      );
      final blocked = container.read(chatControllerProvider(chatKey));
      expect(blocked.busy, isTrue);
      expect(blocked.canReply, isFalse);

      await chat().replyQuestion(chatQuestion(), [
        ['A'],
      ]);
      expect(client.replies.single['answers'], [
        ['A'],
      ]);
      expect(pending().items, isEmpty);
    },
  );

  test('a temporary failure stores the reply on the card and retries until it lands', () async {
    await open();
    client.failures.addAll([
      OpencodeHttpException(503, 'POST', '/question/que_1/reply'),
      OpencodeHttpException(409, 'POST', '/question/que_1/reply'),
      TimeoutException('slow'),
    ]);
    final done = pendingReplyController().settled.first;
    await chat().replyQuestion(chatQuestion(), [
      ['B'],
    ]);
    expect(pending().items['que_1']?.waiting, isTrue);
    expect(pending().items['que_1']?.label, 'B');
    expect(
      container.read(chatControllerProvider(chatKey)).replying,
      isEmpty,
      reason: 'the pending state is shown from the queue, not as an error',
    );
    final outcome = await done.timeout(const Duration(seconds: 5));
    expect(outcome.kind, ReplyOutcomeKind.sent);
    expect(client.attempts, 4);
    expect(pending().items, isEmpty);
    expect(
      await PendingReplyStore(store).read(chatKey.serverId, chatKey.sessionId),
      isEmpty,
    );
  });

  test('a closed card (404) reports it and stops retrying', () async {
    await open();
    client.failures.add(OpencodeHttpException(404, 'POST', '/question/x'));
    await chat().replyQuestion(chatQuestion(), [
      ['A'],
    ]);
    await _flush();
    expect(
      container.read(chatControllerProvider(chatKey)).requestNotice,
      'Thẻ câu hỏi đã đóng hoặc hết hạn nên không gửi được câu trả lời.',
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(client.attempts, 1, reason: 'a closed card is not retried');
    expect(pending().items, isEmpty);
    expect(container.read(chatControllerProvider(chatKey)).replying, isEmpty);
  });

  test('a definite refusal is reported and not retried', () async {
    await open();
    client.failures.add(OpencodeHttpException(400, 'POST', '/question/x'));
    final outcome = await pendingReplyController().submit(
      PendingReply.answer('que_1', [
        ['A'],
      ]),
    );
    expect(outcome.kind, ReplyOutcomeKind.rejected);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(client.attempts, 1);
    expect(pending().items, isEmpty);
  });

  test('a pending reply survives an app restart and is delivered', () async {
    await open();
    // Offline: nothing can be delivered, so the reply waits in storage.
    client.failures.addAll(List.generate(2, (_) => const SocketException('x')));
    await chat().replyPermission(chatPermission(), PermissionReply.once);
    expect(pending().items['per_1']?.kind, PendingReplyKind.permission);
    container.dispose();
    expect(
      (await PendingReplyStore(
        store,
      ).read(chatKey.serverId, chatKey.sessionId)).single.requestId,
      'per_1',
    );

    client.failures.clear();
    final repliesBefore = client.replies.length;
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = build();
    addTearDown(() => container.dispose());
    final done = pendingReplyController().settled.first;
    await open();
    expect(
      (await done.timeout(const Duration(seconds: 5))).kind,
      ReplyOutcomeKind.sent,
    );
    expect(client.replies.length, greaterThan(repliesBefore));
    expect(client.replies.last, {'id': 'per_1', 'reply': 'once'});
    expect(pending().items, isEmpty);
  });

  test('answering twice sends once', () async {
    client.questionList = [chatQuestion()];
    await open();
    final gate = Completer<void>();
    client.replyGate = gate;
    final first = chat().replyQuestion(chatQuestion(), [
      ['A'],
    ]);
    await _flush();
    // Second tap while the first is in flight.
    await chat().replyQuestion(chatQuestion(), [
      ['B'],
    ]);
    gate.complete();
    await first;
    // And again after it was delivered.
    await chat().replyQuestion(chatQuestion(), [
      ['C'],
    ]);
    await _flush();
    expect(client.replies, hasLength(1));
    expect(client.replies.single['answers'], [
      ['A'],
    ]);
  });

  test(
    'automatic retries are bounded; the user can retry a stalled reply',
    () async {
      await open();
      client.failures.addAll(
        List.generate(
          PendingReplyController.maxAttempts,
          (_) => OpencodeHttpException(503, 'POST', '/question/x'),
        ),
      );
      await chat().replyQuestion(chatQuestion(), [
        ['A'],
      ]);
      await _until(() => pending().items['que_1']?.stalled == true);
      expect(pending().items['que_1']?.stalled, isTrue);
      expect(client.attempts, PendingReplyController.maxAttempts);
      final stalledAt = client.attempts;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(client.attempts, stalledAt, reason: 'no more automatic attempts');

      final outcome = await pendingReplyController().retry('que_1');
      expect(outcome?.kind, ReplyOutcomeKind.sent);
      expect(pending().items, isEmpty);
    },
  );

  test(
    'a rejected permission reply from the bridge counts 409 as temporary',
    () {
      expect(
        replyErrorIsRefusal(
          const RcBridgeException('session_busy', 'busy', status: 409),
        ),
        isFalse,
      );
      expect(
        replyErrorIsRefusal(const RcBridgeException('bad', 'bad', status: 400)),
        isTrue,
      );
      expect(
        replyErrorIsRefusal(
          const RcBridgeException('gone', 'gone', status: 404),
        ),
        isTrue,
      );
      expect(replyErrorIsRefusal(TimeoutException('t')), isFalse);
      expect(
        replyErrorIsRefusal(OpencodeHttpException(500, 'POST', '/x')),
        isFalse,
      );
    },
  );
}
