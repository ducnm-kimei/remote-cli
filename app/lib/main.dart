import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'router.dart';
import 'core/live_status/live_status_runtime.dart';
import 'core/notify/notification_host.dart';
import 'core/connection/connection_runtime.dart';
import 'ui/theme/ios_theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProviderScope(child: RemoteCliApp()));
}

class RemoteCliApp extends ConsumerWidget {
  const RemoteCliApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(connectionRuntimeProvider);
    ref.watch(liveStatusRuntimeProvider);
    return MaterialApp.router(
      title: 'Remote CLI',
      debugShowCheckedModeBanner: false,
      theme: IosTheme.material(Brightness.light),
      darkTheme: IosTheme.material(Brightness.dark),
      themeMode: ThemeMode.system,
      routerConfig: ref.watch(routerProvider),
      builder: (context, child) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTapDown: (_) => FocusManager.instance.primaryFocus?.unfocus(),
        child: NotificationHost(child: child ?? const SizedBox.shrink()),
      ),
    );
  }
}
