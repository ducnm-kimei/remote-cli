import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/lanes/lanes_controller.dart';
import 'connection_manager.dart';
import 'reconnect_history.dart';
import 'recovery_notice.dart';

final connectionRuntimeProvider = Provider<ConnectionRuntime>((ref) {
  final runtime = ConnectionRuntime(ref);
  ref.onDispose(runtime.dispose);
  runtime.start();
  return runtime;
});

// App lifetime monitoring also retains SSE for servers whose lanes are offscreen.
class ConnectionRuntime with WidgetsBindingObserver {
  ConnectionRuntime(this.ref);

  final Ref ref;
  StreamSubscription<Object?>? _network;
  ProviderSubscription<Map<String, ServerConnection>>? _connections;
  bool _disposed = false;
  DateTime? _pausedAt;

  ConnectionManager get _manager =>
      ref.read(connectionManagerProvider.notifier);

  void start() {
    WidgetsBinding.instance.addObserver(this);
    _network = ref
        .read(connectivityEventsProvider)
        .listen(_manager.networkChanged, onError: (Object _) {});
    _connections = ref.container.listen(connectionManagerProvider, (
      _,
      connections,
    ) {
      // Defer provider initialization outside the manager's notification stack.
      scheduleMicrotask(() {
        if (_disposed) return;
        for (final entry in connections.entries) {
          if (entry.value.status == ConnectionStatus.ready) {
            ref.read(lanesControllerProvider(entry.key));
          }
        }
      });
    }, fireImmediately: true);
    unawaited(_manager.autoConnectSavedServers());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _pausedAt ??= DateTime.now();
      ref.read(appForegroundProvider.notifier).set(false);
      return;
    }
    if (state == AppLifecycleState.resumed) {
      final pausedAt = _pausedAt;
      _pausedAt = null;
      ref.read(appForegroundProvider.notifier).set(true);
      ref.read(resumeGraceProvider.notifier).start();
      _manager.appResumed(
        pausedAt == null ? Duration.zero : DateTime.now().difference(pausedAt),
      );
      if (pausedAt != null &&
          DateTime.now().difference(pausedAt) >= const Duration(seconds: 5)) {
        unawaited(_resyncAfterResume());
      } else {
        unawaited(_manager.checkAllHealth());
      }
    }
  }

  Future<void> _resyncAfterResume() async {
    await _manager.resyncAll(reason: 'app_resumed');
    if (_disposed) return;
    final connections = ref.read(connectionManagerProvider);
    for (final entry in connections.entries) {
      if (entry.value.status == ConnectionStatus.ready) {
        unawaited(
          ref.read(lanesControllerProvider(entry.key).notifier).refresh(),
        );
      }
    }
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _connections?.close();
    unawaited(_network?.cancel());
  }
}
