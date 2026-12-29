import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/semver.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/opencode_update_banner.dart';

import '../../core/bridge/bootstrap_test.dart' show FakeBridgeForwarder;
import '../../support/fake_connection_manager.dart';
import '../../support/fake_ssh.dart';

void main() {
  const serverId = 'mac';
  const screen = MaterialApp(
    home: Scaffold(body: OpencodeUpdateBanner(serverId: serverId)),
  );
  final restart = find.text('Khởi động lại ngay');

  testWidgets('a stale server asks before interrupting its running sessions', (
    tester,
  ) async {
    final manager = FakeConnectionManager({
      serverId: const ServerConnection(
        status: ConnectionStatus.ready,
        opencodeUpdate: OpencodeUpdateStatus(
          installed: '2.5.1',
          running: '1.19.6',
          state: OpencodeUpdateState.stale,
        ),
      ),
    })..sshConnections[serverId] = FakeSshConnection();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [connectionManagerProvider.overrideWith(() => manager)],
        child: screen,
      ),
    );

    expect(
      find.text('opencode đã cập nhật 1.19.6 → 2.5.1, server vẫn chạy bản cũ.'),
      findsOneWidget,
    );
    await tester.tap(restart);
    await tester.pumpAndSettle();
    expect(find.textContaining('Các phiên đang chạy'), findsOneWidget);
    expect(manager.restartCalls, isEmpty);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(manager.restartCalls, isEmpty);
    await tester.tap(restart);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('opencode-update-confirm')));
    await tester.pumpAndSettle();
    expect(manager.restartCalls, [serverId]);

    manager.emit(
      serverId,
      const ServerConnection(
        opencodeUpdate: OpencodeUpdateStatus(
          installed: '2.5.1',
          running: '2.5.1',
          state: OpencodeUpdateState.current,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(restart, findsNothing);
  });

  testWidgets('uses the bridge report when direct status is unavailable', (
    tester,
  ) async {
    final manager = FakeConnectionManager();
    final bridge = RcBridgeConnection(
      RcBridgeClient(baseUrl: Uri.parse('http://127.0.0.1:1'), password: ''),
      FakeBridgeForwarder(1),
      BridgeInfo.fromJson({
        'version': '1.0.0',
        'pid': 1,
        'backends': [],
        'opencode': {
          'installed': '2.5.1',
          'running': '1.19.6',
          'state': 'stale',
        },
      }),
    );
    addTearDown(bridge.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          bridgeTransportProvider(serverId).overrideWith((ref) async => bridge),
        ],
        child: screen,
      ),
    );
    await tester.pumpAndSettle();
    expect(restart, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
