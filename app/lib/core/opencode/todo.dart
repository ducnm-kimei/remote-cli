import 'models.dart';

enum TodoStatus { pending, inProgress, completed, cancelled }

class OpencodeTodo {
  const OpencodeTodo({
    required this.content,
    this.status = TodoStatus.pending,
    this.priority = 'medium',
  });

  final String content;
  final TodoStatus status;
  final String priority;

  factory OpencodeTodo.fromJson(Map<String, dynamic> json) => OpencodeTodo(
    content: jsonString(json['content']) ?? '',
    status: switch (json['status']) {
      'in_progress' => TodoStatus.inProgress,
      'completed' => TodoStatus.completed,
      'cancelled' => TodoStatus.cancelled,
      _ => TodoStatus.pending,
    },
    priority: jsonString(json['priority']) ?? 'medium',
  );

  static List<OpencodeTodo> parse(Object? value) => value is List
      ? List.unmodifiable(
          value
              .whereType<Map>()
              .map((row) => OpencodeTodo.fromJson(jsonObject(row)))
              .where((todo) => todo.content.trim().isNotEmpty),
        )
      : const [];

  Map<String, dynamic> toJson() => {
    'content': content,
    'status': status == TodoStatus.inProgress ? 'in_progress' : status.name,
    'priority': priority,
  };
}
