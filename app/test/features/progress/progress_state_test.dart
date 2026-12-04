import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/todo.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart' as chat;
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart' as lanes;
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/progress/progress_state.dart';

import '../../support/fake_chat.dart';

List<Map<String, dynamic>> plan(String first, String second) => [
  {'content': 'Viết model', 'status': first, 'priority': 'high'},
  {'content': 'Bỏ qua', 'status': 'cancelled', 'priority': 'low'},
  {'content': 'Viết test', 'status': second, 'priority': 'medium'},
];

void main() {
  test('empty, all cancelled, unknown fields/status and first in_progress', () {
    for (final todos in [
      null,
      [],
      [
        {'content': 'Huỷ', 'status': 'cancelled'},
      ],
    ]) {
      final progress = ProgressSnapshot.fromJson(todos);
      expect(progress.total, 0);
      expect(progress.fraction, 0);
      expect(progress.current, isNull);
      expect(progress.isComplete, false);
    }
    final progress = ProgressSnapshot.fromJson([
      ...plan('in_progress', 'in_progress'),
      {'content': 'Tương lai', 'status': 'new-status', 'future': 1},
      42,
      {'status': 'pending'},
    ]);
    expect(progress.total, 3);
    expect(progress.current!.content, 'Viết model');
    expect(progress.step, 1);
    expect(progress.todos.last.status, TodoStatus.pending);
    expect(progress.todos.first.priority, 'high');
    expect(progress.todos.first.toJson()['status'], 'in_progress');
  });

  test('cancelled steps excluded; completed fraction and ordinal step are distinct', () {
    final before = ProgressSnapshot.fromJson(plan('in_progress', 'pending'));
    final after = ProgressSnapshot.fromJson(plan('completed', 'in_progress'));
    expect(after.total, 2);
    expect(after.completed, 1);
    expect(after.fraction, .5);
    expect(after.activity, '2/2 · Viết test');
    expect(after.label, 'Bước 2/2 · Viết test');
    final change = ProgressChange.between(before, after);
    expect(change.line, '✓ Xong: Viết model · ▶ Bước 2/2: Viết test');
    expect(ProgressChange.between(after, after).reportable, false);
    final finished = ProgressSnapshot.fromJson(plan('completed', 'completed'));
    expect(finished.isComplete, true);
    expect(finished.fraction, 1);
    expect(ProgressChange.between(after, finished).line, '✓ Xong: Viết test');
  });

  test('duplicate contents count newly completed occurrences once', () {
    final before = ProgressSnapshot.fromJson([
      {'content': 'Test', 'status': 'completed'},
      {'content': 'Test', 'status': 'in_progress'},
    ]);
    final after = ProgressSnapshot.fromJson([
      {'content': 'Test', 'status': 'completed'},
      {'content': 'Test', 'status': 'completed'},
    ]);
    expect(ProgressChange.between(before, after).finished, ['Test']);
  });

  test(
    'timeline retains one system line per change across snapshot replay',
    () {
      final before = ChatState(
        sessionId: chatKey.sessionId,
        messages: [textMessage('u', 'Làm giúp mình', role: 'user', created: 1)],
        todos: plan('in_progress', 'pending'),
      );
      final event = chatEvent('todo.updated', {
        'todos': plan('completed', 'in_progress'),
      });
      final live = chat.apply(before, event);
      expect(live.progressEntries.single.text, contains('✓ Xong: Viết model'));
      expect(chat.apply(live, event).progressEntries.length, 1);
      final snapshot = before.copyWith(todos: plan('completed', 'in_progress'));
      final replayed = chat.replaySnapshot(snapshot, before, [event, event]);
      expect(replayed.progressEntries.length, 1);
      expect(replayed.progress.current!.content, 'Viết test');
      expect(replayed.timeline.first, isA<ChatMessage>());
      expect(replayed.timeline.last, isA<ProgressEntry>());
      expect(
        identical(
          chat.apply(live, chatEvent('todo.updated', {'todos': 42})),
          live,
        ),
        true,
      );
    },
  );

  test(
    'lane activity follows todo and is not overwritten by running tools',
    () {
      var state = LaneState(
        lanes: {chatLane.id: chatLane.copyWith(status: LaneStatus.busy)},
      );
      state = lanes.apply(
        state,
        chatEvent('todo.updated', {'todos': plan('completed', 'in_progress')}),
      );
      final tool = chatEvent('message.part.updated', {
        'part': {
          'sessionID': chatLane.id,
          'type': 'tool',
          'tool': 'bash',
          'state': {
            'status': 'running',
            'input': {'command': 'npm test'},
          },
        },
      });
      state = lanes.apply(state, tool);
      expect(state.lanes[chatLane.id]!.activity, '2/2 · Viết test');
      state = lanes.apply(
        state,
        chatEvent('todo.updated', {'todos': plan('completed', 'completed')}),
      );
      expect(state.lanes[chatLane.id]!.activity, isNull);
      state = lanes.apply(state, chatEvent('todo.updated', {'todos': []}));
      state = lanes.apply(state, tool);
      expect(state.lanes[chatLane.id]!.activity, 'Đang chạy: npm test');
      expect(
        toolActivity(
          ChatPart({
            'tool': 'edit',
            'state': {
              'input': {'filePath': 'src/auth.ts'},
            },
          }),
        ),
        'Đang sửa: src/auth.ts',
      );
    },
  );

  test('nested global and sync envelopes expose typed todo events', () {
    for (final payload in [
      {
        'type': 'todo.updated',
        'properties': {
          'sessionID': 'ses_1',
          'todos': plan('completed', 'in_progress'),
        },
      },
      {
        'type': 'sync',
        'syncEvent': {
          'type': 'todo.updated.1',
          'data': {
            'sessionID': 'ses_1',
            'todos': plan('completed', 'in_progress'),
          },
        },
      },
    ]) {
      final event = OpencodeEvent.fromJson({
        'directory': 'project',
        'payload': payload,
      });
      expect(event.sessionID, 'ses_1');
      expect(event.todos!.last.status, TodoStatus.inProgress);
    }
  });
}
