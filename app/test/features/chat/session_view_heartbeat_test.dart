import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/features/chat/session_view_heartbeat.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

class _PresenceWire extends RcBridgeClient {
  _PresenceWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final requests = <String>[];
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    requests.add('$method $path');
    return {'ok': true};
  }
}

void main() {
  testWidgets(
    'presence sends on open and every two minutes only in visible foreground chat',
    (tester) async {
      final wire = _PresenceWire()..autoArchiveMinutes = 5;
      final client = BridgeSessionClient(
        wire,
        AgentBackendId.claude,
        BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
      );
      final container = ProviderContainer(
        overrides: [laneClientProvider('mac').overrideWithValue(client)],
      );
      final router = GoRouter(
        initialLocation: '/chat',
        routes: [
          ShellRoute(
            builder: (_, _, child) => SessionViewHeartbeat(
              serverId: 'mac',
              sessionId: 'claude:one',
              child: child,
            ),
            routes: [
              GoRoute(path: '/chat', builder: (_, _) => const SizedBox()),
              GoRoute(path: '/servers', builder: (_, _) => const SizedBox()),
            ],
          ),
        ],
      );
      addTearDown(() async {
        router.dispose();
        container.dispose();
        await wire.close();
      });
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: WidgetsApp.router(
            color: const Color(0xff000000),
            routerConfig: router,
          ),
        ),
      );
      await tester.pump();
      expect(wire.requests, ['POST /sessions/one/view']);
      await tester.pump(const Duration(minutes: 2));
      expect(wire.requests, hasLength(2));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 4));
      expect(wire.requests, hasLength(2));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(wire.requests, hasLength(3));
      router.go('/servers');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(minutes: 4));
      expect(wire.requests, hasLength(3));
      router.go('/chat');
      await tester.pumpAndSettle();
      expect(wire.requests, hasLength(4));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(minutes: 4));
      expect(wire.requests, hasLength(4));
    },
  );

  testWidgets(
    'old or disabled bridge sends no presence request, switching session sends once',
    (tester) async {
      final wire = _PresenceWire();
      final client = BridgeSessionClient(
        wire,
        AgentBackendId.claude,
        BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
      );
      final container = ProviderContainer(
        overrides: [laneClientProvider('mac').overrideWithValue(client)],
      );
      addTearDown(() async {
        container.dispose();
        await wire.close();
      });
      Future<void> show(String id) => tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: SessionViewHeartbeat(
              serverId: 'mac',
              sessionId: 'claude:$id',
              child: const SizedBox(),
            ),
          ),
        ),
      );
      await show('old');
      await tester.pump(const Duration(minutes: 2));
      expect(wire.requests, isEmpty);
      wire.autoArchiveMinutes = 0;
      await show('off');
      await tester.pump(const Duration(minutes: 2));
      expect(wire.requests, isEmpty);
      wire.autoArchiveMinutes = 5;
      await show('new');
      await tester.pump();
      expect(wire.requests, ['POST /sessions/new/view']);
      await show('another');
      await tester.pump();
      expect(wire.requests.last, 'POST /sessions/another/view');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
