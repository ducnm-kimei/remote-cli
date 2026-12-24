import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../features/lanes/session_preferences.dart';
import '../../features/servers/server_repository.dart';
import '../../features/usage/usage_repository.dart';
import '../theme/ios_theme.dart';
import '../widgets/grouped_page.dart';
import 'session_selection.dart';
import 'split_chat_pane.dart';
import 'host_key_prompt.dart';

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
            .watch(activeSessionsProvider(id))
            .where((lane) => lane.needsAttention)
            .length,
  );
});

class AppShell extends ConsumerWidget {
  const AppShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      HostKeyPrompt(child: _ShellLayout(navigationShell: navigationShell));
}

class _ShellLayout extends ConsumerWidget {
  const _ShellLayout({required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(waitingSessionCountProvider);
    void switchTab(int index) {
      FocusManager.instance.primaryFocus?.unfocus();
      if (index == 1) {
        final hasConnectedServer = ref
            .read(connectionManagerProvider)
            .values
            .any((connection) => connection.status == ConnectionStatus.ready);
        navigationShell.goBranch(index, initialLocation: hasConnectedServer);
        return;
      }
      navigationShell.goBranch(index);
      if (index == 2) {
        ref.read(usageRepositoryProvider.notifier).refresh();
      }
    }

    if (usesSplitLayout(context)) {
      return Row(
        key: const ValueKey('ipad-split-view'),
        children: [
          SizedBox(
            key: const ValueKey('ipad-sidebar'),
            width: 380,
            child: ColoredBox(
              color: IosColors.resolve(IosColors.groupedBackground, context),
              child: DefaultTextStyle(
                style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
                  color: IosColors.resolve(IosColors.label, context),
                ),
                child: Column(
                  children: [
                    SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                        child: SizedBox(
                          width: double.infinity,
                          child: CupertinoSlidingSegmentedControl<int>(
                            key: const ValueKey('ipad-tabs'),
                            groupValue: navigationShell.currentIndex,
                            children: {
                              0: const Text(
                                'Connect',
                                style: TextStyle(fontSize: 13),
                              ),
                              1: Semantics(
                                label: 'Chat, $count session đang chờ bạn',
                                child: Text(
                                  count > 0 ? 'Chat · $count' : 'Chat',
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                              2: const Text(
                                'Usage',
                                style: TextStyle(fontSize: 13),
                              ),
                              3: const Text(
                                'System',
                                style: TextStyle(fontSize: 13),
                              ),
                            },
                            onValueChanged: (index) {
                              if (index != null) switchTab(index);
                            },
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: MediaQuery.removePadding(
                        context: context,
                        removeTop: true,
                        child: navigationShell,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Container(
            width: 1 / MediaQuery.devicePixelRatioOf(context),
            color: IosColors.resolve(IosColors.separator, context),
          ),
          const Expanded(child: SplitChatPane(key: ValueKey('ipad-chat-pane'))),
        ],
      );
    }
    return Column(
      children: [
        Expanded(child: navigationShell),
        CupertinoTabBar(
          key: const ValueKey('main-tab-bar'),
          currentIndex: navigationShell.currentIndex,
          activeColor: IosColors.resolve(IosColors.accent, context),
          inactiveColor: IosColors.resolve(IosColors.secondaryLabel, context),
          onTap: switchTab,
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
            const BottomNavigationBarItem(
              icon: Icon(Icons.monitor_heart_outlined),
              label: 'System',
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
