import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/worker_task_card.dart';

import '../../support/fake_chat.dart';

Map<String, dynamic> card({
  String id = 'worker:claude:a:agent-1',
  String backend = 'claude',
  String status = 'running',
  Map<String, int>? progress,
  String? sessionId,
  Map<String, int>? workers,
}) => {
  'id': id,
  'type': 'workerTask',
  'role': 'system',
  'backend': backend,
  'status': status,
  'progress': progress,
  'title': 'Tiến trình viết code',
  'startedAt': '2026-12-11T01:00:00Z',
  'updatedAt': '2026-12-11T01:05:00Z',
  'createdAt': '2026-12-11T01:00:00Z',
  'parts': <Object>[],
  'sessionId': sessionId,
  'workers': ?workers,
};

WorkerTask task({
  Map<String, int>? progress,
  String? sessionId,
  Map<String, int>? workers,
  String backend = 'claude',
}) {
  final message = BridgeMessage.fromJson(
    card(
      backend: backend,
      progress: progress,
      sessionId: sessionId,
      workers: workers,
    ),
  );
  final part = ChatPart({
    'id': 'worker',
    'messageID': message.id,
    'type': 'workerTask',
    'workerTask': message.workerTask,
  });
  return WorkerTask.fromPart(part)!;
}

Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  testWidgets('many workers fold into one line with a count', (tester) async {
    await tester.pumpWidget(
      host(
        WorkerTaskCard(
          task: task(
            progress: {'done': 5, 'total': 8},
            workers: {'total': 8, 'finished': 5, 'running': 3, 'failed': 0},
          ),
        ),
      ),
    );
    expect(find.text('8 tiến trình · 5 hoàn tất'), findsOneWidget);
    expect(find.text('5/8 · 62%'), findsOneWidget);
    expect(find.byKey(const ValueKey('worker-task-card')), findsOneWidget);
  });

  testWidgets('a single worker shows no count line', (tester) async {
    await tester.pumpWidget(
      host(
        WorkerTaskCard(
          task: task(workers: {'total': 1, 'finished': 0, 'running': 1}),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('worker-task-workers')), findsNothing);
  });

  testWidgets('progress 3/8 shows the bar, 3/8 and 37%', (tester) async {
    await tester.pumpWidget(
      host(WorkerTaskCard(task: task(progress: {'done': 3, 'total': 8}))),
    );
    expect(find.byKey(const ValueKey('worker-task-bar')), findsOneWidget);
    expect(find.text('3/8 · 37%'), findsOneWidget);
    expect(find.text('Đang chạy'), findsOneWidget);
    expect(find.byKey(const ValueKey('cli-logo-claude')), findsOneWidget);
  });

  testWidgets('no step list means no bar and no 0%', (tester) async {
    await tester.pumpWidget(host(WorkerTaskCard(task: task())));
    expect(find.byKey(const ValueKey('worker-task-bar')), findsNothing);
    expect(find.textContaining('%'), findsNothing);
    expect(find.text('Đang chạy'), findsOneWidget);
  });

  testWidgets('tapping opens the worker; a missing session shows a notice', (
    tester,
  ) async {
    final opened = <String>[];
    await tester.pumpWidget(
      host(
        Builder(
          builder: (context) => Column(
            children: [
              WorkerTaskCard(
                task: task(sessionId: 'claude:x'),
                onOpen: () => openWorkerTask(
                  context,
                  task(sessionId: 'claude:x'),
                  (value) => opened.add(value.sessionId!),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('worker-task-card')));
    expect(opened, ['claude:x']);

    await tester.pumpWidget(
      host(
        Builder(
          builder: (context) => WorkerTaskCard(
            task: task(),
            onOpen: () => openWorkerTask(
              context,
              task(),
              (value) => opened.add('unexpected'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('worker-task-card')));
    await tester.pump();
    expect(opened, ['claude:x']);
    expect(find.textContaining('Không mở được'), findsOneWidget);
  });

  test('card updates in place: same id keeps a single timeline entry', () {
    var state = ChatState(sessionId: chatKey.sessionId);
    ChatState push(Map<String, dynamic> value) {
      final message = BridgeMessage.fromJson(value);
      final info = {
        'id': message.id,
        'sessionID': chatKey.sessionId,
        'role': message.role,
        'time': {'created': message.createdAt.millisecondsSinceEpoch},
      };
      var next = apply(state, chatEvent('message.updated', {'info': info}));
      return apply(
        next,
        chatEvent('message.part.updated', {
          'part': {
            'id': 'worker',
            'messageID': message.id,
            'sessionID': chatKey.sessionId,
            'type': 'workerTask',
            'workerTask': message.workerTask,
          },
        }),
      );
    }

    state = push(card(progress: {'done': 1, 'total': 4}));
    state = push(card(progress: {'done': 3, 'total': 4}, status: 'finished'));
    expect(state.messages, hasLength(1));
    final timeline = AgentTimeline.build(state.messages);
    final cards = timeline.items.whereType<UserTimelineItem>().toList();
    expect(cards, hasLength(1));
    final value = WorkerTask.fromMessage(cards.single.message)!;
    expect(value.done, 3);
    expect(value.status, 'finished');
  });

  testWidgets('scroll offset survives an in-place card update', (tester) async {
    final controller = ScrollController();
    Widget list(WorkerTask value) => host(
      ListView(
        controller: controller,
        children: [
          for (var i = 0; i < 40; i++)
            SizedBox(height: 60, child: Text('row $i')),
          WorkerTaskCard(key: const ValueKey('c'), task: value),
        ],
      ),
    );
    await tester.pumpWidget(list(task(progress: {'done': 1, 'total': 4})));
    controller.jumpTo(300);
    await tester.pump();
    await tester.pumpWidget(list(task(progress: {'done': 2, 'total': 4})));
    await tester.pump();
    expect(controller.offset, 300);
  });

  testWidgets('opencode and Antigravity cards use their own logo', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(WorkerTaskCard(task: task(backend: 'opencode'))),
    );
    expect(find.byKey(const ValueKey('cli-logo-opencode')), findsOneWidget);
    expect(find.byKey(const ValueKey('worker-task-bar')), findsNothing);

    await tester.pumpWidget(
      host(
        WorkerTaskCard(
          task: task(backend: 'antigravity', progress: {'done': 2, 'total': 5}),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('cli-logo-antigravity')), findsOneWidget);
    expect(find.byKey(const ValueKey('worker-task-bar')), findsOneWidget);
    expect(find.text('2/5 · 40%'), findsOneWidget);
  });

  testWidgets('an unknown backend shows a generic logo without crashing', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(WorkerTaskCard(task: task(backend: 'future-cli'))),
    );
    expect(find.byKey(const ValueKey('cli-logo-unknown')), findsOneWidget);
    expect(find.byKey(const ValueKey('worker-task-card')), findsOneWidget);
  });

  test('old bridge messages are unaffected and legacy apps skip the card', () {
    final plain = BridgeMessage.fromJson({
      'id': 'm',
      'role': 'assistant',
      'createdAt': '2026-12-11T01:00:00Z',
      'parts': <Object>[],
    });
    expect(plain.workerTask, isNull);
    // A legacy parser sees role/createdAt/parts and no part: nothing to draw.
    final legacy = BridgeMessage.fromJson(card());
    expect(legacy.parts, isEmpty);
  });
}
