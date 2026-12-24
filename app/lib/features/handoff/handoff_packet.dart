import 'dart:convert';

import '../../core/opencode/opencode_client.dart';
import 'handoff_transcript.dart';

// Redact before clipping, persisting or sending any native OpenCode export.
String redactHandoff(String text) => text
    .replaceAll(
      RegExp(
        r'-----BEGIN [^-]*PRIVATE KEY-----[\s\S]*?-----END [^-]*PRIVATE KEY-----',
      ),
      '[đã ẩn khoá]',
    )
    .replaceAll(
      RegExp(r'Bearer\s+[^\s"\x27]+', caseSensitive: false),
      'Bearer [đã ẩn]',
    )
    .replaceAll(
      RegExp(r'\b(?:sk-|ghp_|github_pat_|xox[baprs]-)[A-Za-z0-9_\-]{8,}'),
      '[đã ẩn]',
    )
    .replaceAllMapped(
      RegExp(
        r'''(["']?(?:[\w-]*(?:api[_-]?key|token|secret|password|credential)[\w-]*)["']?\s*[:=]\s*)(?:"[^"\n]*"|'[^'\n]*'|[^\s,;\n}]+)''',
        caseSensitive: false,
      ),
      (m) => '${m[1]}[đã ẩn]',
    );

Object? _redactValue(Object? value) => switch (value) {
  String text => redactHandoff(text),
  Map values => <String, dynamic>{
    for (final entry in values.entries)
      if (entry.key is String)
        entry.key as String:
            RegExp(
              r'api.?key|token|secret|password|credential',
              caseSensitive: false,
            ).hasMatch(entry.key.toString())
            ? '[đã ẩn]'
            : _redactValue(entry.value),
  },
  List values => values.map(_redactValue).toList(),
  _ => value,
};

Map<String, dynamic> inheritHandoffAnchors(
  Map<String, dynamic> packet,
  Map<String, dynamic> prior, {
  required bool finished,
}) {
  if (prior.isEmpty) return packet;
  List<Object?> union(Object? before, Object? after) => {
    for (final value in [
      ...(before is List ? before : const []),
      ...(after is List ? after : const []),
    ])
      jsonEncode(value): value,
  }.values.toList();
  final anchors = <String, dynamic>{
    'goal': prior['goal'] ?? packet['goal'],
    'currentRequest':
        packet['currentRequest'] ?? (finished ? null : prior['currentRequest']),
    'constraints': union(prior['constraints'], packet['constraints']),
    'userTurns': union(prior['userTurns'], packet['userTurns']),
  };
  var prompt = packet['continuationPrompt'] as String;
  for (final section in {
    'Yêu cầu hiện tại': anchors['currentRequest'],
    'Ràng buộc': anchors['constraints'],
    'Mục tiêu ban đầu': anchors['goal'],
    '5 tin gần nhất': anchors['userTurns'],
  }.entries) {
    final pattern = RegExp(
      '^## ${RegExp.escape(section.key)}\\n'
      r'.*?(?=^## |(?![\s\S]))',
      multiLine: true,
      dotAll: true,
    );
    final value = '## ${section.key}\n${jsonEncode(section.value)}\n';
    prompt = pattern.hasMatch(prompt)
        ? prompt.replaceFirst(pattern, value)
        : '$prompt\n$value';
  }
  return {...packet, ...anchors, 'continuationPrompt': prompt};
}

Map<String, dynamic> nativeHandoffPacket({
  required OpencodeSession source,
  required List<ChatMessage> history,
  required String packetId,
  Map<String, dynamic> inherited = const {},
}) {
  final safe = history
      .map(
        (message) => ChatMessage(
          info: message.info,
          parts: [
            for (final part in message.parts)
              if (part.type != 'tool' ||
                  !RegExp(
                    r'(?:\.env\b|\.pem\b|id_rsa|credentials|secrets?\.)',
                    caseSensitive: false,
                  ).hasMatch(jsonEncode(part.data)))
                ChatPart(_redactValue(part.data) as Map<String, dynamic>)
              else
                ChatPart({
                  'type': 'text',
                  'text': '[Công cụ thao tác file bí mật: nội dung đã ẩn]',
                }),
          ],
        ),
      )
      .toList();
  final users = safe
      .where((m) => m.info.role == 'user' && !isHandoffMessage(m))
      .toList();
  final recent = users.reversed.take(5).toList().reversed.toList();
  final last = safe.lastOrNull;
  final unresolved = safe
      .expand((m) => m.parts)
      .any(
        (p) =>
            p.type == 'tool' &&
            !const {'completed', 'error'}.contains(p.toolStatus),
      );
  final current =
      last?.info.role == 'assistant' &&
          last?.info.completedAt != null &&
          last?.info.error == null &&
          !unresolved
      ? null
      : users.lastOrNull?.text;
  final constraints = users
      .where(
        (m) => RegExp(
          r'không|chỉ |phải |đừng|ràng buộc|never|must|only|do not',
          caseSensitive: false,
        ).hasMatch(m.text),
      )
      .map((m) => {'userTurnId': m.info.id, 'text': m.text})
      .toList();
  final transcript = condenseTranscript(safe);
  final anchors = <String, dynamic>{
    'goal': inherited['goal'] ?? users.firstOrNull?.text,
    'currentRequest':
        current ?? (users.isEmpty ? inherited['currentRequest'] : null),
    'userTurns': [
      ...?inherited['userTurns'] as List?,
      for (final m in recent) {'id': m.info.id, 'text': m.text},
    ],
    'constraints': [...?inherited['constraints'] as List?, ...constraints],
  };
  return {
    'packetId': packetId,
    ...anchors,
    'summary': fallbackHandoff(transcript),
    'continuationPrompt':
        'Bạn đang TIẾP TỤC công việc dở từ phiên trước (${source.id}).\n'
        'PHA 0 — chỉ đọc: đọc yêu cầu nguyên văn và ràng buộc dưới đây; đọc AGENTS.md/CLAUDE.md, '
        'đối chiếu git status và git diff --stat trong ${source.directory}. '
        'Chỉ xem khoảng 5 file liên quan, không đọc nguyên file lớn. '
        'Mọi tool thiếu kết quả đều chưa xác định; kiểm tra hiệu ứng thật trước khi lặp lại thao tác. '
        'Viết XÁC NHẬN HIỂU tối đa 12 dòng.\n'
        'PHA 1 — tự làm tiếp ngay đúng yêu cầu hiện tại. Tin nguyên văn và repo thật ưu tiên hơn tóm tắt. '
        'Nếu hết việc, chỉ trả XÁC NHẬN HIỂU rồi dừng. '
        'Nếu mơ hồ dẫn đến thao tác khó hoàn tác, hỏi người dùng.\n'
        '## Yêu cầu hiện tại\n${jsonEncode(anchors['currentRequest'])}\n'
        '## Ràng buộc\n${jsonEncode(anchors['constraints'])}\n'
        '## Mục tiêu ban đầu\n${jsonEncode(anchors['goal'])}\n'
        '## 5 tin gần nhất\n${jsonEncode(anchors['userTurns'])}\n'
        '## Trạng thái dở dang\n$transcript\n'
        '## Trạng thái repo\nCwd: ${source.directory}; chưa đo git, phải đối chiếu ở Pha 0.\n'
        '## Bản tóm tắt\n{{SUMMARY}}',
    'anchors': anchors,
    'summaryRequest': {
      'system': handoffSystem,
      'prompt': '$handoffPrompt$transcript',
    },
  };
}
