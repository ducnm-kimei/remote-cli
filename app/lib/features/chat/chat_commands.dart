enum ChatCommand { compact, clear }

class ParsedChatCommand {
  const ParsedChatCommand(this.command, {this.instructions = ''});

  final ChatCommand command;
  final String instructions;
}

class SlashCommandItem {
  const SlashCommandItem({
    required this.command,
    required this.description,
    this.kind = 'builtin',
    this.source = 'builtin',
  });

  factory SlashCommandItem.fromJson(Map<String, dynamic> json) =>
      SlashCommandItem(
        command: (json['command'] as String? ?? '').trim(),
        description: (json['description'] as String? ?? '').trim(),
        kind: (json['kind'] as String? ?? 'builtin').trim(),
        source: (json['source'] as String? ?? 'builtin').trim(),
      );

  final String command;
  final String description;
  final String kind;
  final String source;

  bool get isSkill => kind == 'skill';
}

const chatCommandHints = <({String command, String description})>[
  (command: '/compact', description: 'Nén context'),
  (command: '/clear', description: 'Phiên mới trống'),
];

List<SlashCommandItem> defaultSlashCommandsFor(String backend) {
  final extra = switch (backend) {
    'antigravity' => const [
      SlashCommandItem(command: '/plan', description: 'Lập kế hoạch chi tiết'),
      SlashCommandItem(
        command: '/goal',
        description: 'Chạy tới khi xong mục tiêu',
      ),
      SlashCommandItem(
        command: '/boost',
        description: 'Suy luận sâu & kiểm chứng kỹ',
      ),
      SlashCommandItem(
        command: '/grill-me',
        description: 'Phỏng vấn chốt thiết kế',
      ),
      SlashCommandItem(
        command: '/learn',
        description: 'Lưu bài học vào quy ước',
      ),
      SlashCommandItem(command: '/model', description: 'Đổi model phiên'),
    ],
    'claude' => const [
      SlashCommandItem(command: '/model', description: 'Đổi model phiên'),
      SlashCommandItem(command: '/cost', description: 'Xem chi phí & token'),
      SlashCommandItem(
        command: '/context',
        description: 'Xem mức dùng context',
      ),
      SlashCommandItem(command: '/review', description: 'Review code hiện tại'),
    ],
    'opencode' => const [
      SlashCommandItem(
        command: '/init',
        description: 'Khởi tạo cấu hình dự án',
      ),
      SlashCommandItem(
        command: '/undo',
        description: 'Hoàn tác thay đổi gần nhất',
      ),
      SlashCommandItem(
        command: '/redo',
        description: 'Làm lại thay đổi vừa hoàn tác',
      ),
      SlashCommandItem(command: '/models', description: 'Xem/đổi model'),
    ],
    'codex' => const [
      SlashCommandItem(command: '/model', description: 'Đổi model phiên'),
      SlashCommandItem(command: '/diff', description: 'Xem git diff hiện tại'),
      SlashCommandItem(command: '/review', description: 'Review thay đổi'),
    ],
    _ => const <SlashCommandItem>[],
  };
  return [
    for (final hint in chatCommandHints)
      SlashCommandItem(command: hint.command, description: hint.description),
    ...extra,
  ];
}

List<SlashCommandItem> filterSlashCommands(
  List<SlashCommandItem> all,
  String rawInput,
) {
  final trimmed = rawInput.trimLeft();
  if (!trimmed.startsWith('/') || trimmed.contains('\n')) return const [];
  // Only filter by the command token before the first space.
  final firstSpace = trimmed.indexOf(' ');
  if (firstSpace > 0) return const [];
  final query = trimmed.toLowerCase();
  if (query == '/') return all;
  final bare = query.substring(1);
  return [
    for (final item in all)
      if (item.command.toLowerCase().contains(bare) ||
          item.description.toLowerCase().contains(bare))
        item,
  ];
}

final _compactPattern = RegExp(
  r'^/compact(?:\s+(\S.*))?$',
  caseSensitive: false,
);
final _clearPattern = RegExp(r'^/clear$', caseSensitive: false);

/// Recognizes a whole-message slash command. Anything else, including code
/// blocks, multiline text and messages with attachments, must be sent normally.
ParsedChatCommand? parseChatCommand(String raw, {bool hasAttachments = false}) {
  if (hasAttachments) return null;
  final text = raw.trim();
  if (text.isEmpty) return null;
  if (text.contains('\n') || text.contains('```')) return null;
  final compact = _compactPattern.firstMatch(text);
  if (compact != null) {
    return ParsedChatCommand(
      ChatCommand.compact,
      instructions: compact.group(1)?.trim() ?? '',
    );
  }
  if (_clearPattern.hasMatch(text)) {
    return const ParsedChatCommand(ChatCommand.clear);
  }
  return null;
}
