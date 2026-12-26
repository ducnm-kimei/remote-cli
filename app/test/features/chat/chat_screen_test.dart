import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/terminal/terminal_screen.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_terminal.dart';
import 'activity_fixture.dart';

class _DormantTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}

void main() {
  late ProviderContainer container;
  late FakeChatClient client;
  late FakeLanesController lanes;
  late FakeConnectionManager manager;

  setUp(() {
    client = FakeChatClient();
    manager = FakeConnectionManager();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        outboxTimerProvider.overrideWithValue((_, _) => _DormantTimer()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> showChat(
    WidgetTester tester, {
    Brightness brightness = Brightness.light,
    Size size = const Size(390, 900),
    Lane? lane,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: IosTheme.material(brightness),
          home: ChatScreen(serverId: 'server', lane: lane ?? chatLane),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  for (final backend in AgentBackendId.values) {
    for (final ready in [false, true]) {
      testWidgets('app terminal entry: ${backend.name}, connected=$ready', (
        tester,
      ) async {
        container.read(connectionManagerProvider);
        manager.emit(
          'server',
          ServerConnection(
            status: ready ? ConnectionStatus.ready : ConnectionStatus.idle,
          ),
        );
        await showChat(tester, lane: chatLane.copyWith(backend: backend));
        await tester.tap(find.byIcon(Icons.more_horiz_rounded));
        await tester.pumpAndSettle();
        expect(
          find.text('Terminal trong app'),
          ready ? findsOneWidget : findsNothing,
        );
        expect(find.byKey(const ValueKey('chat-open-terminal')), findsNothing);
        await tester.tap(find.text('Huỷ'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('chat entry opens terminal at the session directory', (
    tester,
  ) async {
    container.read(connectionManagerProvider);
    final ssh = FakeTerminalSsh();
    manager.sshConnections['server'] = ssh;
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    addTearDown(ssh.close);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => ChatScreen(serverId: 'server', lane: chatLane),
        ),
        GoRoute(
          path: '/servers/:id/terminal',
          builder: (_, state) => TerminalScreen(
            serverId: state.pathParameters['id']!,
            directory: state.uri.queryParameters['directory'],
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Terminal trong app'));
    await tester.pumpAndSettle();
    final terminal = tester.widget<TerminalScreen>(find.byType(TerminalScreen));
    expect(terminal.serverId, 'server');
    expect(terminal.directory, chatLane.directory);
    expect(ssh.commands, hasLength(1));
    expect(find.text('Đang chạy'), findsOneWidget);
  });

  testWidgets('the chat actions menu no longer offers "Gắn điều khiển"', (
    tester,
  ) async {
    await showChat(tester);
    expect(find.byKey(const ValueKey('bg-attach-button')), findsNothing);
    await tester.tap(find.byIcon(Icons.more_horiz_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Gắn điều khiển'), findsNothing);
    expect(find.text('Mở Preview / Danh sách cổng'), findsOneWidget);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a question answer which cannot be delivered waits on the card instead of failing',
    (tester) async {
      client.questionList = [chatQuestion()];
      client.failReply = true;
      await showChat(tester);
      await tester.tap(find.byKey(const ValueKey('que_1-0-A')));
      await tester.pump();
      await tester.pump();
      expect(find.text('Đang chờ gửi — app sẽ tự thử lại.'), findsOneWidget);
      expect(
        find.text('Không gửi được yêu cầu. Vui lòng thử lại.'),
        findsNothing,
      );
      client.failReply = false;
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(client.replies.last['answers'], [
        ['A'],
      ]);
      expect(find.text('Đang chờ gửi — app sẽ tự thử lại.'), findsNothing);
    },
  );

  testWidgets(
    'renders user text, markdown and horizontally scrolling code with copy',
    (tester) async {
      client.history = [
        textMessage('msg_u', 'Xin chào', role: 'user'),
        textMessage(
          'msg_a',
          '**Nội dung**\n\n```dart\nprint("pong");\n```',
          created: 2,
        ),
      ];
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await showChat(tester);
      expect(find.text('Xin chào'), findsOneWidget);
      expect(find.byType(ChatMarkdown), findsOneWidget);
      expect(find.byType(CodeBlock), findsOneWidget);
      expect(
        tester
            .widgetList<SingleChildScrollView>(
              find.byType(SingleChildScrollView),
            )
            .any((view) => view.scrollDirection == Axis.horizontal),
        isTrue,
      );
      await tester.tap(find.byTooltip('Sao chép mã'));
      await tester.pump();
      expect(copied, contains('print("pong");'));
    },
  );

  testWidgets(
    'tool expands input/output and diff, truncating output to 200 lines',
    (tester) async {
      final part = ChatPart({
        'id': 'prt_tool',
        'type': 'tool',
        'tool': 'edit',
        'state': {
          'status': 'completed',
          'title': 'lib/main.dart',
          'input': {'filePath': 'lib/main.dart'},
          'output': List.generate(205, (index) => 'output-$index').join('\n'),
          'metadata': {'diff': '-old\n+new'},
        },
      });
      client.history = [
        textMessage('msg_a', '').copyWith(parts: [part]),
      ];
      await showChat(tester);
      expect(find.text('Đầu vào'), findsNothing);
      expect(find.text('Sửa  lib/main.dart'), findsNothing);
      await tester.tap(find.text('Đã sửa 1 file'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sửa  lib/main.dart'));
      await tester.pumpAndSettle();
      expect(find.text('Đầu vào'), findsOneWidget);
      expect(find.text('Xem thêm'), findsOneWidget);
      final codes = tester
          .widgetList<CodeBlock>(find.byType(CodeBlock))
          .toList();
      expect(
        codes.any(
          (code) =>
              code.text.contains('output-199') &&
              !code.text.contains('output-200'),
        ),
        isTrue,
      );
      expect(codes.singleWhere((code) => code.diff).text, '-old\n+new');
    },
  );

  for (final reply in PermissionReply.values) {
    testWidgets(
      'one tap permission ${reply.name} calls API and waits for acknowledgement',
      (tester) async {
        client.permissionList = [chatPermission()];
        client.replyGate = Completer<void>();
        await showChat(tester);
        await tester.tap(find.byKey(ValueKey('per_1-${reply.name}')));
        await tester.pump();
        expect(client.replies, [
          {'id': 'per_1', 'directory': '/project', 'reply': reply.name},
        ]);
        expect(find.byType(AlertDialog), findsNothing);
        for (final choice in PermissionReply.values) {
          expect(
            tester
                .widget<CupertinoButton>(
                  find.descendant(
                    of: find.byKey(ValueKey('per_1-${choice.name}')),
                    matching: find.byType(CupertinoButton),
                  ),
                )
                .onPressed,
            isNull,
          );
        }
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        client.replyGate!.complete();
        await tester.pump();
        expect(find.text('AGENT XIN QUYỀN'), findsOneWidget);
        lanes.emitEvent(
          chatEvent('permission.replied', {'requestID': 'per_1'}),
        );
        await tester.pumpAndSettle();
        expect(find.text('AGENT XIN QUYỀN'), findsNothing);
      },
    );
  }

  testWidgets(
    'permission failure keeps the reply pending on the card and retries it',
    (tester) async {
      client.permissionList = [chatPermission()];
      client.failReply = true;
      await showChat(tester);
      await tester.tap(find.byKey(const ValueKey('per_1-once')));
      await tester.pump();
      await tester.pump();
      expect(find.text('Đang chờ gửi — app sẽ tự thử lại.'), findsOneWidget);
      expect(
        find.text('Không gửi được yêu cầu. Vui lòng thử lại.'),
        findsNothing,
      );
      client.failReply = false;
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(client.replies.last['reply'], 'once');
    },
  );

  testWidgets('single choice sends immediately; skip calls reject', (
    tester,
  ) async {
    client.questionList = [chatQuestion()];
    await showChat(tester);
    await tester.tap(find.byKey(const ValueKey('que_1-0-A')));
    await tester.pump();
    expect(client.replies.single['answers'], [
      ['A'],
    ]);
    lanes.emitEvent(chatEvent('question.replied', {'requestID': 'que_1'}));
    await tester.pumpAndSettle();
    expect(find.text('AGENT HỎI'), findsNothing);
    lanes.emitEvent(
      chatEvent('question.asked', {
        'id': 'que_2',
        'questions': [
          {'question': '?', 'options': []},
        ],
      }),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bỏ qua'));
    await tester.pump();
    expect(client.replies.last, {
      'id': 'que_2',
      'directory': '/project',
      'reject': true,
    });
  });

  testWidgets('multiple choices toggle locally and only send on Gửi', (
    tester,
  ) async {
    client.questionList = [chatQuestion(multiple: true)];
    await showChat(tester);
    final send = find.byKey(const ValueKey('que_1-send'));
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('que_1-0-A')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('que_1-0-B')));
    await tester.pump();
    expect(client.replies, isEmpty);
    await tester.tap(send);
    await tester.pump();
    expect(client.replies.single['answers'], [
      ['A', 'B'],
    ]);
  });

  testWidgets(
    'inline question retains selections after scrolling through history',
    (tester) async {
      client.history = List.generate(
        70,
        (index) =>
            textMessage('m$index', 'Nội dung $index\n' * 5, created: index),
      );
      client.questionList = [chatQuestion(multiple: true)];
      await showChat(tester);
      await tester.tap(find.byKey(const ValueKey('que_1-0-A')));
      await tester.pump();
      final scroll = tester
          .widget<ListView>(find.byKey(const ValueKey('chat-messages')))
          .controller!;
      scroll.jumpTo(4000);
      await tester.pumpAndSettle();
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('que_1-send')));
      await tester.pump();
      expect(client.replies.single['answers'], [
        ['A'],
      ]);
    },
  );

  testWidgets('multiple questions require an answer to every question', (
    tester,
  ) async {
    client.questionList = [chatQuestion(count: 2)];
    await showChat(tester);
    final first = find.byKey(const ValueKey('que_1-0-A'));
    await tester.ensureVisible(first);
    await tester.tap(first);
    await tester.pump();
    final send = find.byKey(const ValueKey('que_1-send'));
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    final second = find.byKey(const ValueKey('que_1-1-B'));
    await tester.ensureVisible(second);
    await tester.tap(second);
    await tester.pump();
    expect(client.replies, isEmpty);
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pump();
    expect(client.replies.single['answers'], [
      ['A'],
      ['B'],
    ]);
  });

  testWidgets('Khác… sends the custom text as a label', (tester) async {
    client.questionList = [chatQuestion(custom: true)];
    await showChat(tester);
    await tester.tap(find.text('Khác…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Câu trả lời khác'),
      'Tự nhập',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Gửi câu trả lời khác'));
    await tester.pump();
    expect(client.replies.single['answers'], [
      ['Tự nhập'],
    ]);
  });

  testWidgets(
    'composer changes Gửi ↔ Dừng, preserves lane draft and can send during a pending request',
    (tester) async {
      await showChat(tester);
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Bản nháp',
      );
      expect(
        container.read(chatPreferencesProvider(chatKey)).draft,
        'Bản nháp',
      );
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'busy'},
        }),
      );
      lanes.emitEvent(
        chatEvent('permission.asked', {
          'id': 'per_1',
          'permission': 'bash',
          'patterns': ['npm test'],
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('chat-stop')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('chat-send-busy')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // Busy session: the message waits as a bubble and is not sent yet.
      expect(client.prompts, isEmpty);
      expect(find.text('Bản nháp'), findsOneWidget);
      expect(find.text('Đang chờ'), findsOneWidget);
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
      await tester.tap(find.byKey(const ValueKey('chat-stop')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(client.aborts, 1);
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'idle'},
        }),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-send')), findsOneWidget);
      // Let the queue's delivery hold elapse so no timer outlives the test.
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('new content respects scroll position and shows ↓ Tin mới', (
    tester,
  ) async {
    client.history = List.generate(
      70,
      (index) => textMessage(
        'msg_$index',
        'Tin $index\n${'nội dung\n' * 4}',
        created: index,
      ),
    );
    await showChat(tester);
    final list = find.byKey(const ValueKey('chat-messages'));
    final scroll = tester.widget<ListView>(list).controller!;
    expect(scroll.offset, lessThan(2));
    await tester.drag(list, const Offset(0, 600));
    await tester.pumpAndSettle();
    final before = scroll.offset;
    expect(before, greaterThan(48));
    lanes.emitEvent(
      chatEvent('message.updated', {
        'info': {
          'id': 'msg_new',
          'sessionID': chatKey.sessionId,
          'role': 'assistant',
          'time': {'created': 100},
        },
      }),
    );
    lanes.emitEvent(
      chatEvent('message.part.updated', {
        'part': {
          'id': 'prt_new',
          'messageID': 'msg_new',
          'sessionID': chatKey.sessionId,
          'type': 'text',
          'text': 'Tin cuối',
        },
      }),
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, closeTo(before, 2));
    expect(find.text('↓ Tin mới'), findsOneWidget);
    await tester.tap(find.text('↓ Tin mới'));
    await tester.pumpAndSettle();
    expect(find.text('↓ Tin mới'), findsNothing);
    expect(scroll.offset, lessThan(2));
    expect(find.text('Tin cuối'), findsOneWidget);

    lanes.emitEvent(
      chatEvent('message.updated', {
        'info': {
          'id': 'msg_latest',
          'sessionID': chatKey.sessionId,
          'role': 'assistant',
          'time': {'created': 101},
        },
      }),
    );
    lanes.emitEvent(
      chatEvent('message.part.updated', {
        'part': {
          'id': 'prt_latest',
          'messageID': 'msg_latest',
          'sessionID': chatKey.sessionId,
          'type': 'text',
          'text': '',
        },
      }),
    );
    lanes.emitEvent(
      chatEvent('message.part.delta', {
        'messageID': 'msg_latest',
        'partID': 'prt_latest',
        'field': 'text',
        'delta': 'Tin mới nhất',
      }),
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, lessThan(2));
    expect(find.text('↓ Tin mới'), findsNothing);
    expect(find.text('Tin mới nhất'), findsOneWidget);

    await tester.drag(list, const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(48));
    await tester.enterText(
      find.byKey(const ValueKey('chat-input')),
      'Gửi khi đang đọc lịch sử',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('chat-send')));
    await tester.pumpAndSettle();
    expect(client.prompts.last['text'], 'Gửi khi đang đọc lịch sử');
    expect(scroll.offset, lessThan(2));
  });

  testWidgets(
    'failed prompt can be edited into the composer or deleted with confirmation',
    (tester) async {
      client.failPrompt = true;
      await showChat(tester);
      final input = find.byKey(const ValueKey('chat-input'));
      await tester.enterText(input, 'Nội dung cần sửa');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      expect(find.text('Gửi lại'), findsOneWidget);
      await tester.tap(find.text('Sửa'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(input).controller!.text,
        'Nội dung cần sửa',
      );
      expect(container.read(chatControllerProvider(chatKey)).messages, isEmpty);
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Xoá'));
      await tester.pumpAndSettle();
      expect(find.text('Xoá tin nhắn chưa gửi?'), findsOneWidget);
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
      expect(
        container.read(chatControllerProvider(chatKey)).messages.single.text,
        'Nội dung cần sửa',
      );
      await tester.tap(find.text('Xoá'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, 'Xoá'));
      await tester.pumpAndSettle();
      expect(container.read(chatControllerProvider(chatKey)).messages, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('composer queues a prompt while disconnected', (tester) async {
    await showChat(tester);
    lanes.emitEvent(chatEvent('reconnecting'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('chat-input')),
      'Đợi kết nối',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('chat-send')));
    await tester.pumpAndSettle();
    expect(client.prompts, isEmpty);
    expect(
      container.read(chatControllerProvider(chatKey)).messages.single.text,
      'Đợi kết nối',
    );
    expect(find.text('Đang gửi…'), findsOneWidget);
    expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
  });

  testWidgets(
    'custom multiple choice can be toggled and requires explicit send',
    (tester) async {
      client.questionList = [chatQuestion(multiple: true, custom: true)];
      await showChat(tester);
      await tester.tap(find.text('Khác…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Câu trả lời khác'),
        'Tự nhập',
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Gửi câu trả lời khác'));
      await tester.pumpAndSettle();
      expect(client.replies, isEmpty);
      final send = find.byKey(const ValueKey('que_1-send'));
      expect(tester.widget<FilledButton>(send).onPressed, isNotNull);
      await tester.tap(find.text('Khác: Tự nhập'));
      await tester.pump();
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      await tester.tap(find.text('Khác: Tự nhập'));
      await tester.pump();
      await tester.tap(send);
      await tester.pump();
      expect(client.replies.single['answers'], [
        ['Tự nhập'],
      ]);
    },
  );

  testWidgets(
    'fixed permission queue shows the oldest first and keeps the composer editable',
    (tester) async {
      client.permissionList = [
        chatPermission('per_old'),
        chatPermission('per_new'),
      ];
      await showChat(tester);
      final old = find.byKey(const ValueKey('per_old-once'));
      final recent = find.byKey(const ValueKey('per_new-once'));
      expect(tester.getTopLeft(old).dy, lessThan(tester.getTopLeft(recent).dy));
      expect(
        tester.getBottomLeft(old).dy,
        lessThan(
          tester.getTopLeft(find.byKey(const ValueKey('chat-input'))).dy,
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Vẫn nhập được',
      );
      expect(
        container.read(chatPreferencesProvider(chatKey)).draft,
        'Vẫn nhập được',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // A card is waiting for the user, so the message queues as a bubble
      // instead of piling onto the server.
      expect(client.prompts, isEmpty);
      expect(find.text('Vẫn nhập được'), findsOneWidget);
      expect(find.text('Đang chờ'), findsOneWidget);
    },
  );

  testWidgets(
    'draft survives leaving chat and model/agent menus control next prompt',
    (tester) async {
      await showChat(tester);
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Bản nháp giữ lại',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await showChat(tester);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .controller!
            .text,
        'Bản nháp giữ lại',
      );
      await tester.tap(find.byTooltip('Chọn model'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('model-xingchi/gpt-6.1-sol')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Chọn agent'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('plan'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      expect(client.prompts.single['text'], 'Bản nháp giữ lại');
      expect(client.prompts.single['model'], chatModel.toJson());
      expect(client.prompts.single['agent'], 'plan');
    },
  );

  testWidgets(
    'reasoning stays collapsed; assistant errors end thinking and busy usage is hidden',
    (tester) async {
      client.history = [
        ChatMessage.fromJson({
          'info': {
            'id': 'msg_a',
            'sessionID': chatKey.sessionId,
            'role': 'assistant',
            'tokens': {'total': 12},
            'cost': .01,
            'error': {
              'name': 'APIError',
              'data': {'message': 'Lỗi thử nghiệm'},
            },
          },
          'parts': [
            {
              'id': 'prt_reason',
              'type': 'reasoning',
              'text': 'Nội dung suy nghĩ',
            },
            {'id': 'prt_finish', 'type': 'step-finish', 'reason': 'stop'},
          ],
        }),
      ];
      client.statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
      await showChat(tester);
      expect(find.text('Đang suy nghĩ…'), findsNothing);
      expect(find.text('Nội dung suy nghĩ'), findsNothing);
      expect(find.text('Lỗi thử nghiệm'), findsOneWidget);
      expect(find.text('12 token · \$0.01000'), findsNothing);
      expect(find.text('step-finish'), findsNothing);
      expect(find.byType(ExpansionTile), findsNothing);
    },
  );

  testWidgets(
    'multiple assistant messages and SSE parts share one temporary thinking status',
    (tester) async {
      client.history = [
        textMessage('msg_u', 'Kiểm tra ứng dụng', role: 'user'),
      ];
      client.permissionList = [chatPermission()];
      client.questionList = [chatQuestion()];
      await showChat(tester, size: const Size(1180, 1600));
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'busy'},
        }),
      );
      await tester.pump();
      expect(find.text('Đang suy nghĩ…'), findsOneWidget);
      for (var index = 0; index < 3; index++) {
        final messageId = 'msg_a$index';
        for (final event in [
          chatEvent('message.updated', {
            'info': {
              'id': messageId,
              'sessionID': chatKey.sessionId,
              'role': 'assistant',
              'time': {'created': index + 2},
            },
          }),
          for (var part = 0; part < 2; part++) ...[
            chatEvent('message.part.delta', {
              'messageID': messageId,
              'partID': 'reason-$index-$part',
              'field': 'text',
              'delta': 'Private reasoning',
            }),
            chatEvent('message.part.updated', {
              'part': {
                'id': 'reason-$index-$part',
                'messageID': messageId,
                'sessionID': chatKey.sessionId,
                'type': 'reasoning',
                'text': 'Private reasoning',
              },
            }),
            chatEvent('message.part.delta', {
              'messageID': messageId,
              'partID': 'reason-$index-$part',
              'field': 'text',
              'delta': ' hidden suffix',
            }),
          ],
        ]) {
          lanes.emitEvent(event);
          await tester.pump();
          expect(find.text('Đang suy nghĩ…'), findsOneWidget);
          expect(find.textContaining('Private reasoning'), findsNothing);
        }
      }
      final tool = ChatPart({
        'id': 'tool',
        'messageID': 'msg_a2',
        'sessionID': chatKey.sessionId,
        'type': 'tool',
        'tool': 'read',
        'state': {
          'status': 'completed',
          'input': {'path': 'lib/main.dart'},
          'output': 'ok',
        },
      });
      lanes.emitEvent(chatEvent('message.part.updated', {'part': tool.data}));
      lanes.emitEvent(
        chatEvent('todo.updated', {
          'todos': [
            {'content': 'Kiểm tra ứng dụng', 'status': 'in_progress'},
          ],
        }),
      );
      final textPart = {
        'id': 'final-text',
        'messageID': 'msg_a2',
        'sessionID': chatKey.sessionId,
        'type': 'text',
        'text': 'Đã kiểm tra',
      };
      for (var repeat = 0; repeat < 2; repeat++) {
        lanes.emitEvent(chatEvent('message.part.updated', {'part': textPart}));
      }
      await tester.pump();
      expect(find.text('Đã kiểm tra'), findsOneWidget);
      lanes.emitEvent(
        chatEvent('message.part.delta', {
          'messageID': 'msg_a2',
          'partID': 'final-text',
          'field': 'text',
          'delta': ' xong.',
        }),
      );
      await tester.pump();
      expect(find.text('Đã kiểm tra xong.'), findsOneWidget);
      expect(find.text('Đang suy nghĩ…'), findsOneWidget);
      lanes.emitEvent(
        chatEvent('message.part.updated', {
          'part': {
            'id': 'final-finish',
            'messageID': 'msg_a2',
            'sessionID': chatKey.sessionId,
            'type': 'step-finish',
            'reason': 'stop',
          },
        }),
      );
      final completed = chatEvent('message.updated', {
        'info': {
          'id': 'msg_a2',
          'sessionID': chatKey.sessionId,
          'role': 'assistant',
          'time': {'created': 4, 'completed': 10},
        },
      });
      for (var repeat = 0; repeat < 2; repeat++) {
        lanes.emitEvent(
          chatEvent('message.part.updated', {
            'part': {...textPart, 'text': 'Đã kiểm tra xong.'},
          }),
        );
        lanes.emitEvent(completed);
      }
      await tester.pump();
      expect(find.byKey(const ValueKey('chat-thinking')), findsNothing);
      expect(find.text('Đã kiểm tra xong.'), findsOneWidget);
      expect(find.text('Kiểm tra ứng dụng'), findsOneWidget);
      expect(find.text('Đã đọc 1 file'), findsOneWidget);
      expect(find.text('▶ Bước 1/1: Kiểm tra ứng dụng'), findsOneWidget);
      expect(find.text('AGENT XIN QUYỀN'), findsOneWidget);
      expect(find.text('AGENT HỎI'), findsOneWidget);
      expect(find.text('Suy nghĩ của agent'), findsNothing);
      expect(find.byType(ChatMarkdown), findsOneWidget);
      final scroll = tester
          .widget<ListView>(find.byKey(const ValueKey('chat-messages')))
          .controller!;
      expect(scroll.offset, lessThan(2));
      final finalY = tester.getTopLeft(find.text('Đã kiểm tra xong.')).dy;
      expect(
        tester.getTopLeft(find.text('Kiểm tra ứng dụng')).dy,
        lessThan(finalY),
      );
      expect(
        tester.getTopLeft(find.text('Đã đọc 1 file')).dy,
        lessThan(finalY),
      );
      expect(
        tester.getTopLeft(find.text('▶ Bước 1/1: Kiểm tra ứng dụng')).dy,
        lessThan(finalY),
      );

      client.history = container.read(chatControllerProvider(chatKey)).messages;
      lanes.emitEvent(chatEvent('session.idle'));
      await tester.pumpAndSettle();
      expect(find.text('Đang suy nghĩ…'), findsNothing);
      expect(find.text('Đã kiểm tra xong.'), findsOneWidget);
      expect(find.byType(ChatMarkdown), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'only the trailing activity is live and idle restores one turn summary',
    (tester) async {
      client.history = [
        textMessage('user', 'Kiểm tra', role: 'user'),
        timelineMessage('a', [
          speechPart('intro', 'Tôi sẽ kiểm tra.'),
          activityPart('test', 'bash'),
        ]),
        timelineMessage('b', [
          speechPart('comment', 'Tiếp theo tôi sẽ đọc file.', messageId: 'b'),
          activityPart(
            'read',
            'read',
            messageId: 'b',
            status: 'running',
            input: {'filePath': 'lane_state.dart'},
          ),
        ], created: 4),
      ];
      client.statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
      await showChat(tester);
      expect(find.text('Đã chạy 1 lệnh'), findsOneWidget);
      expect(find.text('Đang đọc lane_state.dart…'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-thinking')), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.text('Đang suy nghĩ…'), findsNothing);
      expect(find.byType(ActivityStep), findsNothing);
      client.statuses = {};
      lanes.emitEvent(chatEvent('session.idle'));
      await tester.pumpAndSettle();
      expect(find.text('Đã đọc 1 file'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-thinking')), findsNothing);
      expect(find.byType(CupertinoActivityIndicator), findsNothing);
      expect(find.byKey(const ValueKey('usage-a')), findsNothing);
      expect(find.text('240 token · \$0.00400'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final ending in ['session.idle', 'session.status', 'session.error']) {
    testWidgets('$ending ends thinking even without assistant completion', (
      tester,
    ) async {
      await showChat(tester);
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'busy'},
        }),
      );
      lanes.emitEvent(
        chatEvent('message.part.updated', {
          'part': {
            'id': 'reason',
            'messageID': 'msg_a',
            'sessionID': chatKey.sessionId,
            'type': 'reasoning',
            'text': 'Private reasoning',
          },
        }),
      );
      await tester.pump();
      expect(find.text('Đang suy nghĩ…'), findsOneWidget);
      client.history = container.read(chatControllerProvider(chatKey)).messages;
      lanes.emitEvent(
        chatEvent(ending, {
          if (ending == 'session.status') 'status': {'type': 'idle'},
          if (ending == 'session.error')
            'error': {'message': 'Lượt chạy bị lỗi'},
        }),
      );
      await tester.pumpAndSettle();
      expect(find.text('Đang suy nghĩ…'), findsNothing);
      expect(find.textContaining('Private reasoning'), findsNothing);
      expect(find.text('Suy nghĩ của agent'), findsNothing);
      if (ending == 'session.error') {
        expect(find.text('Lượt chạy bị lỗi'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final brightness in Brightness.values) {
    for (final size in [const Size(390, 844), const Size(1180, 820)]) {
      testWidgets('iOS chat controls and cards in $brightness at $size', (
        tester,
      ) async {
        client.history = [
          textMessage('user', 'Xin chào', role: 'user'),
          textMessage('agent', 'Mình sẽ kiểm tra.'),
        ];
        client.questionList = [chatQuestion(custom: true)];
        await showChat(tester, brightness: brightness, size: size);
        expect(find.byType(CupertinoNavigationBar), findsOneWidget);
        expect(find.text('project · server'), findsOneWidget);
        expect(find.text('gpt-6.1-sol'), findsOneWidget);
        expect(find.text('Agent: build'), findsOneWidget);
        expect(find.byKey(const ValueKey('context-meter')), findsOneWidget);
        expect(find.text('AGENT HỎI'), findsOneWidget);
        expect(find.text('Chạm một lựa chọn là gửi luôn'), findsOneWidget);
        expect(find.byTooltip('Thêm nội dung'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('que_1-0-B')));
        await tester.pump();
        expect(client.replies.single['answers'], [
          ['B'],
        ]);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
