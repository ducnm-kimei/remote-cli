import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'history_fixture.dart';

Future<void> _flush() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late HistoryClient client;
  late FakeLanesController lanes;
  late ProviderContainer container;
  late ProviderSubscription<ChatState> subscription;
  late List<Map<String, Object?>> diagnostics;
  ChatState state() => container.read(chatControllerProvider(chatKey));
  ChatController controller() =>
      container.read(chatControllerProvider(chatKey).notifier);

  setUp(() {
    client = HistoryClient();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    diagnostics = [];
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
        opencodeDiagnosticsProvider.overrideWithValue(
          (event) => diagnostics.add(event.toJson()),
        ),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> start() async {
    subscription = container.listen(chatControllerProvider(chatKey), (_, _) {});
    await _flush();
  }

  for (final endpoint in ['permission', 'question', 'status', 'todo']) {
    test(
      '$endpoint failure retains its state and commits valid messages',
      () async {
        client.history = [textMessage('msg_a', 'Trước')];
        client.permissionList = [chatPermission()];
        client.questionList = [chatQuestion()];
        client.statuses = {
          chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
        };
        client.todoLists[chatKey.sessionId] = const [
          OpencodeTodo(content: 'Việc', status: TodoStatus.inProgress),
        ];
        await start();
        final old = state();
        client.counts.clear();
        final path = switch (endpoint) {
          'status' => '/session/status',
          'todo' => '/session/${chatKey.sessionId}/todo',
          _ => '/$endpoint',
        };
        client.failures[endpoint] = [OpencodeHttpException(404, 'GET', path)];
        client.history = [textMessage('msg_a', 'Sau')];
        client.permissionList = [];
        client.questionList = [];
        client.statuses = {};
        client.todoLists.clear();
        await controller().refresh().timeout(const Duration(seconds: 3));
        expect(state().messages.single.text, 'Sau');
        expect(state().error, contains('GET $path: HTTP 404'));
        expect(client.counts[endpoint], 1);
        switch (endpoint) {
          case 'permission':
            expect(
              state().requests.whereType<PermissionRequest>().single.id,
              'per_1',
            );
          case 'question':
            expect(
              state().requests.whereType<QuestionRequest>().single.id,
              'que_1',
            );
          case 'status':
            expect(state().status, old.status);
          case 'todo':
            expect(state().todos, old.todos);
        }
        await controller().reload().timeout(const Duration(seconds: 3));
        expect(state().error, isNull);
        expect(state().loading, isFalse);
      },
      timeout: const Timeout(Duration(seconds: 8)),
    );
  }

  test('messages render before a slow auxiliary endpoint finishes', () async {
    await start();
    final gate = Completer<void>();
    client.gates['permission'] = gate;
    client.history = [textMessage('msg_a', 'Lịch sử hợp lệ')];
    final refresh = controller().refresh();
    await _flush();
    expect(state().loading, isFalse);
    expect(state().messages.single.text, 'Lịch sử hợp lệ');
    lanes.emitEvent(chatEvent('permission.asked', {'id': 'per_new'}));
    gate.complete();
    await refresh.timeout(const Duration(seconds: 3));
    expect(state().requests.single.id, 'per_new');
  });

  test('failed messages preserve history and live SSE; bounded retries and manual recovery', () async {
    client.history = [textMessage('msg_a', 'po')];
    await start();
    client.counts.clear();
    client.failures['message'] = [
      TimeoutException('private-response-marker'),
      const SocketException('private-response-marker'),
      OpencodeHttpException(503, 'GET', '/session/ses_chat/message'),
    ];
    final refresh = controller().refresh();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': 'ng',
      }),
    );
    await refresh.timeout(const Duration(seconds: 3));
    expect(client.counts['message'], 3);
    expect(state().messages.single.text, 'pong');
    expect(
      state().error,
      contains('GET /session/ses_chat/message: HTTP 503 (3 lần)'),
    );
    expect(state().loading, isFalse);
    expect(jsonEncode(diagnostics), isNot(contains('private-response-marker')));
    client.history = [textMessage('msg_a', 'pong!')];
    await controller().reload().timeout(const Duration(seconds: 3));
    expect(state().messages.single.text, 'pong!');
    expect(state().error, isNull);
  }, timeout: const Timeout(Duration(seconds: 8)));

  test('transport retries can recover without user interaction', () async {
    await start();
    client.counts.clear();
    client.failures['message'] = [
      TimeoutException(''),
      OpencodeHttpException(502, 'GET', '/session/ses_chat/message'),
    ];
    client.history = [textMessage('msg_a', 'Phục hồi')];
    await controller().refresh().timeout(const Duration(seconds: 3));
    expect(client.counts['message'], 3);
    expect(state().messages.single.text, 'Phục hồi');
    expect(state().error, isNull);
  }, timeout: const Timeout(Duration(seconds: 8)));

  for (final status in [400, 401, 403, 404]) {
    test(
      'message HTTP $status is actionable and never retried automatically',
      () async {
        client.history = [textMessage('msg_a', 'Giữ lại')];
        await start();
        client.counts.clear();
        client.failures['message'] = [
          OpencodeHttpException(status, 'GET', '/session/ses_chat/message'),
        ];
        await controller().refresh().timeout(const Duration(seconds: 3));
        expect(client.counts['message'], 1);
        expect(state().messages.single.text, 'Giữ lại');
        expect(state().error, contains('HTTP $status'));
      },
    );
  }

  test(
    'stalled reads time out after three attempts and retain the snapshot',
    () async {
      client.history = [textMessage('msg_a', 'Giữ lại')];
      await start();
      final gate = Completer<void>();
      client.gates['message'] = gate;
      client.counts.clear();
      await controller().refresh().timeout(const Duration(seconds: 3));
      expect(client.counts['message'], 3);
      expect(state().error, contains('hết thời gian chờ (3 lần)'));
      expect(state().messages.single.text, 'Giữ lại');
      gate.complete();
    },
    timeout: const Timeout(Duration(seconds: 8)),
  );

  test('overlapping pages, confirmed sends, refresh, reconnect and reopen retain ordered pairs', () async {
    final history = longHistory();
    overlappingPages(client, history);
    await start();
    expect(state().messages, hasLength(100));
    expect(state().olderCursor, 'opaque+one/==');
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    expect(state().messages, hasLength(195));
    expect(state().olderCursor, 'opaque=two');
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    expect(
      state().messages.map((m) => m.info.id),
      history.map((m) => m.info.id),
    );
    expect(state().hasOlderMessages, isFalse);
    expect(state().messages.map((m) => m.info.id).toSet(), hasLength(235));
    expect(
      state().messages.every((m) => m.delivery == MessageDelivery.confirmed),
      isTrue,
    );
    expect(client.calls.map((call) => call.before), [
      null,
      'opaque+one/==',
      'opaque=two',
    ]);
    expect(
      client.calls.every(
        (call) =>
            call.sessionId == chatKey.sessionId && call.directory == '/project',
      ),
      isTrue,
    );

    // An SSE-confirmed message outside the newest page must survive, and a
    // delta to an older page must be applied exactly once during refresh.
    final gate = Completer<MessagePage>();
    client.page = (_, _) => gate.future;
    final refresh = controller().refresh();
    lanes.emitEvent(
      chatEvent('message.updated', {
        'info': {
          'id': 'msg_live',
          'sessionID': chatKey.sessionId,
          'role': 'user',
          'time': {'created': 1000},
        },
      }),
    );
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': history[10].info.id,
        'partID': history[10].parts.single.id,
        'field': 'text',
        'delta': '!',
      }),
    );
    gate.complete(
      MessagePage(messages: history.sublist(135), nextCursor: 'opaque+one/=='),
    );
    await refresh.timeout(const Duration(seconds: 3));
    expect(state().messages, hasLength(236));
    expect(state().messages[10].text, '${history[10].text}!');
    expect(state().messages.last.info.id, 'msg_live');
    expect(state().hasOlderMessages, isFalse);
    overlappingPages(client, history);
    lanes.emitEvent(chatEvent('reconnecting'));
    lanes.emitEvent(chatEvent('reconnected'));
    await _flush();
    expect(state().messages, hasLength(236));
    expect(state().messages[10].text, '${history[10].text}!');

    subscription.close();
    await container.pump();
    await start();
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    expect(
      state().messages.map((m) => m.info.id),
      history.map((m) => m.info.id),
    );
    expect(
      state().messages.map((m) => m.info.role),
      history.map((m) => m.info.role),
    );
    final logged = jsonEncode(diagnostics);
    expect(logged, contains('message.confirmed'));
    expect(logged, contains('msg_live'));
    expect(logged, isNot(contains('nội dung')));
  }, timeout: const Timeout(Duration(seconds: 8)));

  test('older-page SSE replay does not duplicate deltas or resurrect removed messages', () async {
    final history = longHistory();
    overlappingPages(client, history);
    await start();
    final gate = Completer<MessagePage>();
    client.page = (_, _) => gate.future;
    final loading = controller().loadOlder();
    await _flush();
    final removed = history[50];
    lanes.emitEvent(
      chatEvent('message.removed', {'messageID': removed.info.id}),
    );
    final changing = history[150];
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': changing.info.id,
        'partID': changing.parts.single.id,
        'field': 'text',
        'delta': '!',
      }),
    );
    gate.complete(
      MessagePage(messages: history.sublist(40, 140), nextCursor: 'opaque=two'),
    );
    await loading.timeout(const Duration(seconds: 3));
    expect(state().messages.any((m) => m.info.id == removed.info.id), isFalse);
    expect(
      state().messages.singleWhere((m) => m.info.id == changing.info.id).text,
      '${changing.text}!',
    );
    expect(
      state().messages.map((m) => m.info.id).toSet().length,
      state().messages.length,
    );
  });

  test('reconnect fills a gap longer than 100 even after receiving a newer live message', () async {
    final history = longHistory(435);
    client.page = (_, _) async =>
        MessagePage(messages: history.sublist(0, 100));
    await start();
    lanes.emitEvent(chatEvent('reconnecting'));
    lanes.emitEvent(
      chatEvent('message.updated', {
        'info': {
          'id': history.last.info.id,
          'sessionID': chatKey.sessionId,
          'role': 'user',
          'time': {'created': 1000},
        },
      }),
    );
    client.page = (_, before) async => switch (before) {
      null => MessagePage(
        messages: history.sublist(335),
        nextCursor: 'new-gap',
      ),
      'new-gap' => MessagePage(
        messages: history.sublist(235, 335),
        nextCursor: 'middle-gap',
      ),
      'middle-gap' => MessagePage(
        messages: history.sublist(135, 235),
        nextCursor: 'old-gap',
      ),
      'old-gap' => MessagePage(
        messages: history.sublist(35, 135),
        nextCursor: 'end-gap',
      ),
      'end-gap' => MessagePage(messages: history.sublist(0, 40)),
      _ => throw StateError('Unexpected cursor'),
    };
    lanes.emitEvent(chatEvent('reconnected'));
    await _flush();
    expect(state().olderCursor, 'new-gap');
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    await controller().loadOlder().timeout(const Duration(seconds: 3));
    expect(
      state().messages.map((m) => m.info.id),
      history.map((m) => m.info.id),
    );
    expect(state().hasOlderMessages, isFalse);
  });

  test('directory changes discard stale responses and another server/session cannot update this chat', () async {
    final gate = Completer<MessagePage>();
    client.page = (_, _) => gate.future;
    await start();
    client.page = (_, _) async =>
        MessagePage(messages: [textMessage('msg_current', 'Đúng thư mục')]);
    lanes.emit(
      LaneState(
        lanes: {chatLane.id: chatLane.copyWith(directory: '/project/other')},
      ),
    );
    await _flush();
    expect(state().messages.single.info.id, 'msg_current');
    expect(client.calls.last.directory, '/project/other');
    gate.complete(MessagePage(messages: [textMessage('msg_stale', 'Cũ')]));
    await _flush();
    expect(state().messages.single.info.id, 'msg_current');
    lanes.emitEvent(
      chatEvent('message.updated', {
        'sessionID': 'ses_other',
        'info': {'id': 'msg_wrong', 'sessionID': 'ses_other', 'role': 'user'},
      }),
    );
    expect(state().messages.single.info.id, 'msg_current');
    final otherLanes = FakeLanesController(
      'other-server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    final otherContainer = ProviderContainer(
      overrides: [
        laneClientProvider('other-server').overrideWithValue(HistoryClient()),
        lanesControllerProvider('other-server').overrideWith(() => otherLanes),
      ],
    );
    addTearDown(otherContainer.dispose);
    otherContainer.listen(
      chatControllerProvider((
        serverId: 'other-server',
        sessionId: chatKey.sessionId,
      )),
      (_, _) {},
    );
    await _flush();
    otherLanes.emitEvent(
      chatEvent('message.updated', {
        'info': {
          'id': 'msg_other_server',
          'sessionID': chatKey.sessionId,
          'role': 'user',
        },
      }),
    );
    expect(state().messages.single.info.id, 'msg_current');
    expect(
      otherContainer
          .read(
            chatControllerProvider((
              serverId: 'other-server',
              sessionId: chatKey.sessionId,
            )),
          )
          .messages
          .single
          .info
          .id,
      'msg_other_server',
    );
  });

  test(
    'an ignored legacy limit terminates without removing messages',
    () async {
      final history = longHistory(100);
      client.page = (limit, _) async =>
          MessagePage(messages: history, limit: limit);
      await start();
      expect(state().hasOlderMessages, isTrue);
      await controller().loadOlder().timeout(const Duration(seconds: 3));
      expect(state().messages, hasLength(100));
      expect(state().hasOlderMessages, isFalse);
      expect(client.calls, hasLength(2));
    },
  );

  test(
    'legacy limit windows overlap safely and cyclic cursors terminate',
    () async {
      final history = longHistory(205);
      client.page = (limit, _) async => MessagePage(
        messages: history.sublist(
          history.length > limit! ? history.length - limit : 0,
        ),
        limit: limit,
      );
      await start();
      await controller().loadOlder().timeout(const Duration(seconds: 3));
      await controller().loadOlder().timeout(const Duration(seconds: 3));
      expect(state().messages, hasLength(205));
      expect(state().hasOlderMessages, isFalse);
      expect(client.calls.map((call) => call.limit), [100, 200, 300]);
      client.page = (_, _) async =>
          MessagePage(messages: history.sublist(105), nextCursor: 'loop');
      // Reset the controller as when opening the chat again.
      subscription.close();
      await container.pump();
      await start();
      await controller().loadOlder().timeout(const Duration(seconds: 3));
      expect(state().hasOlderMessages, isFalse);
      final count = client.calls.length;
      await controller().loadOlder().timeout(const Duration(seconds: 3));
      expect(client.calls.length, count);
    },
  );

  test(
    'sending before options load waits for the configured first-prompt model',
    () async {
      final gate = Completer<ChatOptions>();
      client.optionsGate = gate;
      await start();
      final sending = controller().send('Câu hỏi đầu tiên');
      await _flush();
      expect(client.prompts, isEmpty);
      gate.complete(client.options);
      expect(await sending.timeout(const Duration(seconds: 3)), isTrue);
      expect(client.prompts.single['model'], chatModel.toJson());
      expect(jsonEncode(diagnostics), isNot(contains('Câu hỏi đầu tiên')));
    },
  );

  test('provider unauthorized arrives after prompt acceptance and is safely distinguished from app HTTP', () async {
    await start();
    expect(
      await controller().send('Câu hỏi').timeout(const Duration(seconds: 3)),
      isTrue,
    );
    lanes.emitEvent(
      chatEvent('session.error', {
        'error': {
          'name': 'APIError',
          'data': {
            'statusCode': 401,
            'message': 'unauthorized private-response-marker',
            'responseBody': 'private-response-marker',
          },
        },
      }),
    );
    expect(state().sessionError, contains('HTTP 401'));
    expect(state().sessionError, isNot(contains('private-response-marker')));
    expect(
      diagnostics.any((event) => event['event'] == 'prompt.accepted'),
      isTrue,
    );
    final event = diagnostics.singleWhere(
      (event) => event['event'] == 'model.unauthorized',
    );
    expect(event['statusCode'], 401);
    expect(event['providerId'], chatModel.providerId);
    expect(jsonEncode(diagnostics), isNot(contains('private-response-marker')));
  });
}
