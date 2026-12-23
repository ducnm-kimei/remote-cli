import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_bypass_bridge.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';

void main() {
  final toggle = find.byKey(const ValueKey('bypass-permissions'));
  final confirm = find.byKey(const ValueKey('bypass-permissions-confirm'));

  Future<void> open(WidgetTester tester, BypassBridgeClient? bridge) async {
    final server = testServer();
    final store = FakeSecureStore();
    store.values[ServerRepository.profilesKey] = jsonEncode([server.toJson()]);
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        bridgeTransportProvider(server.id).overrideWith(
          (ref) async => bridge?.connection,
        ),
      ],
    );
    addTearDown(container.dispose);
    // Wide enough that the test font does not overflow other settings rows.
    await pumpTestApp(
      tester,
      container,
      location: '/settings',
      size: const Size(600, 1000),
    );
    await tester.scrollUntilVisible(
      toggle,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
  }

  CupertinoSwitch control(WidgetTester tester) =>
      tester.widget<CupertinoSwitch>(toggle);

  testWidgets('enabling asks first, disabling does not', (tester) async {
    final bridge = BypassBridgeClient(false);
    await open(tester, bridge);
    expect(control(tester).value, isFalse);
    expect(
      find.text(
        'Claude, OpenCode, Antigravity, Codex và phiên con không hỏi xin quyền',
      ),
      findsOneWidget,
    );

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.textContaining('Codex chạy không sandbox'), findsOneWidget);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(bridge.writes, isEmpty);
    expect(control(tester).value, isFalse);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(bridge.writes, [true]);
    expect(control(tester).value, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(confirm, findsNothing);
    expect(bridge.writes, [true, false]);
    expect(control(tester).value, isFalse);
  });

  testWidgets('a failed write keeps the old value and says so', (tester) async {
    final bridge = BypassBridgeClient(true)..failWrites = true;
    await open(tester, bridge);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('Không lưu được cài đặt. Hãy thử lại.'), findsOneWidget);
    expect(control(tester).value, isTrue);
  });

  testWidgets('an older bridge disables the switch', (tester) async {
    await open(tester, BypassBridgeClient(null));
    expect(control(tester).onChanged, isNull);
    expect(find.text('Cần cập nhật bridge'), findsOneWidget);
  });

  testWidgets('a disconnected server disables the switch', (tester) async {
    await open(tester, null);
    expect(control(tester).onChanged, isNull);
    expect(find.text('Chưa kết nối'), findsOneWidget);
  });
}
