import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/provider_activity.dart';
import 'provider_apply.dart';

final pendingProviderApplicationsProvider =
    NotifierProvider<
      PendingProviderApplications,
      Map<String, PendingProviderApplication>
    >(PendingProviderApplications.new);

class PendingProviderApplication {
  const PendingProviderApplication(this.changes, this.message);

  final List<ProviderChange> changes;
  final String message;
}

class PendingProviderApplications
    extends Notifier<Map<String, PendingProviderApplication>> {
  @override
  Map<String, PendingProviderApplication> build() => {};

  void record(String serverId, ProviderApplyResult result) {
    if (result.applied) {
      final remaining = [...?state[serverId]?.changes]
        ..removeWhere(
          (old) => result.changes.any(
            (change) =>
                change.providerKey == old.providerKey &&
                change.auth == old.auth,
          ),
        );
      if (remaining.isEmpty) {
        state = {...state}..remove(serverId);
      } else {
        state = {
          ...state,
          serverId: PendingProviderApplication(
            remaining,
            state[serverId]!.message,
          ),
        };
      }
    } else {
      _remember(serverId, result.changes, result.message);
    }
  }

  void failed(String serverId, ProviderApplyException error) =>
      _remember(serverId, error.changes, error.message);

  void _remember(
    String serverId,
    List<ProviderChange> changes,
    String message,
  ) {
    final merged = [...?state[serverId]?.changes]
      ..removeWhere(
        (old) => changes.any(
          (change) =>
              change.providerKey == old.providerKey && change.auth == old.auth,
        ),
      )
      ..addAll(changes);
    state = {...state, serverId: PendingProviderApplication(merged, message)};
  }
}

Future<bool> confirmProviderInterruption(
  BuildContext context,
  ProviderActivity activity,
) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Áp dụng và ngắt session?'),
        content: Text(
          '${activity.description}\n\n'
          '${activity.complete
              ? 'Áp dụng sẽ ngắt ${activity.count} session này.'
              : activity.count == 0
              ? 'Áp dụng có thể ngắt các session đang chạy chưa kiểm tra được.'
              : 'Áp dụng sẽ ngắt ít nhất ${activity.count} session đã xác định và có thể ngắt thêm các session chưa kiểm tra được.'} '
          'Bạn có muốn tiếp tục?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Để sau'),
          ),
          FilledButton(
            key: const ValueKey('provider-confirm-interruption'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              activity.complete
                  ? 'Ngắt ${activity.count} session và áp dụng'
                  : 'Chấp nhận ngắt session và áp dụng',
            ),
          ),
        ],
      ),
    ) ??
    false;

class ProviderApplyNotice extends ConsumerStatefulWidget {
  const ProviderApplyNotice({
    super.key,
    required this.serverId,
    this.enabled = true,
    this.onApplied,
  });

  final String serverId;
  final bool enabled;
  final Future<void> Function()? onApplied;

  @override
  ConsumerState<ProviderApplyNotice> createState() =>
      _ProviderApplyNoticeState();
}

class _ProviderApplyNoticeState extends ConsumerState<ProviderApplyNotice> {
  bool _applying = false;

  @override
  Widget build(BuildContext context) {
    final pending = ref.watch(
      pendingProviderApplicationsProvider,
    )[widget.serverId];
    if (pending == null) return const SizedBox.shrink();
    return Card(
      key: const ValueKey('provider-pending-application'),
      margin: const EdgeInsets.all(16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(pending.message),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('provider-apply-pending'),
                onPressed: _applying || !widget.enabled
                    ? null
                    : () => _apply(pending),
                child: Text(_applying ? 'Đang áp dụng…' : 'Áp dụng'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _apply(PendingProviderApplication pending) async {
    final serverId = widget.serverId;
    final manager = ref.read(connectionManagerProvider.notifier);
    final client = manager.clientFor(serverId);
    if (client == null) return;
    setState(() => _applying = true);
    final notifier = ref.read(pendingProviderApplicationsProvider.notifier);
    try {
      final result = await const ProviderApplier().apply(
        client: client,
        ssh: manager.sshFor(serverId),
        changes: pending.changes,
        confirmInterruption: (activity) async =>
            mounted && await confirmProviderInterruption(context, activity),
      );
      notifier.record(serverId, result);
      if (mounted && widget.serverId == serverId && result.applied) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(result.message)));
        await widget.onApplied?.call();
      }
    } on ProviderApplyException catch (error) {
      notifier.failed(serverId, error);
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }
}
