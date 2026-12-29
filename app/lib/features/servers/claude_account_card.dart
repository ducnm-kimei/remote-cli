import 'package:flutter/material.dart';

import '../../core/bridge/models.dart';

enum ClaudeAccountAction { viewLimit, login, logout, hide, remove }

class ClaudeAccountCard extends StatelessWidget {
  const ClaudeAccountCard({
    super.key,
    required this.account,
    required this.lastVisible,
    required this.onLogin,
    required this.onLogout,
    required this.onHide,
    this.onViewLimit,
    this.onRemove,
    this.working = false,
    this.loginContent,
  });

  final BridgeAccount account;
  final bool lastVisible;
  final VoidCallback? onLogin;
  final VoidCallback? onLogout;
  final VoidCallback? onHide;
  final VoidCallback? onViewLimit;
  final VoidCallback? onRemove;
  final bool working;
  final Widget? loginContent;

  static Color avatarColor(String id) {
    final hash = id.codeUnits.fold(
      0,
      (hash, unit) => (hash * 31 + unit) & 0xffff,
    );
    return Colors.primaries[hash % Colors.primaries.length].shade700;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final blocked = account.limit?.blocked == true;
    final warning = account.limit?.warning == true;
    final reset = account.limit?.resetsAt?.toLocal();
    final time = reset == null
        ? null
        : '${reset.hour.toString().padLeft(2, '0')}:${reset.minute.toString().padLeft(2, '0')}';
    final status = blocked
        ? time == null
              ? 'Hết limit'
              : 'Hết limit đến $time'
        : warning
        ? 'Sắp hết limit'
        : account.loggedIn == true
        ? 'Đã đăng nhập'
        : account.loggedIn == false
        ? 'Cần đăng nhập'
        : 'Không xác định';
    final statusColor = blocked
        ? theme.colorScheme.error
        : warning
        ? Colors.orange.shade800
        : account.loggedIn == true
        ? Colors.green.shade700
        : account.loggedIn == false
        ? Colors.orange.shade800
        : theme.colorScheme.onSurfaceVariant;
    // A bridge that can force close leaves the actions usable while busy.
    final reason = account.busy && !account.forceClose
        ? 'Tài khoản đang có session chạy'
        : working
        ? 'Đang cập nhật tài khoản'
        : null;
    final closes = reason == null && account.busy
        ? 'Sẽ đóng session đang chạy'
        : null;
    final hideReason =
        reason ??
        (lastVisible ? 'Cần giữ ít nhất một tài khoản hiển thị' : null);
    final source = account.isDefault
        ? 'mặc định'
        : account.createdBy == 'alias'
        ? 'alias'
        : account.createdBy == 'app'
        ? 'tạo bởi app'
        : 'tự phát hiện';
    final plan = account.plan;
    final planLabel = plan == null || plan.isEmpty
        ? null
        : '${plan[0].toUpperCase()}${plan.substring(1)}';
    PopupMenuItem<ClaudeAccountAction> item(
      ClaudeAccountAction action,
      String title,
      String? disabledReason,
    ) => PopupMenuItem(
      value: action,
      enabled: disabledReason == null,
      height: 48,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title),
            if (disabledReason ??
                    (action == ClaudeAccountAction.viewLimit ? null : closes)
                case final note?)
              Text(note, style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
    return Card(
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: CircleAvatar(
                    radius: 24,
                    backgroundColor: avatarColor(account.id),
                    foregroundColor: Colors.white,
                    child: Text(
                      account.label.isEmpty
                          ? '?'
                          : account.label.characters.first.toUpperCase(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(account.label, style: theme.textTheme.titleMedium),
                      if (account.email case final email?)
                        Text(email, style: theme.textTheme.bodyMedium),
                      const SizedBox(height: 4),
                      Text(
                        '$source${account.sessionCount == null ? '' : ' · ${account.sessionCount} session'}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<ClaudeAccountAction>(
                  key: ValueKey('account-menu-${account.id}'),
                  tooltip: 'Quản lý tài khoản ${account.label}',
                  constraints: const BoxConstraints(
                    minWidth: 240,
                    maxWidth: 320,
                  ),
                  onSelected: (action) => switch (action) {
                    ClaudeAccountAction.viewLimit => onViewLimit?.call(),
                    ClaudeAccountAction.login => onLogin?.call(),
                    ClaudeAccountAction.logout => onLogout?.call(),
                    ClaudeAccountAction.hide => onHide?.call(),
                    ClaudeAccountAction.remove => onRemove?.call(),
                  },
                  itemBuilder: (_) => [
                    if (onViewLimit != null)
                      item(
                        ClaudeAccountAction.viewLimit,
                        'Xem giới hạn (Limit)',
                        null,
                      ),
                    item(
                      ClaudeAccountAction.login,
                      'Đăng nhập lại / Đổi tài khoản',
                      reason ?? (onLogin == null ? 'Cần kết nối SSH' : null),
                    ),
                    item(ClaudeAccountAction.logout, 'Đăng xuất', reason),
                    item(ClaudeAccountAction.hide, 'Ẩn khỏi app', hideReason),
                    if (account.forceClose &&
                        !account.isDefault &&
                        onRemove != null)
                      item(
                        ClaudeAccountAction.remove,
                        'Xoá tài khoản & alias',
                        hideReason,
                      ),
                  ],
                  icon: const Icon(Icons.more_vert),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Semantics(
                  label: '${account.label}: $status',
                  excludeSemantics: true,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: statusColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        status,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: statusColor,
                        ),
                      ),
                    ],
                  ),
                ),
                if (planLabel != null)
                  Chip(
                    label: Text(planLabel),
                    visualDensity: VisualDensity.compact,
                    side: BorderSide.none,
                  ),
              ],
            ),
            if (working) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(
                minHeight: 2,
                semanticsLabel: 'Đang cập nhật tài khoản',
              ),
            ],
            if (reason != null || account.busy) ...[
              const SizedBox(height: 8),
              Text(
                reason ?? 'Tài khoản đang có session chạy',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (account.loggedIn != true && loginContent == null)
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  key: ValueKey('account-login-${account.id}'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(44, 44),
                  ),
                  onPressed: reason == null ? onLogin : null,
                  icon: const Icon(Icons.login),
                  label: const Text('Đăng nhập'),
                ),
              ),
            ExpansionTile(
              key: ValueKey('account-details-${account.id}'),
              tilePadding: EdgeInsets.zero,
              title: const Text('Chi tiết tài khoản'),
              minTileHeight: 44,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: SelectableText(
                    account.configDir,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
            ?loginContent,
          ],
        ),
      ),
    );
  }
}
