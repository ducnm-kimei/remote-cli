import 'dart:async';

import 'package:flutter/material.dart';

/// The one place a chat reports loading and connection trouble: a spinner
/// while work is in progress, and a retry button on the same row once it fails.
class ChatStatusLine extends StatefulWidget {
  const ChatStatusLine({
    super.key,
    required this.busy,
    required this.onRetry,
    this.error,
    this.warning,
  });

  final bool busy;
  final String? error;

  /// Kept behind an icon: the bridge may still be acting on an old setting.
  final String? warning;
  final VoidCallback onRetry;

  /// Loading for this long counts as a failure.
  static const patience = Duration(seconds: 30);

  @override
  State<ChatStatusLine> createState() => _ChatStatusLineState();
}

class _ChatStatusLineState extends State<ChatStatusLine> {
  Timer? _timer;
  bool _overdue = false;

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void didUpdateWidget(ChatStatusLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    _watch();
  }

  void _watch() {
    if (!widget.busy) {
      _timer?.cancel();
      _timer = null;
      _overdue = false;
    } else if (!_overdue) {
      _timer ??= Timer(ChatStatusLine.patience, () {
        _timer = null;
        if (mounted) setState(() => _overdue = true);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _retry() {
    setState(() => _overdue = false);
    _watch();
    widget.onRetry();
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.error ?? (_overdue ? 'Chưa kết nối được' : null);
    final warning = widget.warning;
    if (!widget.busy && message == null && warning == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      key: const ValueKey('chat-status-line'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // A failure replaces the spinner; retries keep going underneath.
          if (widget.busy && message == null)
            const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                semanticsLabel: 'Đang kết nối lại',
              ),
            ),
          if (message != null) ...[
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                message,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            TextButton(
              key: const ValueKey('chat-reload'),
              onPressed: _retry,
              child: const Text('Thử lại'),
            ),
          ],
          if (warning != null)
            IconButton(
              key: const ValueKey('chat-status-warning'),
              tooltip: warning,
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.warning_amber_rounded,
                color: Colors.amber,
              ),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                  content: Text(warning),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Đóng'),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
