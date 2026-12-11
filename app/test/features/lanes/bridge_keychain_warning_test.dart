import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/bridge_keychain_warning.dart';

import '../../core/bridge/bootstrap_test.dart' show FakeBridgeForwarder;

void main() {
  testWidgets(
    'warning appears only for explicit keychain:false and restart is actionable',
    (tester) async {
      for (final keychain in [null, true, false]) {
        final done = Completer<void>();
        var calls = 0;
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey(keychain),
            overrides: [
              bridgeTransportProvider('mac').overrideWith(
                (ref) async => RcBridgeConnection(
                  RcBridgeClient(
                    baseUrl: Uri.parse('http://127.0.0.1:1'),
                    password: 'test-only',
                  ),
                  FakeBridgeForwarder(1),
                  BridgeInfo.fromJson({
                    'version': '1.2.0',
                    'pid': 1,
                    'backends': [],
                  }),
                  keychain: keychain,
                ),
              ),
              restartBridgeProvider.overrideWithValue((serverId) {
                expect(serverId, 'mac');
                calls++;
                return done.future;
              }),
            ],
            child: const MaterialApp(
              home: Scaffold(body: BridgeKeychainWarning(serverId: 'mac')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(bridgeKeychainWarning),
          keychain == false ? findsOneWidget : findsNothing,
        );
        if (keychain == false) {
          await tester.tap(find.text('Khởi động lại bridge'));
          await tester.pump();
          expect(calls, 1);
          expect(find.text('Đang khởi động lại…'), findsOneWidget);
          expect(
            tester.widget<TextButton>(find.byType(TextButton)).onPressed,
            isNull,
          );
          done.complete();
          await tester.pumpAndSettle();
          expect(find.text('Khởi động lại bridge'), findsOneWidget);
        }
      }
    },
  );

  testWidgets('failed restart keeps the warning and offers retry', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bridgeKeychainProvider('mac').overrideWithValue(false),
          restartBridgeProvider.overrideWithValue((_) async {
            throw const RcBridgeException(
              'restart_failed',
              'Không dừng được bridge.',
            );
          }),
        ],
        child: const MaterialApp(
          home: Scaffold(body: BridgeKeychainWarning(serverId: 'mac')),
        ),
      ),
    );
    await tester.tap(find.text('Khởi động lại bridge'));
    await tester.pumpAndSettle();
    expect(find.text('Không dừng được bridge.'), findsOneWidget);
    expect(find.text(bridgeKeychainWarning), findsOneWidget);
    expect(
      tester.widget<TextButton>(find.byType(TextButton)).onPressed,
      isNotNull,
    );
  });

  testWidgets('bridge auth rejection shows the restart warning', (
    tester,
  ) async {
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        restartBridgeProvider.overrideWithValue((serverId) async {
          expect(serverId, 'mac');
          calls++;
        }),
      ],
    );
    addTearDown(container.dispose);
    container.read(bridgeAuthRejectedProvider('mac').notifier).set(true);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: BridgeUnresponsiveWarning(serverId: 'mac')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Bridge từ chối xác thực'), findsOneWidget);
    await tester.tap(find.text('Khởi động lại bridge'));
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('Bridge từ chối xác thực'), findsNothing);
  });
}
