import 'package:flutter/material.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../ui/theme/ios_theme.dart';
import 'message_time.dart';

/// A coding worker reported by the bridge as an in-chat progress card (task 157).
class WorkerTask {
  const WorkerTask({
    required this.id,
    required this.backend,
    required this.status,
    required this.title,
    this.done,
    this.total,
    this.sessionId,
    this.workerCount,
    this.finishedCount,
  });

  final String id;
  final AgentBackendId? backend;
  final String status;
  final String title;
  final int? done;
  final int? total;
  final String? sessionId;

  /// Workers folded into this one line (the bridge sends one card per opener).
  final int? workerCount;
  final int? finishedCount;

  bool get hasWorkerCount => workerCount != null && workerCount! > 1;

  String? get workerSummary => hasWorkerCount
      ? '${workerCount!} tiến trình · ${finishedCount ?? 0} hoàn tất'
      : null;

  bool get hasProgress => done != null && total != null && total! >= 1;

  /// Share of finished steps in [0, 1]; null while the CLI reports no steps.
  double? get fraction => hasProgress ? (done! / total!).clamp(0.0, 1.0) : null;

  String get statusLabel => switch (status) {
    'running' => 'Đang chạy',
    'waiting' => 'Đang chờ',
    'finished' => 'Hoàn tất',
    'failed' => 'Lỗi',
    'stopped' => 'Đã dừng',
    _ => 'Đang chạy',
  };

  static WorkerTask? fromPart(ChatPart part) {
    if (part.type != 'workerTask') return null;
    final data = jsonObject(part.data['workerTask']);
    final backend = AgentBackendId.parse(data['backend']);
    final id = jsonString(data['id']);
    if (id == null) return null;
    final progress = jsonObject(data['progress']);
    final done = progress['done'];
    final total = progress['total'];
    final workers = jsonObject(data['workers']);
    final workerCount = workers['total'];
    final finishedCount = workers['finished'];
    return WorkerTask(
      id: id,
      backend: backend,
      status: jsonString(data['status']) ?? 'running',
      title: jsonString(data['title']) ?? 'Tiến trình viết code',
      done: done is int ? done : null,
      total: total is int ? total : null,
      sessionId: jsonString(data['sessionId']),
      workerCount: workerCount is int ? workerCount : null,
      finishedCount: finishedCount is int ? finishedCount : null,
    );
  }

  static WorkerTask? fromMessage(ChatMessage message) {
    for (final part in message.parts) {
      final task = fromPart(part);
      if (task != null) return task;
    }
    return null;
  }
}

class WorkerTaskCard extends StatelessWidget {
  const WorkerTaskCard({
    super.key,
    required this.task,
    this.onOpen,
    this.timeLabel,
  });

  final WorkerTask task;
  final VoidCallback? onOpen;
  final String? timeLabel;

  @override
  Widget build(BuildContext context) {
    final secondary = IosColors.resolve(IosColors.secondaryLabel, context);
    final fraction = task.fraction;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Material(
        color: IosColors.resolve(IosColors.cell, context),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          key: const ValueKey('worker-task-card'),
          borderRadius: BorderRadius.circular(12),
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (task.backend case final backend?)
                  CliLogo(backend, size: 28)
                else
                  const Icon(
                    Icons.smart_toy_outlined,
                    key: ValueKey('cli-logo-unknown'),
                    size: 28,
                  ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              task.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            task.statusLabel,
                            key: const ValueKey('worker-task-status'),
                            style: TextStyle(fontSize: 13, color: secondary),
                          ),
                        ],
                      ),
                      if (task.workerSummary case final summary?) ...[
                        const SizedBox(height: 2),
                        Text(
                          summary,
                          key: const ValueKey('worker-task-workers'),
                          style: TextStyle(fontSize: 12, color: secondary),
                        ),
                      ],
                      if (timeLabel != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: ChatTimestamp(
                              key: const ValueKey('worker-task-time'),
                              label: timeLabel!,
                            ),
                          ),
                        ),
                      if (fraction != null) ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: LinearProgressIndicator(
                                key: const ValueKey('worker-task-bar'),
                                value: fraction,
                                minHeight: 6,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${task.done}/${task.total} · ${(fraction * 100).floor()}%',
                              key: const ValueKey('worker-task-count'),
                              style: TextStyle(fontSize: 12, color: secondary),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the worker's own chat, or says briefly why it cannot be opened.
void openWorkerTask(
  BuildContext context,
  WorkerTask task,
  void Function(WorkerTask task) open,
) {
  if (task.sessionId == null) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Không mở được phiên này: bridge không còn lịch sử.'),
        ),
      );
    return;
  }
  open(task);
}
