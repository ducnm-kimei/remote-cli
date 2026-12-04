import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../features/lanes/lanes_controller.dart';
import '../../features/servers/server_repository.dart';
import '../theme/ios_theme.dart';
import '../widgets/grouped_page.dart';

/// Count sessions, rather than individual questions or permission requests.
final waitingSessionCountProvider = Provider<int>((ref) {
  final servers = ref.watch(serverRepositoryProvider).asData?.value ?? [];
  final connections = ref.watch(connectionManagerProvider);
  final ids = {...servers.map((server) => server.id), ...connections.keys};
  return ids.fold(
    0,
    (count, id) =>
        count +
        ref
            .watch(visibleLanesProvider(id))
            .lanes
            .values
            .where((lane) => lane.needsAttention)
            .length,
  );
});

class AppShell extends ConsumerWidget {
  const AppShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(waitingSessionCountProvider);
    return Column(
      children: [
        Expanded(child: navigationShell),
        CupertinoTabBar(
          key: const ValueKey('main-tab-bar'),
          currentIndex: navigationShell.currentIndex,
          activeColor: IosColors.resolve(IosColors.accent, context),
          inactiveColor: IosColors.resolve(IosColors.secondaryLabel, context),
          onTap: (index) => navigationShell.goBranch(index),
          items: [
            const BottomNavigationBarItem(
              icon: Icon(Icons.desktop_windows_outlined),
              label: 'Connect',
            ),
            BottomNavigationBarItem(
              icon: Stack(
                clipBehavior: Clip.none,
                children: [
                  const Icon(Icons.chat_bubble_outline),
                  if (count > 0)
                    Positioned(
                      top: -5,
                      right: -12,
                      child: Semantics(
                        label: '$count session đang chờ bạn',
                        child: Container(
                          key: const ValueKey('chat-tab-badge'),
                          constraints: const BoxConstraints(
                            minWidth: 18,
                            minHeight: 18,
                          ),
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          decoration: BoxDecoration(
                            color: IosColors.destructive.color,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            count > 99 ? '99+' : '$count',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: CupertinoColors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              label: 'Chat',
            ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.bar_chart_outlined),
              label: 'Usage',
            ),
          ],
        ),
      ],
    );
  }
}

class ChatTabPlaceholder extends StatelessWidget {
  const ChatTabPlaceholder({super.key});

  @override
  Widget build(BuildContext context) => const GroupedPage(
    title: 'Chat',
    children: [
      Padding(
        padding: EdgeInsets.all(32),
        child: Text('Chọn một server ở tab Connect để xem các lane.'),
      ),
    ],
  );
}

class UsagePlaceholder extends StatelessWidget {
  const UsagePlaceholder({super.key});

  @override
  Widget build(BuildContext context) => const GroupedPage(
    title: 'Usage',
    children: [Padding(padding: EdgeInsets.all(32), child: Text('Đang làm'))],
  );
}
