import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/lanes/lanes_controller.dart';
import 'connection_manager.dart';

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
    if (!_disposed && state == AppLifecycleState.resumed) {
      unawaited(_manager.checkAllHealth());
    }
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _connections?.close();
    unawaited(_network?.cancel());
  }
}
