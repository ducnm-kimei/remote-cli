import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show PopupMenuButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';
import 'package:remote_cli/ui/widgets/status_dot.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/router.dart';
import 'package:remote_cli/features/terminal/terminal_screen.dart';
import 'package:remote_cli/features/servers/connection_screen.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_terminal.dart';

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
        connectivityEventsProvider.overrideWithValue(const Stream.empty()),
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

  for (final status in [
    ConnectionStatus.idle,
    ConnectionStatus.ready,
    ConnectionStatus.reconnecting,
    ConnectionStatus.failed,
  ]) {
    testWidgets('terminal menu is available only when ready: ${status.name}', (
      tester,
    ) async {
      await addServer();
      await pumpTestApp(tester, container);
      manager.emit(testServer().id, ServerConnection(status: status));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('Terminal'),
        status == ConnectionStatus.ready ? findsOneWidget : findsNothing,
      );
      if (status == ConnectionStatus.ready) {
        final ssh = FakeTerminalSsh();
        manager.sshConnections[testServer().id] = ssh;
        addTearDown(ssh.close);
        await tester.tap(find.text('Terminal'));
        await tester.pumpAndSettle();
        expect(find.byType(TerminalScreen), findsOneWidget);
        expect(
          tester.widget<TerminalScreen>(find.byType(TerminalScreen)).directory,
          isNull,
        );
        expect(ssh.commands, hasLength(1));
        await tester.tap(find.byTooltip('Đóng terminal'));
        await tester.pumpAndSettle();
        await tester.runAsync(flushTerminal);
        expect(ssh.ptys.single.closed, isTrue);
        expect(find.byType(TerminalScreen), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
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

  testWidgets(
    'idle server opens ConnectionScreen and only ready enters filtered Chat',
    (tester) async {
      await addServer();
      await pumpTestApp(tester, container);
      await tester.tap(find.text('Server thử nghiệm'));
      await tester.pumpAndSettle();

      expect(find.text('Chưa kết nối server.'), findsOneWidget);
      expect(find.byType(ConnectionScreen), findsOneWidget);
      expect(find.byType(GlobalLanesScreen), findsNothing);
      expect(manager.connectCalls, [testServer().id]);
      manager.emit(
        testServer().id,
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await tester.pumpAndSettle();
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/chat',
      );
      expect(find.byKey(ValueKey('filter-${testServer().id}')), findsOneWidget);
    },
  );

  testWidgets(
    'iPad also shows connection progress before the filtered Chat list',
    (tester) async {
      await addServer();
      await pumpTestApp(tester, container, size: const Size(1024, 1366));
      await tester.tap(find.text('Server thử nghiệm'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ConnectionScreen), findsOneWidget);
      expect(manager.connectCalls, [testServer().id]);
      manager.emit(
        testServer().id,
        const ServerConnection(status: ConnectionStatus.ready),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(GlobalLanesScreen), findsOneWidget);
      expect(
        container
            .read(routerProvider)
            .routeInformationProvider
            .value
            .uri
            .queryParameters['serverId'],
        testServer().id,
      );
    },
  );

  testWidgets('failed server row shows red short error and opens failed step', (
    tester,
  ) async {
    await addServer();
    await pumpTestApp(tester, container);
    manager.emit(
      testServer().id,
      const ServerConnection(
        status: ConnectionStatus.failed,
        failedAt: ConnectionStatus.connecting,
        error: ConnectionFailure(
          ConnectionErrorCode.authenticationFailed,
          'Sai tên người dùng hoặc mật khẩu SSH.',
          step: ConnectionStep.ssh,
          detail: 'SSHAuthFailError: All authentication methods failed',
        ),
      ),
    );
    await tester.pumpAndSettle();
    final error = find.byKey(ValueKey('connection-error-${testServer().id}'));
    final errorColor = CupertinoDynamicColor.resolve(
      tester.widget<Text>(error).style!.color!,
      tester.element(error),
    );
    expect(errorColor.toARGB32(), IosColors.destructive.color.toARGB32());
    await tester.tap(error);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('step-connecting')), findsOneWidget);
    expect(find.text('Sai tên người dùng hoặc mật khẩu SSH.'), findsOneWidget);
  });

  testWidgets('swiping right opens the edit form', (tester) async {
    await addServer();
    await pumpTestApp(tester, container);
    await tester.drag(find.byType(Dismissible), const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(find.text('Sửa server'), findsOneWidget);
    expect(fieldText(tester, 'server-name'), 'Server thử nghiệm');
  });

  for (final entry in {
    ConnectionStatus.idle: IosColors.secondaryLabel.color,
    ConnectionStatus.connecting: IosColors.warning,
    ConnectionStatus.ready: IosColors.statusGreen,
    ConnectionStatus.failed: IosColors.destructive.color,
  }.entries) {
    testWidgets('list dot reflects ${entry.key.name}', (tester) async {
      await addServer();
      await pumpTestApp(tester, container);
      manager.emit(testServer().id, ServerConnection(status: entry.key));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Icon>(find.byKey(ValueKey('status-${testServer().id}')))
            .color!
            .toARGB32(),
        entry.value.toARGB32(),
      );
    });
  }

  testWidgets(
    'reconnecting server blinks amber and counts lanes needing attention',
    (tester) async {
      await addServer();
      final attentionContainer = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(store),
          connectionManagerProvider.overrideWith(() => manager),
          lanesControllerProvider(testServer().id).overrideWith(
            () => FakeLanesController(
              testServer().id,
              LaneState(
                lanes: {
                  'a': Lane(
                    id: 'a',
                    title: 'a',
                    directory: '/p',
                    projectId: 'p',
                    updatedAt: DateTime.utc(2026),
                    pendingPermission: 2,
                    pendingQuestion: 1,
                  ),
                  'b': Lane(
                    id: 'b',
                    title: 'b',
                    directory: '/p',
                    projectId: 'p',
                    updatedAt: DateTime.utc(2026),
                    pendingQuestion: 1,
                  ),
                },
              ),
            ),
          ),
        ],
      );
      addTearDown(attentionContainer.dispose);
      await pumpTestApp(tester, attentionContainer);
      manager.emit(
        testServer().id,
        const ServerConnection(
          status: ConnectionStatus.reconnecting,
          reconnectAttempt: 1,
        ),
      );
      await tester.pump();
      final icon = find.byKey(ValueKey('status-${testServer().id}'));
      expect(tester.widget<Icon>(icon).color, IosColors.warning);
      expect(find.text('2 cần bạn'), findsOneWidget);
      final fade = find.descendant(
        of: find.byType(StatusDot),
        matching: find.byType(FadeTransition),
      );
      final before = tester.widget<FadeTransition>(fade).opacity.value;
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.widget<FadeTransition>(fade).opacity.value, isNot(before));
      manager.emit(
        testServer().id,
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await tester.pumpAndSettle();
    },
  );

  testWidgets('canceling swipe deletion retains the profile and credentials', (
    tester,
  ) async {
    await addServer();
    await pumpTestApp(tester, container);
    await swipeServer(tester);
    expect(find.byType(CupertinoActionSheet), findsOneWidget);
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
    await tester.tap(find.widgetWithText(CupertinoActionSheetAction, 'Xoá'));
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
    await tester.tap(find.widgetWithText(CupertinoActionSheetAction, 'Xoá'));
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
