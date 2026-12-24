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
import 'package:remote_cli/features/chat/session_automation.dart';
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
    await container
        .read(sessionAutomationProvider(chatKey).notifier)
        .settled('per_new');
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

  test(
    'reconnecting clears a stale read error before the new client loads',
    () async {
      client.history = [textMessage('msg_a', 'Giữ lại')];
      await start();
      client.failures['message'] = List.generate(
        3,
        (_) => const HttpException('tunnel closed'),
      );
      await controller().refresh().timeout(const Duration(seconds: 3));
      expect(state().error, contains('mất kết nối HTTP (3 lần)'));
      expect(state().messages.single.text, 'Giữ lại');

      lanes.emitEvent(chatEvent('reconnecting'));
      await _flush();
      expect(state().connected, isFalse);
      expect(state().error, isNull);
      expect(state().messages.single.text, 'Giữ lại');

      client.history = [
        textMessage('msg_a', 'Giữ lại'),
        textMessage('msg_b', 'Mới', created: 2),
      ];
      lanes.emitEvent(chatEvent('reconnected'));
      await _flush();
      await _flush();
      expect(state().connected, isTrue);
      expect(state().error, isNull);
      expect(
        state().messages.map((message) => message.info.id),
        contains('msg_b'),
      );
    },
    timeout: const Timeout(Duration(seconds: 8)),
  );

  test(
    'a read failure during reconnect is deferred instead of shown',
    () async {
      client.history = [textMessage('msg_a', 'Giữ lại')];
      await start();
      lanes.emit(lanes.state.copyWith(reconnecting: true));
      client.failures['message'] = List.generate(
        3,
        (_) => const HttpException('tunnel closed'),
      );
      await controller().refresh().timeout(const Duration(seconds: 3));
      expect(state().error, isNull);
      expect(state().messages.single.text, 'Giữ lại');
      expect(state().loading, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 8)),
  );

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

  for (final olderReadyFirst in [true, false]) {
    test(
      'queued refresh owns its buffer before two waiting older calls (olderReadyFirst=$olderReadyFirst)',
      () async {
        final history = longHistory();
        overlappingPages(client, history);
        await start();
        final a = Completer<MessagePage>();
        final b = Completer<MessagePage>();
        final older = Completer<MessagePage>();
        final latest = MessagePage(
          messages: history.sublist(135),
          nextCursor: 'opaque+one/==',
        );
        final oldPage = MessagePage(
          messages: history.sublist(40, 140),
          nextCursor: 'opaque=two',
        );
        addTearDown(() {
          for (final gate in [a, b, older]) {
            if (!gate.isCompleted) gate.complete(latest);
          }
        });
        var active = 0;
        var maxActive = 0;
        var requests = 0;
        client.calls.clear();
        client.page = (_, cursor) async {
          active++;
          if (active > maxActive) maxActive = active;
          final index = requests++;
          try {
            expect(cursor, index < 2 ? null : 'opaque+one/==');
            return await [a, b, older][index].future;
          } finally {
            active--;
          }
        };
        final refreshing = controller().refresh();
        final firstOlder = controller().loadOlder();
        final secondOlder = controller().loadOlder();
        expect(secondOlder, same(firstOlder));
        lanes.emitEvent(chatEvent('reconnected'));
        await _flush();
        expect(requests, 1);
        a.complete(latest);
        await refreshing.timeout(const Duration(seconds: 3));
        await _flush();
        expect(requests, 2, reason: 'Older must wait for queued refresh B.');
        expect(state().loadingOlder, isFalse);
        final live = textMessage('msg_live', 'po', created: 1000);
        lanes.emitEvent(
          chatEvent('message.updated', {
            'info': {
              'id': live.info.id,
              'sessionID': chatKey.sessionId,
              'role': 'assistant',
              'time': {'created': 1000},
            },
          }),
        );
        lanes.emitEvent(
          chatEvent('message.part.updated', {'part': live.parts.single.data}),
        );
        lanes.emitEvent(
          chatEvent('message.part.delta', {
            'messageID': live.info.id,
            'partID': live.parts.single.id,
            'field': 'text',
            'delta': 'ng',
          }),
        );
        if (olderReadyFirst) {
          // An older response prepared before B resolves must still be consumed
          // only after B releases its slot; there can be no reverse commit race.
          older.complete(oldPage);
          await _flush();
          expect(requests, 2);
        }
        b.complete(latest);
        await _flush();
        if (!olderReadyFirst) {
          expect(state().loadingOlder, isTrue);
          expect(requests, 3);
          lanes.emitEvent(
            chatEvent('message.part.delta', {
              'messageID': live.info.id,
              'partID': live.parts.single.id,
              'field': 'text',
              'delta': '!',
            }),
          );
          lanes.emitEvent(
            chatEvent('message.updated', {
              'info': {
                'id': 'msg_confirmed',
                'sessionID': chatKey.sessionId,
                'role': 'user',
                'time': {'created': 1001},
              },
            }),
          );
          older.complete(oldPage);
        }
        await Future.wait([firstOlder, secondOlder])
            .timeout(const Duration(seconds: 3));
        expect(requests, 3);
        expect(maxActive, 1);
        expect(state().loadingOlder, isFalse);
        expect(state().error, isNull);
        final liveMessage = state().messages.singleWhere(
          (message) => message.info.id == live.info.id,
        );
        expect(liveMessage.delivery, MessageDelivery.confirmed);
        expect(liveMessage.parts, hasLength(1));
        expect(liveMessage.text, olderReadyFirst ? 'pong' : 'pong!');
        if (!olderReadyFirst) {
          expect(state().messages.last.info.id, 'msg_confirmed');
          expect(state().messages.last.delivery, MessageDelivery.confirmed);
        }
        expect(
          state().messages.map((message) => message.info.id).toSet().length,
          state().messages.length,
        );
        expect(
          state().messages.map((message) => message.info.id),
          (state().messages.toList()..sort(compareChatMessages)).map(
            (message) => message.info.id,
          ),
        );
      },
      timeout: const Timeout(Duration(seconds: 8)),
    );
  }

  for (final existingMessage in [true, false]) {
    for (final snapshotText in ['pong', 'po']) {
      test(
        'unanchored delta repairs one message without duplication (existing=$existingMessage, snapshot=$snapshotText)',
        () async {
          if (existingMessage) {
            client.history = [textMessage('msg_a', '').copyWith(parts: [])];
          }
          await start();
          final gate = Completer<MessagePage>();
          final repair = Completer<ChatMessage>();
          final page = MessagePage(
            messages: [textMessage('msg_a', snapshotText)],
          );
          addTearDown(() {
            if (!gate.isCompleted) gate.complete(page);
            if (!repair.isCompleted) {
              repair.complete(textMessage('msg_a', 'pong'));
            }
          });
          client.page = (_, _) => gate.future;
          client.messageSnapshot = (_) => repair.future;
          final refreshing = controller().refresh();
          lanes.emitEvent(
            chatEvent('message.part.delta', {
              'messageID': 'msg_a',
              'partID': 'prt_msg_a',
              'field': 'text',
              'delta': 'ng',
            }),
          );
          gate.complete(page);
          await _flush();
          expect(state().messages.single.text, snapshotText);
          expect(client.messageCalls.single, (
            sessionId: chatKey.sessionId,
            messageId: 'msg_a',
            directory: '/project',
          ));
          lanes.emitEvent(
            chatEvent('message.updated', {
              'info': {
                'id': 'msg_a',
                'sessionID': chatKey.sessionId,
                'role': 'assistant',
              },
            }),
          );
          lanes.emitEvent(
            chatEvent('message.part.delta', {
              'messageID': 'msg_a',
              'partID': 'prt_msg_a',
              'field': 'text',
              'delta': '!',
            }),
          );
          repair.complete(textMessage('msg_a', 'pong!'));
          await refreshing.timeout(const Duration(seconds: 3));
          expect(state().messages.single.text, 'pong!');
          expect(state().messages.single.parts, hasLength(1));
          expect(state().messages.single.delivery, MessageDelivery.confirmed);
          expect(state().error, isNull);
          expect(client.messageCalls, hasLength(2));
          expect(jsonEncode(diagnostics), isNot(contains('pong')));
        },
        timeout: const Timeout(Duration(seconds: 8)),
      );
    }
  }

  test('repair response missing an in-flight suffix is followed by one authoritative confirmation', () async {
    await start();
    final gate = Completer<MessagePage>();
    final repair = Completer<ChatMessage>();
    client.page = (_, _) => gate.future;
    client.messageSnapshot = (_) => client.messageCalls.length == 1
        ? repair.future
        : Future.value(textMessage('msg_a', 'pong!'));
    final refreshing = controller().refresh();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': 'ng',
      }),
    );
    gate.complete(MessagePage(messages: [textMessage('msg_a', 'po')]));
    await _flush();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': '!',
      }),
    );
    repair.complete(textMessage('msg_a', 'pong'));
    await refreshing.timeout(const Duration(seconds: 3));
    expect(state().messages.single.text, 'pong!');
    expect(state().messages.single.parts, hasLength(1));
    expect(state().error, isNull);
    expect(client.messageCalls, hasLength(2));
  }, timeout: const Timeout(Duration(seconds: 8)));

  test('an unanchored suffix already present before refresh is repaired from the server', () async {
    await start();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': 'n',
      }),
    );
    final gate = Completer<MessagePage>();
    client.page = (_, _) => gate.future;
    client.messageSnapshot = (_) async => textMessage('msg_a', 'pong');
    final refreshing = controller().refresh();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': 'g',
      }),
    );
    gate.complete(MessagePage(messages: [textMessage('msg_a', 'pong')]));
    await refreshing.timeout(const Duration(seconds: 3));
    expect(state().messages.single.text, 'pong');
    expect(client.messageCalls, hasLength(1));
  });

  test('failed repair retries finitely, reports the endpoint and recovers on reload', () async {
    await start();
    final gate = Completer<MessagePage>();
    final repair = Completer<ChatMessage>();
    addTearDown(() {
      if (!repair.isCompleted) repair.complete(textMessage('msg_a', 'pong'));
    });
    client.page = (_, _) => gate.future;
    client.messageSnapshot = (_) => repair.future;
    final refreshing = controller().refresh();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': 'ng',
      }),
    );
    final page = MessagePage(messages: [textMessage('msg_a', 'po')]);
    gate.complete(page);
    await refreshing.timeout(const Duration(seconds: 3));
    expect(client.messageCalls, hasLength(3));
    expect(state().messages.single.text, 'po');
    expect(
      state().error,
      contains('GET /session/{id}/message/msg_a: hết thời gian chờ (3 lần)'),
    );
    repair.complete(textMessage('msg_a', 'pong'));
    client.page = (_, _) async => page;
    await controller().reload().timeout(const Duration(seconds: 3));
    expect(state().messages.single.text, 'pong');
    expect(state().messages.single.parts, hasLength(1));
    expect(state().error, isNull);
    expect(client.messageCalls, hasLength(4));
  }, timeout: const Timeout(Duration(seconds: 8)));

  test('continuous deltas during repair stop after two confirmations and recover on reload', () async {
    await start();
    final gate = Completer<MessagePage>();
    final page = MessagePage(messages: [textMessage('msg_a', 'po')]);
    client.page = (_, _) => gate.future;
    var confirmations = 0;
    client.messageSnapshot = (_) async {
      confirmations++;
      lanes.emitEvent(
        chatEvent('message.part.delta', {
          'messageID': 'msg_a',
          'partID': 'prt_msg_a',
          'field': 'text',
          'delta': '!',
        }),
      );
      return textMessage('msg_a', 'pong${'!' * confirmations}');
    };
    final refreshing = controller().refresh();
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_a',
        'partID': 'prt_msg_a',
        'field': 'text',
        'delta': 'ng',
      }),
    );
    gate.complete(page);
    await refreshing.timeout(const Duration(seconds: 3));
    expect(confirmations, 2);
    expect(state().messages.single.text, 'pong!!');
    expect(
      state().error,
      contains('tin nhắn đang thay đổi, cần đồng bộ lại (2 lần)'),
    );
    client.page = (_, _) async =>
        MessagePage(messages: [textMessage('msg_a', 'pong!!')]);
    client.messageSnapshot = (_) async => textMessage('msg_a', 'pong!!');
    await controller().reload().timeout(const Duration(seconds: 3));
    expect(state().messages.single.text, 'pong!!');
    expect(state().error, isNull);
    expect(client.messageCalls, hasLength(3));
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
    expect(state().olderCursor, 'end-gap');
    expect(
      state().messages.map((m) => m.info.id),
      history.map((m) => m.info.id),
    );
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
      for (var page = 0; page < 10 && state().hasOlderMessages; page++) {
        await controller().loadOlder().timeout(const Duration(seconds: 3));
      }
      expect(state().messages, hasLength(205));
      expect(state().hasOlderMessages, isFalse);
      expect(client.calls.map((call) => call.limit), [
        for (var limit = 20; limit <= 220; limit += 20) limit,
      ]);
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

  test('reconnect reads 20 messages and preserves the explicitly expanded legacy window', () async {
    final history = longHistory(205);
    client.page = (limit, _) async => MessagePage(
      messages: history.sublist(
        (history.length - limit!).clamp(0, history.length),
      ),
      limit: limit,
    );
    await start();
    await controller().loadOlder();
    expect(client.calls.map((call) => call.limit), [20, 40]);
    for (var reconnect = 0; reconnect < 3; reconnect++) {
      lanes.emitEvent(chatEvent('reconnecting'));
      lanes.emitEvent(chatEvent('reconnected'));
      await _flush();
      expect(client.calls.last.limit, 20);
    }
    await controller().loadOlder();
    expect(client.calls.last.limit, 60);
    expect(state().messages, hasLength(60));
    expect(state().hasOlderMessages, isTrue);
  });

  for (final location in ['root', 'data']) {
    for (final status in [401, 403]) {
      test(
        'provider unauthorized retains $location HTTP $status after prompt acceptance',
        () async {
          await start();
          expect(
            await controller()
                .send('Câu hỏi')
                .timeout(const Duration(seconds: 3)),
            isTrue,
          );
          final details = {
            'statusCode': status,
            'message': 'unauthorized private-response-marker',
            'responseBody': 'private-response-marker',
            'headers': {'Authorization': 'private-response-marker'},
          };
          lanes.emitEvent(
            chatEvent('session.error', {
              'error': {
                'name': 'APIError',
                if (location == 'root') ...details else 'data': details,
              },
            }),
          );
          expect(state().sessionError, contains('HTTP $status'));
          expect(
            state().sessionError,
            isNot(contains('private-response-marker')),
          );
          final event = diagnostics.singleWhere(
            (event) => event['event'] == 'model.unauthorized',
          );
          expect(event, {
            'event': 'model.unauthorized',
            'serverId': chatKey.serverId,
            'sessionId': chatKey.sessionId,
            'directory': '/project',
            'endpoint': 'SSE session.error',
            'kind': 'model',
            'attempts': 1,
            'statusCode': status,
            'providerId': chatModel.providerId,
            'modelId': chatModel.modelId,
          });
          expect(
            diagnostics.any((event) => event['event'] == 'prompt.accepted'),
            isTrue,
          );
          expect(
            jsonEncode(diagnostics),
            isNot(contains('private-response-marker')),
          );
        },
      );
    }
  }

  for (final error in <Object>[
    'unauthorized private-response-marker',
    {'message': 'unauthorized private-response-marker'},
    {
      'data': {'message': 'unauthorized private-response-marker'},
    },
  ]) {
    test(
      'provider unauthorized without a status does not invent an HTTP code (${error.runtimeType})',
      () async {
        await start();
        lanes.emitEvent(chatEvent('session.error', {'error': error}));
        expect(state().sessionError, contains('Model bị từ chối xác thực'));
        expect(state().sessionError, isNot(contains('HTTP')));
        expect(
          state().sessionError,
          isNot(contains('private-response-marker')),
        );
        final event = diagnostics.singleWhere(
          (event) => event['event'] == 'model.unauthorized',
        );
        expect(event.containsKey('statusCode'), isFalse);
        expect(
          jsonEncode(diagnostics),
          isNot(contains('private-response-marker')),
        );
      },
    );
  }

  for (final status in [401, 403]) {
    test(
      'app HTTP $status keeps the HTTP stage separate from model unauthorized',
      () async {
        await start();
        client.failures['prompt'] = [
          OpencodeHttpException(
            status,
            'POST',
            '/session/ses_chat/prompt_async',
          ),
        ];
        expect(
          await controller()
              .send('Câu hỏi')
              .timeout(const Duration(seconds: 3)),
          isFalse,
        );
        final event = diagnostics.singleWhere(
          (event) => event['event'] == 'prompt.failed',
        );
        expect(event['endpoint'], 'POST /session/ses_chat/prompt_async');
        expect(event['statusCode'], status);
        expect(event['kind'], 'http');
        expect(event['attempts'], 1);
        expect(state().error, contains('HTTP $status'));
        expect(state().sessionError, isNull);
        expect(
          diagnostics.any((event) => event['event'] == 'model.unauthorized'),
          isFalse,
        );
      },
    );
  }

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
