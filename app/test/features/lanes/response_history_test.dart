import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/opencode_v2_adapter.dart';
import 'package:remote_cli/features/lanes/assistant_response.dart';

void main() {
  ChatMessage answer({
    String text = 'Done',
    String finish = 'stop',
    Object? error,
    String role = 'assistant',
  }) => ChatMessage.fromJson({
    'info': {
      'id': 'answer',
      'role': role,
      'error': error,
      'time': {'completed': 1000},
    },
    'parts': [
      {'type': 'text', 'text': text},
      {'type': 'step-finish', 'reason': finish},
    ],
  });
  test('native v1 accepts terminal text and rejects pre-tool, reasoning, empty, aborted and errored answers', () {
    expect(responseFromHistory([answer()])?.at.millisecondsSinceEpoch, 1000);
    for (final row in [
      answer(text: ' \n '),
      answer(finish: 'tool-calls'),
      answer(finish: 'length'),
      answer(error: {'name': 'MessageAbortedError'}),
      answer(role: 'user'),
      ChatMessage.fromJson({
        'info': {
          'id': 'thought',
          'role': 'assistant',
          'finish': 'stop',
          'time': {'completed': 1000},
        },
        'parts': [
          {'type': 'reasoning', 'text': 'Thinking'},
        ],
      }),
    ]) {
      expect(responseFromHistory([row]), isNull);
    }
  });

  for (final outcome in ['succeeded', 'interrupted', 'failed']) {
    test('native v2 requires original execution outcome $outcome', () {
      final message = ChatMessage.fromJson(
        v2MessageJson({
          'id': 'answer',
          'type': 'assistant',
          'finish': 'stop',
          'time': {'created': 500, 'completed': 1000},
          'content': [
            {'type': 'text', 'text': 'Done'},
          ],
        }, 'session'),
      );
      expect(responseFromHistory([message], requireOutcome: true), isNull);
      final terminal = ChatMessage.fromJson(
        v2MessageJson({
          'id': 'terminal',
          'type': 'idle',
          'outcome': outcome,
        }, 'session'),
      );
      expect(
        responseFromHistory([message, terminal], requireOutcome: true)?.id,
        outcome == 'succeeded' ? 'answer' : null,
      );
    });
  }
}
