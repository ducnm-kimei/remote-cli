import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/bridge/bootstrap.dart';
import '../../core/bridge/rc_bridge_client.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/storage/secure_store.dart';
import 'bridge_connection_provider.dart';

const bridgeKeychainWarning =
    'Bridge đang chạy ngoài phiên đăng nhập của macOS nên git/gh không đọc được '
    'token — hãy đăng nhập macOS trên máy này rồi bấm Khởi động lại bridge';

final bridgeKeychainProvider = Provider.family<bool?, String>(
  (ref, serverId) =>
      ref.watch(bridgeTransportProvider(serverId)).asData?.value?.keychain,
);

final restartBridgeProvider = Provider<Future<void> Function(String)>((ref) {
  final pending = <String, Future<void>>{};
  return (serverId) => pending[serverId] ??= () async {
    try {
      final ssh = ref.read(connectionManagerProvider.notifier).sshFor(serverId);
      if (ssh == null) {
        throw const RcBridgeException(
          'disconnected',
          'Hãy kết nối lại server trước khi khởi động lại bridge.',
        );
      }
      await RcBridgeBootstrap(
        ssh,
        secureStore: ref.read(secureStoreProvider),
        serverId: serverId,
      ).restartSafely();
      if (!ref.mounted) return;
      ref.invalidate(bridgeTransportProvider(serverId));
      await ref.read(bridgeTransportProvider(serverId).future);
    } finally {
      pending.remove(serverId);
    }
  }();
});

class BridgeKeychainWarning extends ConsumerStatefulWidget {
  const BridgeKeychainWarning({super.key, required this.serverId});

  final String serverId;

  @override
  ConsumerState<BridgeKeychainWarning> createState() =>
      _BridgeKeychainWarningState();
}

class _BridgeKeychainWarningState extends ConsumerState<BridgeKeychainWarning> {
  bool _restarting = false;
  String? _error;

  Future<void> _restart() async {
    setState(() {
      _restarting = true;
      _error = null;
    });
    try {
      await ref.read(restartBridgeProvider)(widget.serverId);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is RcBridgeException ? error.message : 'Không khởi động lại được bridge. Hãy kết nối lại server rồi thử lại.';
        });
      }
    } finally {
      if (mounted) setState(() => _restarting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(bridgeKeychainProvider(widget.serverId)) != false) {
      return const SizedBox.shrink();
    }
    return Material(
      color: Theme.of(context).colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(bridgeKeychainWarning),
            if (_error != null) Text(_error!),
            TextButton.icon(
              onPressed: _restarting ? null : _restart,
              icon: const Icon(Icons.restart_alt),
              label: Text(
                _restarting ? 'Đang khởi động lại…' : 'Khởi động lại bridge',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

const bridgeUnresponsiveMessage =
    'Bridge không phản hồi /info. Các lượt đang chạy sẽ bị cắt nếu bạn khởi động lại bridge.';

const bridgeAuthRejectedMessage = 'Bridge từ chối xác thực';

class BridgeUnresponsiveWarning extends ConsumerStatefulWidget {
  const BridgeUnresponsiveWarning({super.key, required this.serverId});

  final String serverId;

  @override
  ConsumerState<BridgeUnresponsiveWarning> createState() =>
      _BridgeUnresponsiveWarningState();
}

class _BridgeUnresponsiveWarningState
    extends ConsumerState<BridgeUnresponsiveWarning> {
  bool _restarting = false;
  String? _error;

  Future<void> _restart() async {
    setState(() {
      _restarting = true;
      _error = null;
    });
    try {
      await ref.read(restartBridgeProvider)(widget.serverId);
      if (mounted) {
        ref
            .read(bridgeUnresponsiveProvider(widget.serverId).notifier)
            .set(false);
        ref
            .read(bridgeAuthRejectedProvider(widget.serverId).notifier)
            .set(false);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is RcBridgeException ? error.message : 'Không khởi động lại được bridge. Hãy kết nối lại server rồi thử lại.';
        });
      }
    } finally {
      if (mounted) setState(() => _restarting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final unresponsive = ref.watch(bridgeUnresponsiveProvider(widget.serverId));
    final authRejected = ref.watch(bridgeAuthRejectedProvider(widget.serverId));
    if (!unresponsive && !authRejected) {
      return const SizedBox.shrink();
    }
    return Material(
      color: Theme.of(context).colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              authRejected
                  ? bridgeAuthRejectedMessage
                  : bridgeUnresponsiveMessage,
            ),
            if (_error != null) Text(_error!),
            TextButton.icon(
              onPressed: _restarting ? null : _restart,
              icon: const Icon(Icons.restart_alt),
              label: Text(
                _restarting ? 'Đang khởi động lại…' : 'Khởi động lại bridge',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
