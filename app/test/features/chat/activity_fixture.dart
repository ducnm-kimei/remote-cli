import 'package:remote_cli/core/opencode/chat_models.dart';

import '../../support/fake_chat.dart';

ChatPart activityPart(
  String id,
  String tool, {
  String messageId = 'a',
  String status = 'completed',
  Map<String, dynamic>? input,
  String output = 'Kiểm tra thành công.',
  Map<String, dynamic> metadata = const {},
}) => ChatPart({
  'id': id,
  'messageID': messageId,
  'sessionID': chatKey.sessionId,
  'type': 'tool',
  'tool': tool,
  'callID': 'call-$id',
  'state': {
    'status': status,
    'input': input ?? {'command': 'flutter test'},
    'output': output,
    'metadata': metadata,
    if (status == 'error') 'error': 'Lệnh thất bại.',
  },
});

ChatPart speechPart(String id, String text, {String messageId = 'a'}) =>
    ChatPart({
      'id': id,
      'messageID': messageId,
      'sessionID': chatKey.sessionId,
      'type': 'text',
      'text': text,
    });

ChatPart reasoningPart(String id, {String messageId = 'a'}) => ChatPart({
  'id': id,
  'messageID': messageId,
  'sessionID': chatKey.sessionId,
  'type': 'reasoning',
  'text': 'Tôi cần kiểm tra trạng thái lane trước khi sửa bộ đếm.',
  'time': {'start': 2, 'end': 3},
});

ChatMessage timelineMessage(
  String id,
  List<ChatPart> parts, {
  int created = 2,
  String? error,
}) => ChatMessage(
  info: MessageInfo(
    id: id,
    sessionId: chatKey.sessionId,
    role: 'assistant',
    createdAt: DateTime.fromMillisecondsSinceEpoch(created, isUtc: true),
    completedAt: DateTime.fromMillisecondsSinceEpoch(created + 1, isUtc: true),
    tokens: {'total': 120},
    cost: .002,
    error: error,
    model: chatModel,
  ),
  parts: parts,
);

List<ChatMessage> activityFixture() => [
  textMessage('user', 'Kiểm tra và sửa trạng thái của lane.', role: 'user'),
  timelineMessage('a', [
    speechPart('intro', 'Tôi sẽ kiểm tra trạng thái lane và sửa nguyên nhân.'),
    activityPart('read', 'read', input: {'filePath': 'lib/lane_state.dart'}),
    activityPart(
      'edit',
      'edit',
      input: {'filePath': 'lib/lane_state.dart'},
      metadata: {'diff': '-return busy;\n+return busy && !stale;'},
    ),
    reasoningPart('reason'),
  ]),
  timelineMessage('b', [
    speechPart(
      'comment',
      'Đã sửa điều kiện dừng. Tôi sẽ chạy lại kiểm thử.',
      messageId: 'b',
    ),
    activityPart(
      'test',
      'bash',
      messageId: 'b',
      input: {'command': 'flutter test'},
      output: '00:01 +24: All tests passed!',
    ),
  ], created: 4),
  timelineMessage('c', [
    speechPart(
      'report',
      '**Đã sửa trạng thái lane.**\n\n'
          '- Lane tự dừng khi hết thời gian chờ.\n'
          '- Cả 24 kiểm thử đều thành công.\n\n'
          'Bạn có thể tiếp tục gửi yêu cầu trong lane này.',
      messageId: 'c',
    ),
  ], created: 6),
];
