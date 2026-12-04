import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/ssh/host_key_policy.dart';

/// One consent queue on the root navigator, shared by every tab and route.
class HostKeyPrompt extends ConsumerStatefulWidget {
  const HostKeyPrompt({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<HostKeyPrompt> createState() => _HostKeyPromptState();
}

class _HostKeyPromptState extends ConsumerState<HostKeyPrompt> {
  final _shown = <String, HostKeyInfo>{};
  DialogRoute<bool>? _dialog;
  String? _serverId;
  HostKeyInfo? _key;
  bool _scheduled = false;
  late final ProviderSubscription<Map<String, ServerConnection>> _subscription;

  @override
  void initState() {
    super.initState();
    _subscription = ref.container.listen(
      connectionManagerProvider,
      (_, _) => _schedule(),
      fireImmediately: true,
    );
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) unawaited(_check());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _subscription.close();
    super.dispose();
  }

  bool _pending(ServerConnection? connection, HostKeyInfo? key) =>
      key != null &&
      connection?.status == ConnectionStatus.verifyingHostKey &&
      identical(connection?.hostKey, key);

  Future<void> _check() async {
    final connections = ref.read(connectionManagerProvider);
    _shown.removeWhere((id, key) => !_pending(connections[id], key));
    final dialog = _dialog;
    if (dialog != null) {
      if (!_pending(connections[_serverId], _key) && dialog.isActive) {
        dialog.navigator?.removeRoute(dialog);
      }
      return;
    }
    for (final entry in connections.entries) {
      final key = entry.value.hostKey;
      if (!_pending(entry.value, key) || identical(_shown[entry.key], key)) {
        continue;
      }
      _shown[entry.key] = key!;
      _serverId = entry.key;
      _key = key;
      final route = DialogRoute<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => PopScope(
          canPop: false,
          child: AlertDialog(
            title: const Text('Tin cậy host key?'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Host: ${key.host}:${key.port}'),
                  Text('Loại key: ${key.keyType}'),
                  const SizedBox(height: 12),
                  SelectableText(key.fingerprint),
                  const SizedBox(height: 12),
                  const Text(
                    'Chỉ tiếp tục nếu fingerprint này đúng với server của bạn.',
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Tin cậy & kết nối'),
              ),
            ],
          ),
        ),
      );
      _dialog = route;
      final accepted = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(route);
      if (!mounted) return;
      if (_pending(ref.read(connectionManagerProvider)[entry.key], key)) {
        ref
            .read(connectionManagerProvider.notifier)
            .answerHostKey(entry.key, key, accepted == true);
      }
      _dialog = null;
      _serverId = null;
      _key = null;
      _schedule();
      return;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
