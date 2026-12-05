import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/progress/progress_state.dart';

void main() {
  test('automatic stop adds a chat system line for its lane', () {
    final at = DateTime.utc(2026, 12, 5, 1);
    final event = OpencodeEvent(
      type: 'session.stale',
      receivedAt: at,
      properties: {'sessionID': 'lane', 'thresholdMinutes': 60},
    );
    final state = apply(apply(ChatState(sessionId: 'lane'), event), event);

    expect(state.timeline, hasLength(1));
    expect(state.timeline.single, isA<ProgressEntry>());
    expect(
      (state.timeline.single as ProgressEntry).text,
      '⏹ Đã tự dừng vì không phản hồi 60 phút.',
    );
    expect(state.progressEntries.single.at, at);
  });

  test('a stale stop for another lane does not appear in chat', () {
    final state = apply(
      ChatState(sessionId: 'current'),
      OpencodeEvent(
        type: 'session.stale',
        properties: {'sessionID': 'other', 'thresholdMinutes': 60},
      ),
    );

    expect(state.progressEntries, isEmpty);
  });
}
