import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons, LinearProgressIndicator;

import '../../core/opencode/todo.dart';
import '../../ui/theme/ios_theme.dart';
import 'progress_state.dart';

class ProgressCard extends StatefulWidget {
  const ProgressCard({
    super.key,
    required this.progress,
    this.activity,
    this.busy = false,
  });

  final ProgressSnapshot progress;
  final String? activity;
  final bool busy;

  @override
  State<ProgressCard> createState() => _ProgressCardState();
}

class _ProgressCardState extends State<ProgressCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final progress = widget.progress;
    final hasTodos = progress.todos.isNotEmpty;
    if (!hasTodos && !widget.busy) return const SizedBox.shrink();
    final label = hasTodos
        ? progress.label
        : widget.activity ?? 'Đang xử lý yêu cầu…';
    final secondary = IosColors.resolve(IosColors.secondaryLabel, context);
    final accent = IosColors.resolve(
      progress.isComplete ? IosColors.success : IosColors.accent,
      context,
    );
    return Container(
      key: const ValueKey('progress-card'),
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 6),
      decoration: BoxDecoration(
        color: IosColors.resolve(IosColors.cell, context),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CupertinoButton(
            key: const ValueKey('progress-checklist-toggle'),
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            minimumSize: const Size(44, 44),
            onPressed: hasTodos
                ? () => setState(() => _expanded = !_expanded)
                : null,
            child: Row(
              children: [
                Icon(
                  progress.isComplete
                      ? Icons.check_circle_rounded
                      : Icons.checklist_rounded,
                  size: 20,
                  color: accent,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Tiến độ',
                        style: TextStyle(fontSize: 13, color: secondary),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: IosColors.resolve(IosColors.label, context),
                        ),
                      ),
                    ],
                  ),
                ),
                if (hasTodos) ...[
                  const SizedBox(width: 8),
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 14,
                    color: secondary,
                    semanticLabel: _expanded
                        ? 'Thu gọn checklist'
                        : 'Mở checklist',
                  ),
                ],
              ],
            ),
          ),
          if (hasTodos)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: progress.fraction,
                  minHeight: 3,
                  color: accent,
                  backgroundColor: IosColors.resolve(
                    IosColors.separator,
                    context,
                  ),
                  semanticsLabel:
                      'Đã xong ${progress.completed}/${progress.total} bước',
                ),
              ),
            ),
          if (hasTodos && _expanded)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .25,
              ),
              child: SingleChildScrollView(
                key: const ValueKey('progress-checklist'),
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                child: Column(
                  children: [
                    for (final todo in progress.todos) _TodoRow(todo: todo),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TodoRow extends StatelessWidget {
  const _TodoRow({required this.todo});
  final OpencodeTodo todo;

  @override
  Widget build(BuildContext context) {
    final (symbol, status, color) = switch (todo.status) {
      TodoStatus.completed => ('✓', 'Đã xong', IosColors.success),
      TodoStatus.inProgress => ('●', 'Đang làm', IosColors.accent),
      TodoStatus.pending => ('○', 'Đang chờ', IosColors.secondaryLabel),
      TodoStatus.cancelled => ('—', 'Đã huỷ', IosColors.secondaryLabel),
    };
    return Semantics(
      label: '$status: ${todo.content}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 24,
              child: Text(
                symbol,
                style: TextStyle(
                  fontSize: 15,
                  color: IosColors.resolve(color, context),
                ),
              ),
            ),
            Expanded(
              child: Text(
                todo.content,
                style: TextStyle(
                  fontSize: 14,
                  color: IosColors.resolve(
                    todo.status == TodoStatus.cancelled
                        ? IosColors.secondaryLabel
                        : IosColors.label,
                    context,
                  ),
                  decoration: todo.status == TodoStatus.cancelled
                      ? TextDecoration.lineThrough
                      : null,
                  fontWeight: todo.status == TodoStatus.inProgress
                      ? FontWeight.w600
                      : FontWeight.normal,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ProgressSystemLine extends StatelessWidget {
  const ProgressSystemLine({super.key, required this.entry});
  final ProgressEntry entry;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
    child: Text(
      entry.text,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 12,
        height: 1.4,
        color: IosColors.resolve(IosColors.secondaryLabel, context),
      ),
    ),
  );
}
