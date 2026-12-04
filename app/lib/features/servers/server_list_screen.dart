import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../lanes/lanes_controller.dart';
import 'server_profile.dart';
import 'server_repository.dart';

class ServerListScreen extends ConsumerWidget {
  const ServerListScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final servers = ref.watch(serverRepositoryProvider);
    final connections = ref.watch(connectionManagerProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Servers'),
        actions: [
          IconButton(
            tooltip: 'Cài đặt',
            onPressed: () => context.push('/settings'),
            icon: const Icon(Icons.settings_outlined),
          ),
          IconButton(
            tooltip: 'Thêm server',
            onPressed: () => context.push('/servers/new'),
            icon: const Icon(Icons.add),
          ),
          IconButton(
            tooltip: 'Hồ sơ provider',
            onPressed: () => context.push('/providers'),
            icon: const Icon(Icons.hub_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: servers.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, stackTrace) => Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Không thể tải danh sách server.'),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () => ref.invalidate(serverRepositoryProvider),
                    icon: const Icon(Icons.refresh),
                    label: const Text('Thử lại'),
                  ),
                ],
              ),
            ),
          ),
          data: (profiles) => profiles.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.dns_outlined,
                          size: 56,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'Chưa có server nào — bấm ＋ để thêm',
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                )
              : Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 840),
                    child: ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: profiles.length,
                      separatorBuilder: (context, index) =>
                          const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final profile = profiles[index];
                        final status =
                            connections[profile.id]?.status ??
                            ConnectionStatus.idle;
                        return Dismissible(
                          key: ValueKey(profile.id),
                          direction: DismissDirection.endToStart,
                          background: ColoredBox(
                            color: Theme.of(context).colorScheme.errorContainer,
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Icon(
                                  Icons.delete_outline,
                                  semanticLabel: 'Xoá server',
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onErrorContainer,
                                ),
                              ),
                            ),
                          ),
                          confirmDismiss: (_) =>
                              _confirmDelete(context, ref, profile),
                          child: ListTile(
                            leading: status == ConnectionStatus.reconnecting
                                ? ConnectionStatusDot(
                                    key: ValueKey('status-dot-${profile.id}'),
                                    iconKey: ValueKey('status-${profile.id}'),
                                  )
                                : Icon(
                                    Icons.circle,
                                    key: ValueKey('status-${profile.id}'),
                                    semanticLabel: switch (status) {
                                      ConnectionStatus.idle => 'Chưa kết nối',
                                      ConnectionStatus.ready => 'Sẵn sàng',
                                      ConnectionStatus.failed => 'Lỗi kết nối',
                                      _ => 'Đang kết nối',
                                    },
                                    size: 14,
                                    color: switch (status) {
                                      ConnectionStatus.idle => Colors.grey,
                                      ConnectionStatus.ready => Colors.green,
                                      ConnectionStatus.failed => Colors.red,
                                      _ => Colors.amber,
                                    },
                                  ),
                            title: Text(
                              profile.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '${profile.username}@${profile.host}:${profile.port}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Consumer(
                                  builder: (context, ref, _) {
                                    final laneState = ref.watch(
                                      lanesControllerProvider(profile.id),
                                    );
                                    final count = laneState.lanes.values
                                        .where((lane) => lane.needsAttention)
                                        .length;
                                    if (count == 0) {
                                      return const SizedBox.shrink();
                                    }
                                    return Text('⚠️/❓ $count lane cần chú ý');
                                  },
                                ),
                              ],
                            ),
                            trailing: PopupMenuButton<String>(
                              tooltip: 'Tuỳ chọn server',
                              icon: const Icon(Icons.more_horiz),
                              itemBuilder: (context) => const [
                                PopupMenuItem(
                                  value: 'edit',
                                  child: Text('Sửa server'),
                                ),
                                PopupMenuItem(
                                  value: 'profiles',
                                  child: Text('Hồ sơ provider'),
                                ),
                                PopupMenuItem(
                                  value: 'install',
                                  child: Text('Cài provider…'),
                                ),
                                PopupMenuItem(
                                  value: 'remove',
                                  child: Text('Gỡ provider…'),
                                ),
                              ],
                              onSelected: (action) {
                                if (action == 'edit') {
                                  context.push(
                                    '/servers/${Uri.encodeComponent(profile.id)}/edit',
                                  );
                                  return;
                                }
                                final query = <String, String>{
                                  'serverId': profile.id,
                                  if (action == 'install' || action == 'remove')
                                    'action': action,
                                };
                                context.push(
                                  Uri(
                                    path: '/providers',
                                    queryParameters: query,
                                  ).toString(),
                                );
                              },
                            ),
                            onTap: () => context.push(
                              '/servers/${Uri.encodeComponent(profile.id)}',
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Future<bool> _confirmDelete(
    BuildContext context,
    WidgetRef ref,
    ServerProfile profile,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Xoá server?'),
        content: Text('Xoá “${profile.name}” và thông tin xác thực đã lưu?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Xoá'),
          ),
        ],
      ),
    );

    if (confirmed != true || !context.mounted) return false;
    try {
      await ref.read(serverRepositoryProvider.notifier).delete(profile.id);
      await ref.read(connectionManagerProvider.notifier).disconnect(profile.id);
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Không thể xoá server. Vui lòng thử lại.'),
          ),
        );
      }
    }
    // Repository state removes the row after persistence succeeds.
    return false;
  }
}
