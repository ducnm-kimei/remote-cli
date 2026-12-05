import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/progress/progress_state.dart';

import '../../support/fake_chat.dart';
import 'activity_fixture.dart';

void main() {
  test(
    'three assistant messages form one ordered turn with two activity blocks',
    () {
      final timeline = AgentTimeline.build(activityFixture());
      expect(timeline.items.map((item) => item.runtimeType), [
        UserTimelineItem,
        SpeechBlock,
        ActivityBlock,
        SpeechBlock,
        ActivityBlock,
        SpeechBlock,
        TurnFooter,
      ]);
      final blocks = timeline.items.whereType<ActivityBlock>().toList();
      expect(blocks.map((block) => block.parts.length), [3, 1]);
      expect(
        timeline.items.whereType<SpeechBlock>().map((block) => block.part.id),
        ['intro', 'comment', 'report'],
      );
      expect(timeline.items.skip(1).map((item) => item.turnId).toSet(), {'a'});
      final footer = timeline.items.last as TurnFooter;
      expect(footer.tokens, 360);
      expect(footer.cost, closeTo(.006, .000001));
    },
  );

  test(
    'a user message closes the turn even when both turns contain only tools',
    () {
      final timeline = AgentTimeline.build([
        timelineMessage('a', [activityPart('one', 'bash')]),
        textMessage('u', 'Tiếp tục', role: 'user'),
        timelineMessage('b', [activityPart('two', 'bash', messageId: 'b')]),
      ]);
      expect(
        timeline.items.whereType<ActivityBlock>().map((block) => block.turnId),
        ['a', 'b'],
      );
      expect(timeline.items.whereType<TurnFooter>(), hasLength(2));
    },
  );

  test('requests, message errors and system lines split consecutive activities in place', () {
    final notice = ProgressEntry(text: '⏹ Đã tự dừng.', at: DateTime.utc(2026));
    final permission = chatPermission();
    final question = chatQuestion();
    final timeline = AgentTimeline.build(
      [
        timelineMessage('a', [
          activityPart('one', 'bash'),
          activityPart('two', 'read'),
          reasoningPart('reason'),
          activityPart('three', 'task'),
        ], error: 'Lỗi của message'),
        timelineMessage('b', [activityPart('four', 'bash', messageId: 'b')]),
      ],
      requests: [permission, question],
      progressEntries: [notice],
      requestAnchors: {
        permission.id: (messageId: 'a', partId: 'one'),
        question.id: (messageId: 'a', partId: 'reason'),
      },
      progressAnchors: {notice: (messageId: 'a', partId: 'two')},
    );
    expect(timeline.items.map((item) => item.runtimeType), [
      ActivityBlock,
      RequestTimelineItem,
      ActivityBlock,
      SystemTimelineItem,
      ActivityBlock,
      RequestTimelineItem,
      ActivityBlock,
      ErrorTimelineItem,
      ActivityBlock,
      TurnFooter,
    ]);
    expect(
      timeline.items.whereType<ActivityBlock>().every(
        (block) => block.parts.length == 1,
      ),
      isTrue,
    );
  });

  test(
    'SSE request uses its tool anchor and subsequent parts stay after the card',
    () {
      var state = ChatState(
        sessionId: chatKey.sessionId,
        messages: [
          timelineMessage('a', [activityPart('one', 'bash')]),
        ],
      );
      state = apply(
        state,
        chatEvent('permission.asked', {
          'id': 'permission',
          'permission': 'bash',
          'tool': {'messageID': 'a', 'callID': 'call-one'},
        }),
      );
      state = apply(
        state,
        chatEvent('message.part.updated', {
          'part': activityPart('two', 'bash').data,
        }),
      );
      expect(state.agentTimeline.items.map((item) => item.runtimeType), [
        ActivityBlock,
        RequestTimelineItem,
        ActivityBlock,
        TurnFooter,
      ]);
    },
  );

  test(
    'Vietnamese summaries count tool types, reasoning, retries and errors',
    () {
      expect(
        ActivitySummary(List.generate(4, (i) => activityPart('$i', 'bash')))
            .label,
        'Đã chạy 4 lệnh',
      );
      expect(
        ActivitySummary([
          for (var i = 0; i < 3; i++) activityPart('r$i', 'read'),
          for (var i = 0; i < 2; i++) activityPart('e$i', 'edit'),
          reasoningPart('reason'),
        ]).label,
        'Đã đọc 3 file, sửa 2 file',
      );
      expect(ActivitySummary([reasoningPart('reason')]).label, 'Đã suy nghĩ');
      expect(
        ActivitySummary([
          activityPart('search', 'grep'),
          activityPart('glob', 'glob'),
        ]).label,
        'Đã tìm 2 lần',
      );
      final summary = ActivitySummary([
        activityPart('bad', 'bash', status: 'error'),
        activityPart('r', 'read'),
        activityPart('e', 'edit'),
        reasoningPart('reason'),
      ]);
      expect(summary.errors, 1);
      expect(summary.label, 'Đã chạy 1 lệnh, đọc 1 file');
      final repaired = summary.change(
        activityPart('bad', 'bash', status: 'error'),
        activityPart('bad', 'bash'),
      );
      expect(repaired.errors, 0);
      expect(repaired.label, summary.label);
      expect(
        ActivitySummary([
          ChatPart({'type': 'retry'}),
        ]).label,
        'Đã thử lại 1 lần',
      );
      expect(
        ActivitySummary([activityPart('task', 'task')]).label,
        'Đã chạy 1 agent con',
      );
    },
  );

  test('300-tool block updates share unaffected rows, retain positions and avoid duplicate text', () {
    var state = ChatState(
      sessionId: chatKey.sessionId,
      messages: [
        timelineMessage('a', [
          speechPart('intro', 'Kiểm tra'),
          for (var i = 0; i < 300; i++) activityPart('tool-$i', 'bash'),
          speechPart('final', 'Hoàn'),
        ]),
      ],
    );
    final before = state.agentTimeline.items;
    state = apply(
      state,
      chatEvent('message.part.updated', {
        'part': activityPart('tool-150', 'bash', status: 'error').data,
      }),
    );
    final afterTool = state.agentTimeline.items;
    expect(afterTool.map((row) => row.id), before.map((row) => row.id));
    expect(afterTool[0], same(before[0]));
    expect(afterTool[2], same(before[2]));
    expect(afterTool[3], same(before[3]));
    expect((afterTool[1] as ActivityBlock).summary.errors, 1);
    state = apply(
      state,
      chatEvent('message.part.delta', {
        'messageID': 'a',
        'partID': 'final',
        'field': 'text',
        'delta': ' tất',
      }),
    );
    expect(state.agentTimeline.items[1], same(afterTool[1]));
    expect(state.agentTimeline.items[0], same(before[0]));
    for (var i = 0; i < 2; i++) {
      state = apply(
        state,
        chatEvent('message.part.updated', {
          'part': speechPart('final', 'Hoàn tất').data,
        }),
      );
    }
    expect((state.agentTimeline.items[2] as SpeechBlock).part.text, 'Hoàn tất');
    expect(state.agentTimeline.items.whereType<SpeechBlock>(), hasLength(2));
    expect(
      state.copyWith(status: 'busy').agentTimeline,
      same(state.agentTimeline),
    );
  });

  test('appending an activity only extends the last block', () {
    var state = ChatState(
      sessionId: chatKey.sessionId,
      messages: [
        timelineMessage('a', [
          speechPart('intro', 'Kiểm tra'),
          activityPart('one', 'bash'),
        ]),
      ],
    );
    final before = state.agentTimeline.items;
    state = apply(
      state,
      chatEvent('message.part.updated', {'part': reasoningPart('reason').data}),
    );
    expect(state.agentTimeline.items[0], same(before[0]));
    expect(state.agentTimeline.items.last, same(before.last));
    expect(state.agentTimeline.items[1].id, before[1].id);
    expect((state.agentTimeline.items[1] as ActivityBlock).parts, hasLength(2));
  });
}
