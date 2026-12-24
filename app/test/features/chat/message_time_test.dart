import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/message_time.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/chat/worker_task_card.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _DormantTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}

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

ChatMessage toolMessage(
  String id, {
  required DateTime createdAt,
  required String path,
}) => ChatMessage.fromJson({
  'info': {
    'id': id,
    'sessionID': chatKey.sessionId,
    'role': 'assistant',
    'time': {'created': createdAt.millisecondsSinceEpoch},
    'modelID': 'gpt-6.1-sol',
    'providerID': 'xingchi',
    'agent': 'build',
  },
  'parts': [
    {'id': 'speech-$id', 'messageID': id, 'type': 'text', 'text': 'Bước $id'},
    {
      'id': 'tool-$id',
      'messageID': id,
      'type': 'tool',
      'tool': 'read',
      'state': {
        'status': 'completed',
        'input': {'path': path},
      },
    },
  ],
});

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

    final late = DateTime.utc(2026, 12, 10, 23, 59);
    final midnight = DateTime.utc(2026, 12, 11);
    expect(
      formatChatTimestamp(late, now: midnight, timeZoneOffset: Duration.zero),
      '10/12 23:59',
    );
    final boundary = ChatTimestampIndex.fromMessages(
      [
        message('late', createdAt: late),
        message('midnight', createdAt: midnight),
      ],
      now: midnight,
      timeZoneOffset: Duration.zero,
    );
    expect(boundary.shows('late'), isTrue);
    expect(boundary.shows('midnight'), isTrue);
  });

  testWidgets('the same instant renders in the configured timezone', (
    tester,
  ) async {
    final createdAt = DateTime.utc(2026, 12, 6, 10);
    for (final (offset, expected) in [
      (const Duration(hours: 7), '17:00'),
      (const Duration(hours: -5), '05:00'),
    ]) {
      await tester.pumpWidget(
        host(
          MessageView(
            message: message('tz', createdAt: createdAt),
            busy: false,
            now: DateTime.utc(2026, 12, 6, 12),
            timeZoneOffset: offset,
          ),
        ),
      );
      expect(find.text(expected), findsOneWidget);
    }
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
    final userClock = tester
        .widgetList<ChatTimestamp>(find.byType(ChatTimestamp))
        .first;
    expect(userClock.color!.a, greaterThanOrEqualTo(.85));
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

  testWidgets('tool cards in one minute only show the clock on the last', (
    tester,
  ) async {
    final client = FakeChatClient()
      ..history = [
        textMessage(
          'u',
          'Hỏi',
          role: 'user',
          created: DateTime.utc(2026, 12, 11, 9, 58).millisecondsSinceEpoch,
        ),
        toolMessage(
          'a',
          createdAt: DateTime.utc(2026, 12, 11, 10, 1),
          path: 'a.dart',
        ),
        toolMessage(
          'b',
          createdAt: DateTime.utc(2026, 12, 11, 10, 1, 30),
          path: 'b.dart',
        ),
      ];
    final lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        outboxTimerProvider.overrideWithValue((_, _) => _DormantTimer()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    addTearDown(container.dispose);
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: IosTheme.material(Brightness.light),
          home: ChatScreen(
            serverId: 'server',
            lane: chatLane,
            now: DateTime.utc(2026, 12, 11, 12),
            timeZoneOffset: Duration.zero,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ActivityBlockView), findsNWidgets(2));
    expect(
      find.descendant(
        of: find.byType(ActivityBlockView),
        matching: find.byType(ChatTimestamp),
      ),
      findsOneWidget,
    );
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

  testWidgets('finished rows add no clock slot so the transcript stays put', (
    tester,
  ) async {
    var active = true;
    late StateSetter rebuild;
    final base = DateTime.utc(2026, 12, 11, 2, 5);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return Column(
                children: [
                  for (final entry in [
                    message('o1', createdAt: base, text: 'một'),
                    message(
                      'o2',
                      createdAt: base.add(const Duration(seconds: 10)),
                      text: 'hai',
                    ),
                    message(
                      'o3',
                      createdAt: base.add(const Duration(seconds: 20)),
                      text: 'ba',
                    ),
                  ])
                    MessageView(
                      message: entry,
                      busy: active,
                      streaming: false,
                      showTime: entry.info.id == 'o3',
                      now: _now,
                      timeZoneOffset: _offset,
                    ),
                  MessageView(
                    message: message(
                      'stream',
                      role: 'assistant',
                      createdAt: base.add(const Duration(minutes: 1)),
                      text: 'Đang stream',
                    ),
                    busy: active,
                    streaming: active,
                    now: _now,
                    timeZoneOffset: _offset,
                  ),
                  const SizedBox(key: ValueKey('below-rows'), height: 40),
                ],
              );
            },
          ),
        ),
      ),
    );
    final before = tester.getTopLeft(find.text('hai'));
    rebuild(() => active = false);
    await tester.pump();
    expect(tester.getTopLeft(find.text('hai')), before);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a streaming row reserves its clock slot, keeping layout still', (
    tester,
  ) async {
    var showTime = false;
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return Column(
                children: [
                  MessageView(
                    message: message(
                      'stream',
                      role: 'assistant',
                      text: 'Đang stream',
                    ),
                    busy: true,
                    streaming: true,
                    showTime: showTime,
                    now: _now,
                    timeZoneOffset: _offset,
                  ),
                  const SizedBox(key: ValueKey('below-stream'), height: 40),
                ],
              );
            },
          ),
        ),
      ),
    );
    final before = tester.getTopLeft(
      find.byKey(const ValueKey('below-stream')),
    );
    rebuild(() => showTime = true);
    await tester.pump();
    final after = tester.getTopLeft(find.byKey(const ValueKey('below-stream')));
    expect(after, before);
    expect(find.byType(ChatTimestamp), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
