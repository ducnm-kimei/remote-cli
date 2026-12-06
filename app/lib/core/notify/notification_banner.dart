import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'notification_intent.dart';
import '../agents/cli_logo.dart';

class InAppNotice {
  const InAppNotice({
    required this.title,
    this.body = '',
    this.target,
    this.kind,
    this.requestId,
  });
  final String title;
  final String body;
  final NotificationPayload? target;
  final NotificationKind? kind;
  final String? requestId;

  factory InAppNotice.fromIntent(NotificationIntent intent) => InAppNotice(
    title: intent.title,
    body: intent.body,
    target: intent.target,
    kind: intent.kind,
    requestId: intent.requestId,
  );
}

final notificationBannerProvider =
    NotifierProvider<NotificationBannerController, InAppNotice?>(
      NotificationBannerController.new,
    );

class NotificationBannerController extends Notifier<InAppNotice?> {
  Timer? _timer;

  @override
  InAppNotice? build() {
    ref.onDispose(() => _timer?.cancel());
    return null;
  }

  void show(InAppNotice notice) {
    _timer?.cancel();
    state = notice;
    _timer = Timer(const Duration(seconds: 4), dismiss);
  }

  void dismiss() {
    _timer?.cancel();
    state = null;
  }
}

class NotificationBanner extends StatelessWidget {
  const NotificationBanner({
    super.key,
    required this.notice,
    required this.onTap,
    required this.onDismiss,
  });
  final InAppNotice notice;
  final VoidCallback onTap;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) => Material(
    elevation: 8,
    color: Theme.of(context).colorScheme.secondaryContainer,
    borderRadius: BorderRadius.circular(16),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
        child: Row(
          children: [
            if (notice.target case final target?) ...[
              CliLogo(target.backend, size: 28),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    notice.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  if (notice.body.isNotEmpty)
                    Text(
                      notice.body,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Đóng thông báo',
              onPressed: onDismiss,
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    ),
  );
}
