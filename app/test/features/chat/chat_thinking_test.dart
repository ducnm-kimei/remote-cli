import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

Map<String, dynamic> _assistantInfo(
  String id,
  int created, {
  int? completed,
  String? finish,
}) => {
  'id': id,
  'sessionID': chatKey.sessionId,
  'role': 'assistant',
  'time': {'created': created, 'completed': ?completed},
  'finish': ?finish,
  'cost': .01,
  'tokens': {'total': 12},
};

ChatPart _part(
  String messageId,
  String id,
  String type,
  Map<String, dynamic> data,
) => ChatPart({
  'id': id,
  'messageID': messageId,
  'sessionID': chatKey.sessionId,
  'type': type,
  ...data,
});

final _toolParts = [
  for (var index = 0; index < 2; index++)
    _part('msg_tool', 'reason-$index', 'reasoning', {
      'text': 'Private reasoning $index',
      'time': {'start': 2, 'end': 3},
    }),
  _part('msg_tool', 'tool', 'tool', {
    'tool': 'read',
    'state': {
      'status': 'completed',
      'input': {'path': 'lib/main.dart'},
      'output': 'ok',
    },
  }),
  _part('msg_tool', 'tool-finish', 'step-finish', {'reason': 'tool-calls'}),
];

ChatMessage _toolStep() => ChatMessage.fromJson({
  'info': _assistantInfo('msg_tool', 2, completed: 4, finish: 'tool-calls'),
  'parts': _toolParts.map((part) => part.data).toList(),
});

OpencodeEvent _update(ChatPart part) =>
    chatEvent('message.part.updated', {'part': part.data});

List<OpencodeEvent> _toolEvents({bool finishFirst = true}) => [
  chatEvent('message.updated', {'info': _assistantInfo('msg_tool', 2)}),
  ..._toolParts.where((part) => part.type == 'reasoning').map(_update),
  for (final status in ['pending', 'running', 'completed'])
    _update(
      _part('msg_tool', 'tool', 'tool', {
        'tool': 'read',
        'state': {
          'status': status,
          'input': {'path': 'lib/main.dart'},
          if (status == 'completed') 'output': 'ok',
        },
      }),
    ),
  if (finishFirst) _update(_toolParts.last),
  chatEvent('message.updated', {
    'info': _assistantInfo('msg_tool', 2, completed: 4, finish: 'tool-calls'),
  }),
  if (!finishFirst) _update(_toolParts.last),
];

final _finalPart = _part('msg_final', 'final-text', 'text', {
  'text': 'Đã kiểm tra',
});
final _finalFinish = _part('msg_final', 'final-finish', 'step-finish', {
  'reason': 'stop',
});
final _finalComplete = chatEvent('message.updated', {
  'info': _assistantInfo('msg_final', 5, completed: 10, finish: 'stop'),
});

void main() {
  for (final status in ['busy', 'retry']) {
    test(
      '$status snapshot keeps thinking after completed intermediate steps',
      () {
        final tool = _toolStep();
        for (final parts in [
          tool.parts,
          tool.parts.where((part) => part.type != 'step-finish').toList(),
          tool.parts.where((part) => part.type == 'reasoning').toList(),
          [
            _part('msg_tool', 'commentary', 'text', {'text': 'Đang kiểm tra.'}),
            ...tool.parts,
          ],
          [
            _part('msg_tool', 'commentary', 'text', {'text': 'Đang kiểm tra.'}),
            _toolParts.last,
          ],
        ]) {
          final snapshot = ChatState(
            sessionId: chatKey.sessionId,
            connected: true,
            status: status,
            messages: [
              textMessage('msg_user', 'Kiểm tra', role: 'user'),
              tool.copyWith(parts: parts),
            ],
          );
          expect(snapshot.messages.last.info.completedAt, isNotNull);
          expect(snapshot.thinking, isTrue);
          expect(snapshot.copyWith(status: 'idle').thinking, isFalse);
          expect(snapshot.copyWith(status: 'error').thinking, isFalse);
        }
      },
    );
  }

  for (final finishFirst in [true, false]) {
    test(
      'SSE keeps thinking between completed tool messages (finishFirst=$finishFirst)',
      () {
        final before = ChatState(
          sessionId: chatKey.sessionId,
          connected: true,
          status: 'busy',
          messages: [textMessage('msg_user', 'Kiểm tra', role: 'user')],
        );
        var state = before;
        final events = _toolEvents(finishFirst: finishFirst);
        for (final event in events) {
          state = apply(state, event);
          expect(state.thinking, isTrue);
        }
        final snapshot = before.copyWith(
          messages: [...before.messages, _toolStep()],
        );
        state = replaySnapshot(snapshot, before, events);
        expect(state.thinking, isTrue);
        expect(
          state.messages.last.parts
              .singleWhere((part) => part.type == 'tool')
              .toolStatus,
          'completed',
        );
        for (final event in [
          chatEvent('message.updated', {
            'info': _assistantInfo('msg_final', 5),
          }),
          _update(_finalPart),
          chatEvent('message.part.delta', {
            'messageID': 'msg_final',
            'partID': 'final-text',
            'field': 'text',
            'delta': ' xong.',
          }),
          _update(
            _part('msg_final', 'final-text', 'text', {
              'text': 'Đã kiểm tra xong.',
            }),
          ),
          _update(_finalFinish),
        ]) {
          state = apply(state, event);
          expect(state.thinking, isTrue);
        }
        state = apply(apply(state, _finalComplete), _finalComplete);
        expect(state.busy, isTrue);
        expect(state.thinking, isFalse);
        expect(state.messages.map((message) => message.info.id), [
          'msg_user',
          'msg_tool',
          'msg_final',
        ]);
        expect(state.messages.last.text, 'Đã kiểm tra xong.');
        expect(
          state.messages.last.parts.where((part) => part.type == 'text'),
          hasLength(1),
        );
        state = apply(state, chatEvent('session.idle'));
        expect(state.thinking, isFalse);
      },
    );
  }

  test('only final completion evidence ends a busy message', () {
    final completed = ChatMessage.fromJson({
      'info': _assistantInfo('msg_final', 5, completed: 10),
    });
    ChatState snapshot(List<ChatPart> parts) => ChatState(
      sessionId: chatKey.sessionId,
      connected: true,
      status: 'busy',
      messages: [completed.copyWith(parts: parts)],
    );
    expect(snapshot([]).thinking, isTrue);
    expect(snapshot([_finalPart]).thinking, isFalse);
    expect(
      snapshot([
        ChatPart(_finalPart.data, partialFields: {'text'}),
      ]).thinking,
      isTrue,
    );
    expect(
      snapshot([
        _finalPart,
        _part('msg_final', 'unknown-finish', 'step-finish', {
          'reason': 'unknown',
        }),
      ]).thinking,
      isTrue,
    );
    expect(snapshot([_finalFinish]).thinking, isFalse);
    expect(snapshot([_finalPart, _finalFinish]).thinking, isFalse);
  });

  late FakeChatClient client;
  late FakeLanesController lanes;
  late ProviderContainer container;
  setUp(() {
    client = FakeChatClient();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> showChat(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1180, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: IosTheme.material(Brightness.light),
          home: ChatScreen(serverId: 'server', lane: chatLane),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  for (final source in ['snapshot', 'SSE']) {
    for (final ending in ['final', 'idle', 'error']) {
      testWidgets(
        '$source completed tool step keeps one indicator until $ending',
        (tester) async {
          client.history = [
            textMessage('msg_user', 'Kiểm tra ứng dụng', role: 'user'),
            if (source == 'snapshot') _toolStep(),
          ];
          client.permissionList = [chatPermission()];
          client.questionList = [chatQuestion()];
          client.todoLists[chatKey.sessionId] = const [
            OpencodeTodo(
              content: 'Kiểm tra ứng dụng',
              status: TodoStatus.inProgress,
            ),
          ];
          client.statuses = {
            chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
          };
          await showChat(tester);
          final indicator = find.byKey(const ValueKey('chat-thinking'));
          expect(indicator, findsOneWidget);
          if (source == 'snapshot') {
            // Recreate the controller from the same busy snapshot between messages.
            await tester.pumpWidget(const SizedBox());
            await tester.pumpAndSettle();
            await showChat(tester);
            expect(indicator, findsOneWidget);
          }
          Future<void> emit(OpencodeEvent event) async {
            lanes.emitEvent(event);
            await tester.pump();
            expect(indicator, findsOneWidget);
            expect(find.textContaining('Private reasoning'), findsNothing);
            expect(find.text('Suy nghĩ của agent'), findsNothing);
          }

          if (source == 'SSE') {
            for (final event in _toolEvents(finishFirst: false)) {
              await emit(event);
            }
          }
          expect(find.text('Đọc  lib/main.dart'), findsNothing);
          expect(find.byKey(const ValueKey('usage-msg_tool')), findsNothing);
          final block = find.byType(ActivityBlockView);
          await tester.tap(
            find.descendant(of: block, matching: find.byType(InkWell)).first,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.text('Đọc  lib/main.dart'), findsOneWidget);
          await tester.tap(find.text('Đọc  lib/main.dart'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.text('Kết quả'), findsOneWidget);
          await tester.tap(find.text('Đọc  lib/main.dart'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(indicator, findsOneWidget);

          await emit(
            chatEvent('session.status', {
              'status': {'type': 'retry'},
            }),
          );
          await emit(
            chatEvent('message.updated', {
              'info': _assistantInfo('msg_final', 5),
            }),
          );
          await emit(
            chatEvent('message.part.delta', {
              'messageID': 'msg_final',
              'partID': 'final-text',
              'field': 'text',
              'delta': 'Đã kiểm tra',
            }),
          );
          expect(find.byType(ChatMarkdown), findsNothing);
          await emit(_update(_finalPart));
          expect(find.text('Đã kiểm tra'), findsOneWidget);
          await emit(
            chatEvent('message.part.delta', {
              'messageID': 'msg_final',
              'partID': 'final-text',
              'field': 'text',
              'delta': ' xong.',
            }),
          );
          for (var repeat = 0; repeat < 2; repeat++) {
            await emit(
              _update(
                _part('msg_final', 'final-text', 'text', {
                  'text': 'Đã kiểm tra xong.',
                }),
              ),
            );
            expect(find.text('Đã kiểm tra xong.'), findsOneWidget);
          }
          if (ending == 'final') {
            await emit(_update(_finalFinish));
            lanes.emitEvent(_finalComplete);
            lanes.emitEvent(_finalComplete);
            await tester.pump();
            expect(
              container.read(chatControllerProvider(chatKey)).busy,
              isTrue,
            );
            expect(indicator, findsNothing);
            expect(find.byKey(const ValueKey('usage-msg_final')), findsNothing);
          }
          client.history = container
              .read(chatControllerProvider(chatKey))
              .messages;
          client.statuses = {};
          lanes.emitEvent(
            ending == 'error'
                ? chatEvent('session.error', {
                    'error': {'message': 'Lượt chạy bị lỗi'},
                  })
                : chatEvent('session.idle'),
          );
          await tester.pumpAndSettle();
          expect(indicator, findsNothing);
          expect(find.text('Đang suy nghĩ…'), findsNothing);
          expect(find.textContaining('Private reasoning'), findsNothing);
          expect(find.text('Suy nghĩ của agent'), findsNothing);
          expect(find.text('Đã kiểm tra xong.'), findsOneWidget);
          expect(find.byType(ChatMarkdown), findsOneWidget);
          expect(find.text('Kiểm tra ứng dụng'), findsOneWidget);
          expect(find.text('Đọc  lib/main.dart'), findsOneWidget);
          expect(find.byKey(const ValueKey('progress-card')), findsOneWidget);
          expect(find.text('AGENT XIN QUYỀN'), findsOneWidget);
          expect(find.text('AGENT HỎI'), findsOneWidget);
          if (ending == 'error') {
            expect(find.text('Lượt chạy bị lỗi'), findsOneWidget);
          }
          if (ending == 'final') {
            expect(
              find.byKey(const ValueKey('usage-msg_final')),
              findsOneWidget,
            );
          }
          final list = tester.widget<ListView>(
            find.byKey(const ValueKey('chat-messages')),
          );
          expect(list.controller!.offset, lessThan(2));
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
