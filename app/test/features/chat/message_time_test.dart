import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/message_time.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/chat/worker_task_card.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

const _offset = Duration(hours: 7);
final _now = DateTime.utc(2026, 12, 11, 10);
final _today = DateTime.utc(2026, 12, 11, 2, 5);
final _yesterday = DateTime.utc(2026, 12, 10, 2, 5);

ChatMessage message(
  String id, {
  String role = 'user',
  DateTime? createdAt,
  String text = 'Nội dung',
}) => ChatMessage(
  info: MessageInfo(
    id: id,
    sessionId: 's',
    role: role,
    createdAt: createdAt ?? _today,
  ),
  parts: [
    ChatPart({'id': 'p-$id', 'messageID': id, 'type': 'text', 'text': text}),
  ],
);

Widget host(Widget child) => MaterialApp(
  theme: IosTheme.material(Brightness.light),
  home: Scaffold(body: child),
);

void main() {
  test('formats the device timezone clock and date boundaries', () {
    expect(
      formatChatTimestamp(_today, now: _now, timeZoneOffset: _offset),
      '09:05',
    );
    // 02:05Z at UTC-5 is still the previous local day.
    expect(
      formatChatTimestamp(
        _today,
        now: _now,
        timeZoneOffset: const Duration(hours: -5),
      ),
      '10/12 21:05',
    );
    expect(
      formatChatTimestamp(_yesterday, now: _now, timeZoneOffset: _offset),
      '10/12 09:05',
    );
    expect(
      formatChatTimestamp(
        DateTime.utc(2025, 12, 10, 2, 5),
        now: _now,
        timeZoneOffset: _offset,
      ),
      '10/12/2025 09:05',
    );
    expect(formatChatTimestamp(null), isNull);
  });

  testWidgets('user and assistant messages show their local clock', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        Column(
          children: [
            MessageView(
              message: message('u'),
              busy: false,
              now: _now,
              timeZoneOffset: _offset,
            ),
            MessageView(
              message: message('a', role: 'assistant', text: 'Trả lời'),
              busy: true,
              now: _now,
              timeZoneOffset: _offset,
            ),
          ],
        ),
      ),
    );
    expect(find.text('09:05'), findsNWidgets(2));
    expect(find.byType(ChatTimestamp), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('yesterday shows a date and a same-minute run shows one clock', (
    tester,
  ) async {
    expect(
      formatChatTimestamp(_yesterday, now: _now, timeZoneOffset: _offset),
      '10/12 09:05',
    );
    final first = message('first', createdAt: _today);
    final second = message(
      'second',
      createdAt: DateTime.utc(2026, 12, 11, 2, 5, 40),
    );
    final index = ChatTimestampIndex.fromMessages(
      [first, second],
      now: _now,
      timeZoneOffset: _offset,
    );
    expect(index.shows('first'), isFalse);
    expect(index.shows('second'), isTrue);
    expect(index.visibleLabel('first'), isNull);
    expect(index.visibleLabel('second'), '09:05');

    await tester.pumpWidget(
      host(
        Column(
          children: [
            for (final entry in [first, second])
              MessageView(
                message: entry,
                busy: false,
                showTime: index.shows(entry.info.id),
                now: _now,
                timeZoneOffset: _offset,
              ),
          ],
        ),
      ),
    );
    expect(find.text('09:05'), findsOneWidget);
  });

  testWidgets('tool and worker cards show the clock on a secondary line', (
    tester,
  ) async {
    final part = ChatPart({
      'id': 'tool-1',
      'messageID': 'a',
      'type': 'tool',
      'tool': 'read',
      'state': {
        'status': 'completed',
        'input': {'path': 'lib/main.dart'},
      },
    });
    final block = ActivityBlock('a', (messageId: 'a', partId: 'tool-1'), part);
    await tester.pumpWidget(
      host(ActivityBlockView(block: block, timeLabel: '09:05')),
    );
    expect(find.text('09:05'), findsOneWidget);

    await tester.pumpWidget(
      host(
        WorkerTaskCard(
          task: const WorkerTask(
            id: 'w',
            backend: AgentBackendId.claude,
            status: 'running',
            title: 'Tiến trình viết code',
          ),
          timeLabel: '09:05',
        ),
      ),
    );
    expect(find.byKey(const ValueKey('worker-task-time')), findsOneWidget);
    expect(find.text('09:05'), findsOneWidget);
  });

  testWidgets(
    'missing or invalid timestamps render no clock and do not crash',
    (tester) async {
      await tester.pumpWidget(
        host(
          Column(
            children: [
              MessageView(
                message: ChatMessage(
                  info: MessageInfo(id: 'none', sessionId: 's', role: 'user'),
                  parts: [
                    ChatPart({'type': 'text', 'text': 'Không giờ'}),
                  ],
                ),
                busy: false,
              ),
              MessageView(
                message: ChatMessage.fromJson({
                  'info': {
                    'id': 'invalid',
                    'sessionID': 's',
                    'role': 'assistant',
                    'time': {'created': 9223372036854775807},
                  },
                  'parts': [
                    {'id': 'p', 'type': 'text', 'text': 'Giờ hỏng'},
                  ],
                }),
                busy: false,
              ),
            ],
          ),
        ),
      );
      expect(find.byType(ChatTimestamp), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('adding a clock to a streaming row keeps the scroll offset', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var showTime = false;
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return ListView.builder(
                controller: controller,
                reverse: true,
                itemCount: 20,
                itemBuilder: (context, index) => index == 0
                    ? MessageView(
                        message: message(
                          'stream',
                          role: 'assistant',
                          text: 'Đang stream',
                        ),
                        busy: true,
                        showTime: showTime,
                        now: _now,
                        timeZoneOffset: _offset,
                      )
                    : SizedBox(height: 80, child: Text('cũ $index')),
              );
            },
          ),
        ),
      ),
    );
    controller.jumpTo(400);
    await tester.pump();
    final before = controller.offset;
    rebuild(() => showTime = true);
    await tester.pump();
    expect(controller.offset, before);
    expect(tester.takeException(), isNull);
  });
}
