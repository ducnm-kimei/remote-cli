import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../core/opencode/todo.dart';

const progressSystemPrompt =
    'Với yêu cầu có từ 2 bước trở lên: dùng todowrite lập danh sách bước ngắn gọn bằng tiếng Việt ngay từ đầu, đánh dấu in_progress trước khi bắt đầu mỗi bước và completed ngay khi xong.';

class ProgressSnapshot {
  ProgressSnapshot(List<OpencodeTodo> todos) : todos = List.unmodifiable(todos);
  factory ProgressSnapshot.fromJson(Object? value) =>
      ProgressSnapshot(OpencodeTodo.parse(value));

  final List<OpencodeTodo> todos;
  List<OpencodeTodo> get active =>
      todos.where((todo) => todo.status != TodoStatus.cancelled).toList();
  int get total => active.length;
  int get completed =>
      active.where((todo) => todo.status == TodoStatus.completed).length;
  OpencodeTodo? get current =>
      active.where((todo) => todo.status == TodoStatus.inProgress).firstOrNull;
  int get step => current == null ? completed : active.indexOf(current!) + 1;
  double get fraction => total == 0 ? 0 : completed / total;
  bool get isComplete => total > 0 && completed == total;
  String? get activity =>
      current == null ? null : '$step/$total · ${current!.content}';
  String get label => current != null
      ? 'Bước $step/$total · ${current!.content}'
      : isComplete
      ? 'Đã xong $completed/$total bước'
      : total == 0
      ? 'Chưa có bước thực hiện'
      : 'Đã xong $completed/$total · Chờ bước tiếp theo';
}

class ProgressChange {
  ProgressChange.between(ProgressSnapshot before, this.after)
    : finished = _newlyFinished(before, after),
      started =
          after.current != null &&
          (before.current?.content != after.current?.content ||
              before.step != after.step ||
              before.total != after.total);

  final ProgressSnapshot after;
  final List<String> finished;
  final bool started;
  bool get reportable => started || finished.isNotEmpty;
  String get finishedLabel =>
      finished.isEmpty ? '' : '✓ Xong: ${finished.join(', ')}';
  String get nextLabel => after.current == null
      ? ''
      : '▶ Bước ${after.step}/${after.total}: ${after.current!.content}';
  String get line => [
    if (finishedLabel.isNotEmpty) finishedLabel,
    if (started && nextLabel.isNotEmpty) nextLabel,
  ].join(' · ');

  static List<String> _newlyFinished(
    ProgressSnapshot before,
    ProgressSnapshot after,
  ) {
    // Compare counts as servers may send duplicate todo contents without IDs.
    final counts = <String, int>{};
    for (final todo in before.todos.where(
      (todo) => todo.status == TodoStatus.completed,
    )) {
      counts.update(todo.content, (count) => count + 1, ifAbsent: () => 1);
    }
    final finished = <String>[];
    for (final todo in after.todos.where(
      (todo) => todo.status == TodoStatus.completed,
    )) {
      final count = counts[todo.content] ?? 0;
      if (count > 0) {
        counts[todo.content] = count - 1;
      } else {
        finished.add(todo.content);
      }
    }
    return finished;
  }
}

class ProgressEntry {
  const ProgressEntry({required this.text, required this.at});
  final String text;
  final DateTime at;
}

List<Object> progressTimeline(
  List<ChatMessage> messages,
  List<ProgressEntry> entries,
) {
  final result = <Object>[];
  var index = 0;
  for (final message in messages) {
    final at = message.info.createdAt;
    while (index < entries.length &&
        at != null &&
        entries[index].at.isBefore(at)) {
      result.add(entries[index++]);
    }
    result.add(message);
  }
  result.addAll(entries.skip(index));
  return result;
}

String? runningToolActivity(Iterable<ChatMessage> messages) {
  for (final message in messages.toList().reversed) {
    for (final part in message.parts.reversed) {
      if (part.type == 'tool' && part.toolStatus == 'running') {
        return toolActivity(part);
      }
    }
  }
  return null;
}

String toolActivity(ChatPart part) {
  final verb = switch (part.tool) {
    'bash' => 'Đang chạy',
    'edit' || 'apply_patch' => 'Đang sửa',
    'write' => 'Đang ghi',
    'read' => 'Đang đọc',
    'grep' || 'glob' => 'Đang tìm',
    _ => 'Đang làm',
  };
  final target =
      jsonString(part.input['filePath']) ??
      jsonString(part.input['command']) ??
      jsonString(part.toolState['title']);
  return target == null ? verb : '$verb: $target';
}
