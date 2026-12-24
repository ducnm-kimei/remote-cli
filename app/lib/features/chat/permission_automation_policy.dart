const autoMergeInstruction =
    'Người dùng đã đồng ý merge phần việc được giao sau khi các kiểm tra và '
    'review của project đều đạt. Hãy thực hiện trong phạm vi công việc được giao, '
    'không hỏi lại “có merge không?”. Vẫn phải tuân thủ các bước kiểm tra và review. '
    'Đồng ý này chỉ áp dụng cho session đã bật Auto merge, không kế thừa sang '
    'session mới, fork hoặc handoff.';

String promptWithAutoMerge(String text, {required bool enabled}) =>
    enabled ? '${text.trim()}\n\n$autoMergeInstruction'.trim() : text;

// Permission classification lives in the bridge. The app only submits the
// original tool/input to /automation/evaluate and displays its explanation.
const manualQuestionReason = 'cần bạn trả lời câu hỏi';

final _envAssignmentPattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=');
final _mergeCommandQuickPattern = RegExp(
  r'(^|[\s;&|])(git\s+.*\bmerge\b|gh\s+.*\bpr\s+merge\b|(\S*/)?scripts/ship\.sh\b)',
  caseSensitive: false,
);

/// Suggests a default allow-rule pattern (the first two words of [command],
/// stripping leading wrappers like `env`, `sudo`, `command`, `nice`, or `VAR=val`).
String? suggestedAllowPatternForCommand(String? command) {
  if (command == null) return null;
  final trimmed = command.trim();
  if (trimmed.isEmpty) return null;
  final tokens = trimmed
      .split(RegExp(r'\s+'))
      .where((token) => token.isNotEmpty)
      .toList();
  var idx = 0;
  while (idx < tokens.length) {
    final token = tokens[idx];
    if (_envAssignmentPattern.hasMatch(token)) {
      idx++;
      continue;
    }
    final base = token.split('/').last.toLowerCase();
    if (base == 'env' ||
        base == 'sudo' ||
        base == 'command' ||
        base == 'nice' ||
        base == 'time') {
      idx++;
      continue;
    }
    break;
  }
  if (idx >= tokens.length) return null;
  final rest = tokens.sublist(idx);
  if (rest.length == 1) return rest.first;
  if (rest[1].startsWith('-')) return rest.first;
  return '${rest[0]} ${rest[1]}';
}

/// True when the PermissionCard may offer "Luôn cho phép lệnh kiểu này".
/// Hidden for merge requests, requests blocked by an Always-Ask rule, or
/// non-command requests.
bool canOfferAlwaysAllowRule({
  required String? command,
  required String? automationReason,
}) {
  if (command == null || command.trim().isEmpty) return false;
  final reason = automationReason?.toLowerCase() ?? '';
  if (reason.contains('luôn hỏi')) return false;
  if (reason.contains('lệnh merge') || reason.contains('và merge')) {
    return false;
  }
  if (_mergeCommandQuickPattern.hasMatch(command)) return false;
  return suggestedAllowPatternForCommand(command) != null;
}
