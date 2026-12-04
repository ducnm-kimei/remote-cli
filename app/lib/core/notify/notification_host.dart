import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'notification_banner.dart';
import 'notification_coordinator.dart';

class NotificationHost extends ConsumerStatefulWidget {
  const NotificationHost({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<NotificationHost> createState() => _NotificationHostState();
}

class _NotificationHostState extends ConsumerState<NotificationHost>
    with WidgetsBindingObserver {
  late final OverlayEntry _bannerEntry;

  @override
  void initState() {
    super.initState();
    _bannerEntry = OverlayEntry(
      builder: (context) => Consumer(builder: _buildBanner),
    );
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final coordinator = ref.read(notificationCoordinatorProvider);
      coordinator.foreground =
          WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      unawaited(coordinator.start());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => ref
      .read(notificationCoordinatorProvider)
      .setForeground(state == AppLifecycleState.resumed);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _bannerEntry.remove();
    _bannerEntry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    textDirection: TextDirection.ltr,
    children: [
      widget.child,
      Positioned.fill(child: Overlay(initialEntries: [_bannerEntry])),
    ],
  );

  Widget _buildBanner(BuildContext context, WidgetRef ref, Widget? child) {
    final notice = ref.watch(notificationBannerProvider);
    if (notice == null) return const SizedBox.shrink();
    return Positioned(
      top: 0,
      left: 12,
      right: 12,
      child: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: NotificationBanner(
              notice: notice,
              onTap: () {
                if (notice.target case final target?) {
                  ref.read(notificationCoordinatorProvider).openLane(target);
                }
                ref.read(notificationBannerProvider.notifier).dismiss();
              },
              onDismiss: ref.read(notificationBannerProvider.notifier).dismiss,
            ),
          ),
        ),
      ),
    );
  }
}
