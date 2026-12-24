import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show TextButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/bridge/models.dart';
import '../../ui/widgets/grouped_section.dart';
import '../handoff/account_handoff_models.dart';

String? claudeAccountUnavailable(BridgeAccount account) {
  if (account.hidden) return 'Tài khoản đã ẩn';
  if (account.loggedIn == null) return account.authStatusMessage;
  if (account.loggedIn == false) return 'Chưa đăng nhập';
  if (accountBlocked(account, DateTime.now())) {
    return account.limit?.resetsAt == null
        ? 'Đã hết limit; chưa rõ giờ reset'
        : 'limit đến ${handoffTime(account.limit!.resetsAt!)}';
  }
  return null;
}

BridgeAccount? selectedClaudeAccount(
  AsyncValue<List<BridgeAccount>> accounts, {
  String? selectedId,
  String? recentId,
}) {
  if (accounts.isLoading || accounts.hasError) return null;
  final available = (accounts.asData?.value ?? const <BridgeAccount>[]).where(
    (account) => claudeAccountUnavailable(account) == null,
  );
  if (selectedId != null) {
    return available.where((account) => account.id == selectedId).firstOrNull;
  }
  return available.where((account) => account.id == recentId).firstOrNull ??
      available.firstOrNull;
}

class ClaudeAccountPicker extends StatelessWidget {
  const ClaudeAccountPicker({
    super.key,
    required this.accounts,
    required this.selectedId,
    required this.onSelected,
    required this.onRetry,
    this.onRestart,
    this.enabled = true,
  });

  final AsyncValue<List<BridgeAccount>> accounts;
  final String? selectedId;
  final ValueChanged<String> onSelected;
  final VoidCallback onRetry;
  final VoidCallback? onRestart;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final rows = accounts.asData?.value.where((a) => !a.hidden).toList() ?? [];
    return GroupedSection(
      children: [
        if (accounts.isLoading)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Row(
              children: [
                CupertinoActivityIndicator(),
                SizedBox(width: 12),
                Expanded(child: Text('Đang tải tài khoản Claude…')),
              ],
            ),
          )
        else if (accounts.hasError)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  accounts.error is BridgeAccountLoadException
                      ? (accounts.error as BridgeAccountLoadException).message
                      : 'Không tải được tài khoản Claude. Hãy thử lại.',
                ),
                if (onRestart != null &&
                    accounts.error is BridgeAccountLoadException &&
                    (accounts.error as BridgeAccountLoadException).authRejected)
                  TextButton(
                    onPressed: onRestart,
                    child: const Text('Khởi động lại bridge'),
                  ),
              ],
            ),
          )
        else ...[
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Chưa có tài khoản Claude. Hãy thêm hoặc đăng nhập tài khoản trên máy này.',
              ),
            ),
          for (final account in rows)
            CupertinoButton(
              key: ValueKey('new-session-account-${account.id}'),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              onPressed: enabled && claudeAccountUnavailable(account) == null
                  ? () => onSelected(account.id)
                  : null,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(account.label),
                        Text(
                          [
                            ?account.email,
                            ?account.plan,
                            claudeAccountUnavailable(account) ?? 'Đã đăng nhập',
                          ].join(' · '),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  if (selectedId == account.id)
                    const Icon(CupertinoIcons.check_mark),
                ],
              ),
            ),
          if (selectedId != null &&
              selectedClaudeAccount(accounts, selectedId: selectedId) == null)
            const Padding(
              key: ValueKey('invalid-claude-account'),
              padding: EdgeInsets.all(16),
              child: Text(
                'Tài khoản đã chọn không còn sẵn sàng. Hãy chọn lại.',
              ),
            ),
          if (rows.isNotEmpty && selectedId == null)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Chưa có tài khoản sẵn sàng. Đăng nhập hoặc chờ reset rồi thử lại.',
              ),
            ),
        ],
        if (!accounts.isLoading)
          CupertinoButton(
            key: const ValueKey('retry-claude-accounts'),
            onPressed: enabled ? onRetry : null,
            child: const Text('Tải lại tài khoản'),
          ),
      ],
    );
  }
}
