import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_diagnostics.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/lanes_screen.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../core/connection/connection_manager_test.dart' show FakeTunnel;
import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

class _HealthyChat extends FakeChatClient {
  int probes = 0;
  @override
  Future<OpencodeHealth> health() async {
    probes++;
    return const OpencodeHealth(healthy: true, version: '1.19.6');
  }
}

void main() {
  testWidgets(
    'SSE recovery and foreground/network wake preserve SSH, transcript and scroll',
    (tester) async {
      final client = _HealthyChat()
        ..history = List.generate(
          30,
          (i) =>
              textMessage('msg_$i', 'Tin $i\n${'nội dung\n' * 4}', created: i),
        );
      final ssh = FakeSshConnection();
      final connector = FakeSshConnector(ssh);
      final streams = <FakeSseClient>[];
      final logs = <String>[];
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          sshConnectorProvider.overrideWithValue(connector),
          connectionDiagnosticsProvider.overrideWithValue(logs.add),
          openOpencodeProvider.overrideWithValue(
            (ssh, {onStage, options}) async => OpencodeConnection(
              tunnel: FakeTunnel(),
              client: client,
              version: '1.19.6',
            ),
          ),
          bridgeBackendsProvider('server').overrideWith((ref) async => null),
          bridgeTransportProvider('server').overrideWith((ref) async => null),
          sseClientFactoryProvider.overrideWithValue((uri) {
            final stream = FakeSseClient(uri);
            streams.add(stream);
            return stream;
          }),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(id: 'server', hostKeyFingerprint: testFingerprint),
            secret: testPasswordSecret,
          );
      final manager = container.read(connectionManagerProvider.notifier);
      await manager.connect('server');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: LanesScreen(
              serverId: 'server',
              selectedSessionId: chatKey.sessionId,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      streams.single.emit(const OpencodeEvent(type: 'server.connected'));
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('chat-messages'));
      await tester.drag(list, const Offset(0, 500));
      await tester.pumpAndSettle();
      final scroll = tester.widget<ListView>(list).controller!;
      final offset = scroll.offset;
      final states = <bool>[];
      final subscription = container.listen(
        chatControllerProvider(chatKey),
        (_, next) => states.add(next.loading),
      );
      addTearDown(subscription.close);

      streams.single.onTransportFailure!();
      await tester.pump();
      expect(ssh.closed, isFalse);
      expect(
        container.read(connectionManagerProvider)['server']!.status,
        ConnectionStatus.ready,
      );
      expect(container.read(chatControllerProvider(chatKey)).connected, isTrue);
      expect(find.byKey(const ValueKey('chat-status-line')), findsOneWidget);
      expect(find.textContaining('luồng sự kiện'), findsNothing);
      expect(find.textContaining('Đang kết nối lại…'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(
        streams,
        hasLength(2),
        reason: '${logs.join('\n')} oldClosed=${streams.first.closed}',
      );
      streams.last.emit(const OpencodeEvent(type: 'server.connected'));
      await tester.pumpAndSettle();
      expect(states, isNot(contains(true)));
      expect(tester.widget<ListView>(list).controller, same(scroll));
      expect(scroll.offset, closeTo(offset, 2));
      expect(connector.calls, 2);

      // Foreground uses checkAllHealth, including waking an SSE backoff.
      streams.last.onTransportFailure!();
      await manager.checkAllHealth();
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(streams, hasLength(3));
      streams.last.emit(const OpencodeEvent(type: 'server.connected'));
      await tester.pumpAndSettle();
      streams.last.onTransportFailure!();
      manager.networkChanged([ConnectivityResult.wifi]);
      manager.networkChanged([ConnectivityResult.mobile]);
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(streams, hasLength(4));
      streams.last.emit(const OpencodeEvent(type: 'server.connected'));
      await tester.pumpAndSettle();
      // SSH still answers, so only the event stream is reopened.
      expect(connector.calls, 2);
      expect(ssh.closed, isFalse);
      expect(
        logs.any((line) => line.contains('step=ssh result=ok elapsedMs=')),
        isTrue,
      );
      expect(
        logs.any((line) => line.contains('step=sessions result=ok elapsedMs=')),
        isTrue,
      );
      expect(
        logs.any((line) => line.contains('step=probe.opencode result=ok')),
        isTrue,
      );
      await manager.disconnect('server');
      subscription.close();
      await tester.pumpWidget(const SizedBox());
      container.dispose();
      await tester.pump();
    },
  );
}
