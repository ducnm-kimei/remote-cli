import 'dart:async';

import 'package:flutter/material.dart';

import '../../shared/delayed_notice.dart';

/// The one place a chat reports loading and connection trouble: a spinner
/// while work is in progress, and a retry button on the same row once it fails.
class ChatStatusLine extends StatefulWidget {
  const ChatStatusLine({
    super.key,
    required this.busy,
    required this.onRetry,
    this.error,
    this.busyLabel,
    this.noticeDelay,
    this.warning,
    this.onAutoRetry,
  });

  final bool busy;
  final String? error;

  /// Names what is being retried, next to the spinner.
  final String? busyLabel;
  final Duration? noticeDelay;

  /// Kept behind an icon: the bridge may still be acting on an old setting.
  final String? warning;
  final VoidCallback onRetry;

  /// Called with backoff while busy, for work nothing else retries.
  final VoidCallback? onAutoRetry;
  static const _backoff = [2, 5, 10, 30];

  /// Loading for this long counts as a failure.
  static const patience = Duration(seconds: 30);

  @override
  State<ChatStatusLine> createState() => _ChatStatusLineState();
}

class _ChatStatusLineState extends State<ChatStatusLine> {
  Timer? _timer;
  bool _overdue = false;
  Timer? _autoRetry;
  int _attempts = 0;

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
    if (widget.busy && widget.onAutoRetry != null) _scheduleAutoRetry();
    if (!widget.busy) {
      _autoRetry?.cancel();
      _autoRetry = null;
      _attempts = 0;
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

  void _scheduleAutoRetry() {
    const delays = ChatStatusLine._backoff;
    _autoRetry ??= Timer(
      Duration(
        seconds:
            delays[_attempts < delays.length ? _attempts : delays.length - 1],
      ),
      () {
        _autoRetry = null;
        if (!mounted || !widget.busy) return;
        _attempts++;
        widget.onAutoRetry?.call();
        _scheduleAutoRetry();
      },
    );
  }

  @override
  void dispose() {
    _autoRetry?.cancel();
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
    final message =
        widget.error ??
        (_overdue
            ? [?widget.busyLabel, 'Chưa kết nối được'].join(' · ')
            : null);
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
            Flexible(
              child: DelayedNotice(
                // Plain loading shows at once; a reconnect only if it lasts.
                delay:
                    widget.noticeDelay ??
                    (widget.busyLabel == null
                        ? Duration.zero
                        : reconnectNoticeDelay),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        semanticsLabel: 'Đang kết nối lại',
                      ),
                    ),
                    if (widget.busyLabel case final label?) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          '$label · Đang nối lại…',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ],
                ),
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
