import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../../core/bridge/models.dart';
import '../../ui/theme/ios_theme.dart';

/// A message waiting in the send queue, drawn inside the chat list like a user
/// message with a "Đang chờ" label and the actions that still make sense.
class QueuedMessageBubble extends StatelessWidget {
  const QueuedMessageBubble({
    super.key,
    required this.item,
    required this.reason,
    required this.onSendNow,
    required this.onCancel,
    required this.onRetry,
  });

  final TerminalQueueItem item;
  final String reason;
  final Future<void> Function(TerminalQueueItem item) onSendNow;
  final Future<void> Function(TerminalQueueItem item) onCancel;
  final Future<void> Function(TerminalQueueItem item) onRetry;

  @override
  Widget build(BuildContext context) {
    final state = item.state;
    final attention = state.needsAttention;
    final label = switch (state) {
      TerminalQueueItemState.queued => 'Đang chờ',
      TerminalQueueItemState.sending => 'Đang giao',
      TerminalQueueItemState.delivered => 'Đã giao',
      TerminalQueueItemState.unknown => 'Chưa rõ',
      TerminalQueueItemState.failed => 'Gửi lỗi',
    };
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * .86,
        ),
        child: Container(
          key: ValueKey('queue-item-${item.id}'),
          margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
          decoration: BoxDecoration(
            color: IosColors.resolve(IosColors.groupedBackground, context),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: IosColors.resolve(
                attention ? IosColors.warningLabel : IosColors.separator,
                context,
              ),
              width: attention ? 1 : .5,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (state == TerminalQueueItemState.sending ||
                      state == TerminalQueueItemState.queued) ...[
                    const Icon(CupertinoIcons.clock, size: 13),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    label,
                    key: ValueKey('queue-label-${item.id}'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: IosColors.resolve(
                        attention
                            ? IosColors.warningLabel
                            : IosColors.secondaryLabel,
                        context,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                item.text.isEmpty && item.attachments.isNotEmpty
                    ? '[${item.attachments.length} ảnh]'
                    : item.text,
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 16),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  reason,
                  key: ValueKey('queue-reason-${item.id}'),
                  style: TextStyle(
                    fontSize: 12,
                    color: IosColors.resolve(
                      attention
                          ? IosColors.warningLabel
                          : IosColors.secondaryLabel,
                      context,
                    ),
                  ),
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (state == TerminalQueueItemState.queued &&
                      item.mode != TerminalQueueMode.now)
                    _action(
                      key: 'queue-send-now-${item.id}',
                      label: 'Gửi ngay',
                      onPressed: () => onSendNow(item),
                    ),
                  if (state == TerminalQueueItemState.failed)
                    _action(
                      key: 'queue-retry-${item.id}',
                      label: 'Gửi lại',
                      onPressed: () => onRetry(item),
                    ),
                  if (state != TerminalQueueItemState.sending &&
                      state != TerminalQueueItemState.delivered)
                    _action(
                      key: 'queue-cancel-${item.id}',
                      label: 'Huỷ',
                      destructive: true,
                      onPressed: () => onCancel(item),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _action({
    required String key,
    required String label,
    required Future<void> Function() onPressed,
    bool destructive = false,
  }) => CupertinoButton(
    key: ValueKey(key),
    padding: const EdgeInsets.symmetric(horizontal: 12),
    minimumSize: const Size(44, 44),
    onPressed: () => unawaited(onPressed()),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 15,
        color: destructive ? CupertinoColors.destructiveRed : null,
      ),
    ),
  );
}

Future<bool> confirmCancelUncertainQueueItem(BuildContext context) async =>
    await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Huỷ tin chưa chắc đã giao?'),
        content: const Text(
          'App không xác nhận được tin này đã được giao. Huỷ sẽ xoá tin khỏi '
          'hàng đợi; hãy kiểm tra phiên trước. App không tự gửi lại.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Giữ'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Huỷ tin'),
          ),
        ],
      ),
    ) ==
    true;

/// Asked only when a turn is running: stopping it may cut a command short, and
/// the agent may not stop instantly.
Future<bool> confirmInterruptForSendNow(BuildContext context) async =>
    await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Dừng lượt đang chạy để gửi ngay?'),
        content: const Text(
          'Lượt hiện tại có thể bị dừng giữa chừng một lệnh. App sẽ gửi tin '
          'này ngay khi agent dừng; agent có thể cần vài giây để dừng.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Chờ'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Dừng và gửi'),
          ),
        ],
      ),
    ) ==
    true;
