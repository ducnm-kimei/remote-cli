import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';

void main() {
  late FakeSecureStore store;
  late ProviderContainer container;
  late FakeConnectionManager manager;

  setUp(() {
    store = FakeSecureStore();
    manager = FakeConnectionManager();
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        connectionManagerProvider.overrideWith(() => manager),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> addServer() => container
      .read(serverRepositoryProvider.notifier)
      .save(testServer(), secret: testPasswordSecret);

  Future<void> swipeServer(WidgetTester tester) async {
    await tester.drag(find.byType(Dismissible), const Offset(-500, 0));
    await tester.pumpAndSettle();
  }

  testWidgets('list shows empty state then updates after adding a server', (
    tester,
  ) async {
    await pumpTestApp(tester, container);
    expect(find.text('Chưa có server nào — bấm ＋ để thêm'), findsOneWidget);
    await addServer();
    await tester.pumpAndSettle();

    expect(find.text('Chưa có server nào — bấm ＋ để thêm'), findsNothing);
    expect(find.text('Server thử nghiệm'), findsOneWidget);
    expect(find.text('test-user@test.example.com:22'), findsOneWidget);
  });

  testWidgets('add button opens the new server form', (tester) async {
    await pumpTestApp(tester, container);
    await tester.tap(find.byTooltip('Thêm server'));
    await tester.pumpAndSettle();

    expect(find.text('Thêm server'), findsOneWidget);
    expect(find.byKey(const ValueKey('server-name')), findsOneWidget);
  });

  testWidgets('tapping a server opens its connection screen', (tester) async {
    await addServer();
    await pumpTestApp(tester, container);
    await tester.tap(find.text('Server thử nghiệm'));
    await tester.pumpAndSettle();

    expect(find.text('Chưa kết nối server.'), findsOneWidget);
    expect(manager.connectCalls, [testServer().id]);
  });

  testWidgets('overflow menu opens the edit form', (tester) async {
    await addServer();
    await pumpTestApp(tester, container);
    await tester.tap(find.byTooltip('Tuỳ chọn server'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sửa server'));
    await tester.pumpAndSettle();
    expect(find.text('Sửa server'), findsOneWidget);
    expect(fieldText(tester, 'server-name'), 'Server thử nghiệm');
  });

  for (final entry in {
    ConnectionStatus.idle: Colors.grey,
    ConnectionStatus.connecting: Colors.amber,
    ConnectionStatus.ready: Colors.green,
    ConnectionStatus.failed: Colors.red,
  }.entries) {
    testWidgets('list dot reflects ${entry.key.name}', (tester) async {
      await addServer();
      await pumpTestApp(tester, container);
      manager.emit(testServer().id, ServerConnection(status: entry.key));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Icon>(find.byKey(ValueKey('status-${testServer().id}')))
            .color,
        entry.value,
      );
    });
  }

  testWidgets('canceling swipe deletion retains the profile and credentials', (
    tester,
  ) async {
    await addServer();
    await pumpTestApp(tester, container);
    await swipeServer(tester);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();

    expect(find.text('Server thử nghiệm'), findsOneWidget);
    expect(
      await container
          .read(serverRepositoryProvider.notifier)
          .get(testServer().id),
      isNotNull,
    );
    expect(
      store.values.containsKey(ServerRepository.secretKey(testServer().id)),
      isTrue,
    );
  });

  testWidgets('confirming swipe deletion removes the profile and credentials', (
    tester,
  ) async {
    await addServer();
    await pumpTestApp(tester, container);
    await swipeServer(tester);
    await tester.tap(find.text('Xoá'));
    await tester.pumpAndSettle();

    expect(find.text('Chưa có server nào — bấm ＋ để thêm'), findsOneWidget);
    expect(
      store.values.containsKey(ServerRepository.secretKey(testServer().id)),
      isFalse,
    );
    expect(tester.takeException(), isNull);
    expect(manager.disconnectCalls, [testServer().id]);
  });

  testWidgets('delete failure leaves the item and displays an error', (
    tester,
  ) async {
    await addServer();
    await pumpTestApp(tester, container);
    store.failNextDelete = true;
    await swipeServer(tester);
    await tester.tap(find.text('Xoá'));
    await tester.pumpAndSettle();

    expect(find.text('Server thử nghiệm'), findsOneWidget);
    expect(
      find.text('Không thể xoá server. Vui lòng thử lại.'),
      findsOneWidget,
    );
    expect(
      store.values.containsKey(ServerRepository.secretKey(testServer().id)),
      isTrue,
    );
  });

  testWidgets('loading failure shows a retry action and recovers', (
    tester,
  ) async {
    store.failReads = true;
    await pumpTestApp(tester, container);
    expect(find.text('Không thể tải danh sách server.'), findsOneWidget);
    store.failReads = false;
    await tester.tap(find.text('Thử lại'));
    await tester.pumpAndSettle();

    expect(find.text('Chưa có server nào — bấm ＋ để thêm'), findsOneWidget);
  });
}
