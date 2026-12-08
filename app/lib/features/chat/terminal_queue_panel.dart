import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../../core/bridge/models.dart';
import '../../ui/theme/ios_theme.dart';

/// Pending terminal messages with the app's best guess at why they wait.
class TerminalQueuePanel extends StatelessWidget {
  const TerminalQueuePanel({
    super.key,
    required this.items,
    required this.reason,
    required this.onCancel,
  });

  final List<TerminalQueueItem> items;
  final String Function(TerminalQueueItem item) reason;
  final Future<void> Function(TerminalQueueItem item) onCancel;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('terminal-queue-panel'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      color: IosColors.resolve(IosColors.groupedBackground, context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            items.length == 1
                ? 'Tin đang chờ gửi'
                : '${items.length} tin đang chờ gửi',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          ),
          const SizedBox(height: 4),
          for (final item in items) _row(context, item),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, TerminalQueueItem item) => Row(
    key: ValueKey('queue-item-${item.id}'),
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              item.text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15),
            ),
            Text(
              reason(item),
              key: ValueKey('queue-reason-${item.id}'),
              style: TextStyle(
                fontSize: 12,
                color: IosColors.resolve(
                  item.state == TerminalQueueItemState.unknown ||
                          item.state == TerminalQueueItemState.failed
                      ? IosColors.warningLabel
                      : IosColors.secondaryLabel,
                  context,
                ),
              ),
            ),
          ],
        ),
      ),
      CupertinoButton(
        key: ValueKey('queue-cancel-${item.id}'),
        padding: EdgeInsets.zero,
        minimumSize: const Size(40, 40),
        onPressed: () => unawaited(onCancel(item)),
        child: const Icon(CupertinoIcons.xmark, size: 18),
      ),
    ],
  );
}

/// `now` can only stop a turn that already produced a reply or tool call, so
/// the copy never promises an immediate stop.
Future<bool> confirmSendNowInQueue(BuildContext context) async =>
    await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Dừng và gửi ngay?'),
        content: const Text(
          'App sẽ cố dừng lượt đang chạy rồi gửi tin. Chỉ dừng được khi lượt đã '
          'có câu trả lời hoặc lời gọi tool; lệnh đang dở có thể để file sửa '
          'dở dang. Nếu chưa dừng được, tin sẽ chờ đến khi terminal rảnh.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            key: const ValueKey('confirm-send-now'),
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Dừng và gửi'),
          ),
        ],
      ),
    ) ==
    true;

Future<bool> confirmCancelUncertainQueueItem(BuildContext context) async =>
    await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Huỷ tin chưa chắc đã giao?'),
        content: const Text(
          'App không xác nhận được tin này đã vào terminal. Huỷ sẽ xoá tin khỏi '
          'hàng đợi; hãy kiểm tra terminal trước. App không tự gửi lại.',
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
