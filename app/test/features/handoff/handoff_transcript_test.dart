import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/handoff/handoff_transcript.dart';

ChatMessage message(String role, List<Map<String, dynamic>> parts) =>
    ChatMessage(
      info: MessageInfo(id: 'm', sessionId: 's', role: role),
      parts: parts.map(ChatPart.new).toList(),
    );

void main() {
  test('text caps apply across all text parts within one message', () {
    final transcript = condenseTranscript([
      message('user', [
        {'type': 'text', 'text': 'a' * 3000},
        {'type': 'text', 'text': 'b' * 3000},
        {'type': 'text', 'text': 'discarded'},
      ]),
    ]);
    expect(transcript, '[user] ${'a' * 3000}\n[user] ${'b' * 1000}');
  });
  test('clips user/assistant text, ignores reasoning, compacts tool errors into one line', () {
    final text = condenseTranscript([
      message('user', [
        {'type': 'text', 'text': 'u' * 5000},
      ]),
      message('assistant', [
        {'type': 'text', 'text': 'a' * 1500},
        {'type': 'reasoning', 'text': 'private reasoning'},
        {
          'type': 'tool',
          'tool': 'bash',
          'state': {
            'status': 'error',
            'input': {'command': 'x\ny', 'description': 'ignored'},
            'error': 'e' * 500,
          },
        },
      ]),
    ]);
    final lines = text.split('\n');
    expect(lines[0], '[user] ${'u' * 4000}');
    expect(lines[1], '[assistant] ${'a' * 1200}');
    expect(lines[2], '[tool bash error] x y -> ERROR ${'e' * 300}');
    expect(lines.length, 3);
  });
  test('target priority and head/tail truncation stay within 60000 Unicode characters', () {
    final text = condenseTranscript([
      message('user', [
        {'type': 'text', 'text': 'BEGIN ${'😀' * 5000}'},
      ]),
      for (var i = 0; i < 100; i++)
        message('assistant', [
          {'type': 'text', 'text': 'middle $i ${'a' * 1500}'},
        ]),
      message('assistant', [
        {
          'type': 'tool',
          'tool': 'read',
          'state': {
            'status': 'completed',
            'input': {'filePath': 'END.dart', 'command': 'ignored'},
          },
        },
      ]),
    ]);
    expect(text.runes.length, 60000);
    expect(text, startsWith('[user] BEGIN'));
    expect(text, contains('lược bớt phần giữa'));
    expect(text, endsWith('[tool read completed] END.dart'));
    expect(
      fallbackHandoff(text).split('\n').skip(1).join('\n').runes.length,
      20000,
    );
  });
  test('display hides only the continuation preface', () {
    const upper =
        'Bạn đang TIẾP TỤC công việc dở từ phiên trước (old)\n'
        '## Bản tóm tắt\nbody';
    expect(handoffDisplayText(upper), '## Bản tóm tắt\nbody');
    const lower =
        'Bạn đang tiếp tục công việc từ lane trước (old) đã bị cắt.\n\n'
        '### Bản bàn giao\nsummary';
    expect(handoffDisplayText(lower), '### Bản bàn giao\nsummary');
    expect(handoffDisplayText('ordinary text'), 'ordinary text');
  });
  test('handoff is recognized separately from ordinary user text', () {
    final prompt = continuationPrompt('old', 'summary', pending: 'Continue');
    expect(
      isHandoffMessage(
        message('user', [
          {'type': 'text', 'text': prompt},
        ]),
      ),
      true,
    );
    expect(
      isHandoffMessage(
        message('assistant', [
          {'type': 'text', 'text': prompt},
        ]),
      ),
      false,
    );
    expect(prompt, contains('### Yêu cầu đang dở\nContinue'));
    expect(handoffSections, hasLength(7));
  });
}
