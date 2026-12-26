import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show
        Dismissible,
        DismissDirection,
        Tooltip,
        Icons,
        PopupMenuButton,
        PopupMenuItem;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_failure.dart';
import '../../ui/shell/ui_preferences.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_page.dart';
import '../../ui/widgets/widgets.dart';
import '../lanes/lanes_controller.dart';
import '../settings/settings_controller.dart';
import '../terminal/terminal_controller.dart' show terminalLocation;
import 'server_profile.dart';
import 'server_repository.dart';

class ServerListScreen extends ConsumerStatefulWidget {
  const ServerListScreen({super.key});

  @override
  ConsumerState<ServerListScreen> createState() => _ServerListScreenState();
}

class _ServerListScreenState extends ConsumerState<ServerListScreen> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Widget _navigationButton(
    String label,
    IconData icon,
    VoidCallback onPressed,
  ) => Tooltip(
    message: label,
    child: Semantics(
      label: label,
      button: true,
      child: CupertinoButton(
        padding: EdgeInsets.zero,
        minimumSize: const Size(44, 44),
        onPressed: onPressed,
        child: Icon(icon, size: 24),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final servers = ref.watch(serverRepositoryProvider);
    final connections = ref.watch(connectionManagerProvider);
    final settings = ref.watch(settingsControllerProvider).asData?.value;
    final hintDismissed = ref.watch(backgroundHintDismissedProvider);
    final query = _search.text.trim().toLowerCase();
    final profiles = servers.asData?.value ?? <ServerProfile>[];
    final filtered = profiles.where((profile) {
      final lanes = ref.watch(visibleLanesProvider(profile.id));
      return query.isEmpty ||
          '${profile.name} ${profile.username}@${profile.host}'
              .toLowerCase()
              .contains(query) ||
          lanes.lanes.values.any(
            (lane) =>
                '${lane.title} ${lane.directory}'.toLowerCase().contains(query),
          );
    }).toList();
    bool active(ServerProfile profile) {
      final status = connections[profile.id]?.status ?? ConnectionStatus.idle;
      return status != ConnectionStatus.idle &&
          status != ConnectionStatus.failed;
    }

    final connected = filtered.where(active).toList();
    final disconnected = filtered.where((profile) => !active(profile)).toList();
    return GroupedPage(
      title: 'Connect',
      scrollKey: const PageStorageKey('servers-scroll'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _navigationButton(
            'Cài đặt',
            Icons.settings_outlined,
            () => context.push('/settings'),
          ),
          _navigationButton(
            'Thêm server',
            Icons.add,
            () => context.push('/servers/new'),
          ),
        ],
      ),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: CupertinoSearchTextField(
            key: const ValueKey('server-search'),
            controller: _search,
            placeholder: 'Tìm server',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: const Icon(Icons.cancel),
            onChanged: (_) => setState(() {}),
          ),
        ),
        if (servers.isLoading)
          const Padding(
            padding: EdgeInsets.all(32),
            child: CupertinoActivityIndicator(),
          ),
        if (servers.hasError)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                const Text('Không thể tải danh sách server.'),
                SecondaryButton(
                  onPressed: () => ref.invalidate(serverRepositoryProvider),
                  child: const Text('Thử lại'),
                ),
              ],
            ),
          ),
        if (servers.hasValue && profiles.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              'Chưa có server nào — bấm ＋ để thêm',
              textAlign: TextAlign.center,
            ),
          ),
        if (profiles.isNotEmpty && filtered.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Text('Không tìm thấy server hoặc lane.'),
          ),
        if (connected.isNotEmpty)
          GroupedSection(
            title: 'Đang kết nối',
            separatorInset: 64,
            children: [
              for (final profile in connected)
                _server(profile, connections[profile.id]!),
            ],
          ),
        if (disconnected.isNotEmpty)
          GroupedSection(
            title: 'Chưa kết nối',
            separatorInset: 64,
            children: [
              for (final profile in disconnected)
                _server(
                  profile,
                  connections[profile.id] ?? const ServerConnection(),
                ),
            ],
          ),
        if (settings != null &&
            !settings.keepBackgroundConnection &&
            hintDismissed.asData?.value == false)
          GroupedSection(
            children: [
              GroupedRow(
                icon: Icons.notifications_none,
                iconColor: IosColors.warningLabel,
                title: const Text(
                  'Nhận thông báo khi khoá máy',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Bật “Giữ kết nối khi chạy nền” để biết ngay khi agent xong, xin quyền hay hỏi bạn.',
                    ),
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      onPressed: () => context.push('/settings'),
                      child: const Text(
                        'Bật ngay',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                trailing: Semantics(
                  label: 'Ẩn gợi ý',
                  button: true,
                  child: CupertinoButton(
                    minimumSize: const Size(44, 44),
                    padding: EdgeInsets.zero,
                    onPressed: () async {
                      try {
                        await ref
                            .read(backgroundHintDismissedProvider.notifier)
                            .dismiss();
                      } catch (_) {
                        if (mounted) {
                          await _error('Không lưu được lựa chọn. Hãy thử lại.');
                        }
                      }
                    },
                    child: Icon(
                      Icons.close,
                      size: 14,
                      color: IosColors.resolve(
                        IosColors.secondaryLabel,
                        context,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        GroupedSection(
          title: 'Model & provider',
          children: [
            GroupedRow(
              icon: Icons.hub_outlined,
              title: const Text('Hồ sơ provider'),
              subtitle: const Text('Quản lý, cài hoặc gỡ provider trên server'),
              chevron: true,
              onTap: () => context.push('/providers'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _server(ServerProfile profile, ServerConnection connection) {
    final status = connection.status;
    final ready = status == ConnectionStatus.ready;
    final reconnecting = status == ConnectionStatus.reconnecting;
    final idle = status == ConnectionStatus.idle;
    final failed = status == ConnectionStatus.failed;
    final count = ref
        .watch(visibleLanesProvider(profile.id))
        .lanes
        .values
        .where((lane) => lane.needsAttention)
        .length;
    final color = ready
        ? IosColors.statusGreen
        : failed
        ? IosColors.destructive
        : idle
        ? IosColors.secondaryLabel
        : IosColors.warning;
    final label = ready
        ? 'Sẵn sàng'
        : failed
        ? 'Lỗi kết nối'
        : idle
        ? 'Chưa kết nối'
        : reconnecting
        ? 'Đang kết nối lại'
        : 'Đang kết nối';
    final address = '${profile.username}@${profile.host}:${profile.port}';
    return Dismissible(
      key: ValueKey(profile.id),
      background: _swipeBackground(
        'Sửa',
        Icons.edit_outlined,
        IosColors.accent,
        Alignment.centerLeft,
      ),
      secondaryBackground: _swipeBackground(
        'Xoá',
        Icons.delete_outline,
        IosColors.destructive,
        Alignment.centerRight,
      ),
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.startToEnd) {
          context.push('/servers/${Uri.encodeComponent(profile.id)}/edit');
        } else {
          await _confirmDelete(profile);
        }
        return false;
      },
      child: GroupedRow(
        icon: Icons.desktop_windows_outlined,
        iconColor: idle || failed ? IosColors.secondaryLabel : IosColors.accent,
        title: Row(
          children: [
            StatusDot(
              key: ValueKey('status-dot-${profile.id}'),
              iconKey: ValueKey('status-${profile.id}'),
              color: color,
              label: label,
              pulsing: reconnecting,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                profile.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (failed)
              Text(
                _shortError(connection.error),
                key: ValueKey('connection-error-${profile.id}'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: IosColors.resolve(IosColors.destructive, context),
                  fontWeight: FontWeight.w500,
                ),
              ),
            if (reconnecting) _RetrySubtitle(connection: connection),
            Text(
              '$address${ready && connection.version != null ? ' · opencode ${connection.version} · API ${connection.protocol.name}' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (count > 0) Pill(label: '$count cần bạn'),
            if ((idle || failed) && count == 0)
              Text(
                'Kết nối',
                style: TextStyle(
                  fontSize: 15,
                  color: IosColors.resolve(IosColors.accent, context),
                ),
              ),
            PopupMenuButton<String>(
              tooltip: 'Tùy chọn server',
              icon: const Icon(Icons.more_vert, size: 20),
              onSelected: (action) {
                final path = '/servers/${Uri.encodeComponent(profile.id)}';
                if (action == 'connection') {
                  context.go('$path?details=1');
                } else if (action == 'edit') {
                  context.push('$path/edit');
                } else if (action == 'terminal') {
                  context.push(terminalLocation(profile.id));
                }
              },
              itemBuilder: (context) => [
                if (ready)
                  const PopupMenuItem(
                    value: 'terminal',
                    child: Text('Terminal'),
                  ),
                const PopupMenuItem(
                  value: 'connection',
                  child: Text('Màn kết nối'),
                ),
                const PopupMenuItem(value: 'edit', child: Text('Sửa server')),
              ],
            ),
          ],
        ),
        chevron: false,
        onTap: () {
          final path = '/servers/${Uri.encodeComponent(profile.id)}';
          context.go(
            ready ? '/chat?serverId=${Uri.encodeComponent(profile.id)}' : path,
          );
        },
      ),
    );
  }

  String _shortError(ConnectionFailure? failure) => switch (failure?.code) {
    ConnectionErrorCode.authenticationFailed =>
      'Sai mật khẩu hoặc tên người dùng SSH',
    ConnectionErrorCode.hostUnreachable =>
      failure?.message ?? 'Không tới được server',
    ConnectionErrorCode.hostKeyRejected ||
    ConnectionErrorCode.hostKeyChanged => 'Host key bị từ chối',
    ConnectionErrorCode.opencodeMissing => 'Không tìm thấy opencode',
    ConnectionErrorCode.opencodeUnhealthy => 'opencode không phản hồi',
    _ => failure?.message ?? 'Kết nối thất bại',
  };

  Widget _swipeBackground(
    String label,
    IconData icon,
    Color color,
    Alignment alignment,
  ) => Container(
    color: IosColors.resolve(color, context),
    alignment: alignment,
    padding: const EdgeInsets.symmetric(horizontal: 24),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: CupertinoColors.white),
        Text(
          label,
          style: const TextStyle(color: CupertinoColors.white, fontSize: 13),
        ),
      ],
    ),
  );

  Future<void> _confirmDelete(ServerProfile profile) async {
    final confirmed = await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Xoá server?'),
        message: Text('Xoá “${profile.name}” và thông tin xác thực đã lưu?'),
        actions: [
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xoá'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(serverRepositoryProvider.notifier).delete(profile.id);
      await ref.read(connectionManagerProvider.notifier).disconnect(profile.id);
    } catch (_) {
      if (mounted) await _error('Không thể xoá server. Vui lòng thử lại.');
    }
  }

  Future<void> _error(String message) => showCupertinoDialog<void>(
    context: context,
    builder: (context) => CupertinoAlertDialog(
      content: Text(message),
      actions: [
        CupertinoDialogAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Đóng'),
        ),
      ],
    ),
  );
}

class _RetrySubtitle extends StatefulWidget {
  const _RetrySubtitle({required this.connection});
  final ServerConnection connection;
  @override
  State<_RetrySubtitle> createState() => _RetrySubtitleState();
}

class _RetrySubtitleState extends State<_RetrySubtitle> {
  late final Timer _clock;
  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _clock.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final connection = widget.connection;
    final seconds = connection.nextRetryAt
        ?.difference(DateTime.now())
        .inSeconds;
    return Text(
      'Đang kết nối lại… lần ${connection.reconnectAttempt}${seconds == null ? '' : ' · thử lại sau ${seconds.clamp(0, 999)} giây'}',
      style: TextStyle(
        color: IosColors.resolve(IosColors.warningLabel, context),
      ),
    );
  }
}
