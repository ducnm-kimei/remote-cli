import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons, Material, TextButton, Theme;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/semver.dart';
import 'bridge_connection_provider.dart';

/// Installed versus running opencode from whichever source observed it: the
/// SSH bootstrap on connect, or the bridge's periodic check (the only source
/// for a phone that reaches the server through a relay).
final opencodeUpdateProvider = Provider.family<OpencodeUpdateStatus?, String>((
  ref,
  serverId,
) {
  final direct = ref.watch(
    connectionManagerProvider.select(
      (states) => states[serverId]?.opencodeUpdate,
    ),
  );
  if (direct != null && direct.state != OpencodeUpdateState.unknown) {
    return direct;
  }
  return ref.watch(bridgeOpencodeUpdateProvider(serverId)).asData?.value;
});

String opencodeUpdateMessage(OpencodeUpdateStatus update) => update.upgrade
    ? 'opencode đã cập nhật ${update.running} → ${update.installed}, '
          'server vẫn chạy bản cũ.'
    : 'Server đang chạy opencode ${update.running}, khác bản file chạy '
          '${update.installed}.';

/// Shown on the server and lane screens while the server runs an opencode
/// that differs from the installed one. Restarting stops running sessions,
/// so the button always asks first.
class OpencodeUpdateBanner extends ConsumerStatefulWidget {
  const OpencodeUpdateBanner({super.key, required this.serverId});

  final String serverId;

  @override
  ConsumerState<OpencodeUpdateBanner> createState() =>
      _OpencodeUpdateBannerState();
}

class _OpencodeUpdateBannerState extends ConsumerState<OpencodeUpdateBanner> {
  bool _restarting = false;

  Future<void> _restart() async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Khởi động lại opencode?'),
        content: const Text(
          'Các phiên đang chạy trên server sẽ bị dừng. Server sẽ khởi động '
          'lại bằng bản opencode đang cài.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            key: const ValueKey('opencode-update-confirm'),
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Khởi động lại'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (ref.read(connectionManagerProvider.notifier).sshFor(widget.serverId) ==
        null) {
      await showCupertinoDialog<void>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          content: const Text(
            'Cần kết nối SSH tới server để khởi động lại opencode.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context),
              child: const Text('Đóng'),
            ),
          ],
        ),
      );
      return;
    }
    setState(() => _restarting = true);
    try {
      await ref
          .read(connectionManagerProvider.notifier)
          .restartOpencode(widget.serverId);
    } finally {
      if (mounted) setState(() => _restarting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final update = ref.watch(opencodeUpdateProvider(widget.serverId));
    if (update == null || !update.stale) return const SizedBox.shrink();
    return Material(
      key: ValueKey('opencode-update-${widget.serverId}'),
      color: Theme.of(context).colorScheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              opencodeUpdateMessage(update),
              key: ValueKey('opencode-update-message-${widget.serverId}'),
            ),
            TextButton.icon(
              key: ValueKey('opencode-update-restart-${widget.serverId}'),
              onPressed: _restarting ? null : _restart,
              icon: const Icon(Icons.restart_alt),
              label: Text(
                _restarting ? 'Đang khởi động lại…' : 'Khởi động lại ngay',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
