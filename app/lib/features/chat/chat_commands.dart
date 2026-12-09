enum ChatCommand { compact, clear }

class ParsedChatCommand {
  const ParsedChatCommand(this.command, {this.instructions = ''});

  final ChatCommand command;
  final String instructions;
}

const chatCommandHints = <({String command, String description})>[
  (command: '/compact', description: 'Nén context'),
  (command: '/clear', description: 'Phiên mới trống'),
];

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
