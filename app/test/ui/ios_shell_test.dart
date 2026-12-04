import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/notification_coordinator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/ssh/host_key_policy.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/router.dart';
import 'package:remote_cli/ui/shell/app_shell.dart';
import 'package:remote_cli/ui/shell/ui_preferences.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';
import 'package:remote_cli/ui/widgets/widgets.dart';

import '../support/fake_chat.dart';
import '../support/fake_connection_manager.dart';
import '../support/fake_lanes.dart';
import '../support/fake_secure_store.dart';
import '../support/server_fixtures.dart';
import '../support/widget_helpers.dart';

void main() {
  ProviderContainer containerFor(
    FakeSecureStore store, {
    FakeConnectionManager? manager,
  }) {
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        connectionManagerProvider.overrideWith(
          () => manager ?? FakeConnectionManager(),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  for (final brightness in Brightness.values) {
    testWidgets('Connect and Settings use $brightness grouped iOS theme', (
      tester,
    ) async {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final container = containerFor(FakeSecureStore());
      await container
          .read(serverRepositoryProvider.notifier)
          .save(testServer(), secret: testPasswordSecret);
      await pumpTestApp(tester, container);
      final context = tester.element(find.byType(CupertinoSearchTextField));
      expect(CupertinoTheme.brightnessOf(context), brightness);
      expect(
        IosColors.resolve(IosColors.groupedBackground, context).toARGB32(),
        brightness == Brightness.dark ? 0xFF000000 : 0xFFF2F2F7,
      );
      expect(
        IosColors.resolve(IosColors.cell, context).toARGB32(),
        brightness == Brightness.dark ? 0xFF1C1C1E : 0xFFFFFFFF,
      );
      expect(find.text('CHƯA KẾT NỐI'), findsOneWidget);
      expect(find.text('MODEL & PROVIDER'), findsOneWidget);
      await tester.tap(find.byTooltip('Cài đặt'));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoSliverNavigationBar), findsOneWidget);
      for (final title in ['CHẠY NỀN', 'THÔNG BÁO', 'TỰ TÓM TẮT LANE']) {
        expect(find.text(title), findsOneWidget);
      }
      expect(find.byType(CupertinoSwitch), findsWidgets);
      expect(find.text('60%'), findsOneWidget);
      expect(find.text('150K'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'shared controls render at $brightness and accessible text scale',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: IosTheme.material(brightness),
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
              child: CupertinoPageScaffold(
                child: ListView(
                  children: [
                    GroupedSection(
                      title: 'Nhóm',
                      footer: const Text('Chú thích'),
                      children: [
                        GroupedRow(
                          icon: Icons.desktop_windows_outlined,
                          title: const Text('Máy chủ'),
                          subtitle: const Text('Sẵn sàng'),
                          trailing: const Pill(label: '2 cần bạn'),
                          onTap: () {},
                        ),
                        const StatusDot(
                          color: IosColors.statusGreen,
                          label: 'Sẵn sàng',
                        ),
                      ],
                    ),
                    PrimaryButton(
                      onPressed: () {},
                      child: const Text('Tiếp tục'),
                    ),
                    SecondaryButton(onPressed: () {}, child: const Text('Huỷ')),
                  ],
                ),
              ),
            ),
          ),
        );
        expect(
          tester.getSize(find.byType(PrimaryButton)).height,
          greaterThanOrEqualTo(50),
        );
        expect(find.text('2 cần bạn'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'tabs preserve search, selected server and each navigation stack',
    (tester) async {
      final container = containerFor(FakeSecureStore());
      await container
          .read(serverRepositoryProvider.notifier)
          .save(testServer(), secret: testPasswordSecret);
      await pumpTestApp(tester, container);
      await tester.enterText(
        find.byType(CupertinoSearchTextField),
        'thử nghiệm',
      );
      await tester.tap(find.text('Server thử nghiệm'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CupertinoTabBar>(find.byType(CupertinoTabBar))
            .currentIndex,
        1,
      );
      await tester.tap(find.text('Usage'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('usage-summary')), findsOneWidget);
      await tester.tap(find.text('Chat'));
      await tester.pumpAndSettle();
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/servers/${testServer().id}',
      );
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CupertinoSearchTextField>(
              find.byType(CupertinoSearchTextField),
            )
            .controller!
            .text,
        'thử nghiệm',
      );
      await tester.tap(find.byTooltip('Cài đặt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chat'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(container.read(routerProvider).canPop(), isTrue);
      expect(find.text('THÔNG BÁO'), findsOneWidget);
    },
  );

  testWidgets('tapping outside a search field removes its focus', (
    tester,
  ) async {
    final container = containerFor(FakeSecureStore());
    await container
        .read(serverRepositoryProvider.notifier)
        .save(testServer(), secret: testPasswordSecret);
    await pumpTestApp(tester, container);

    final search = find.byType(CupertinoSearchTextField);
    await tester.tap(search);
    await tester.pump();
    final input = tester.widget<EditableText>(find.byType(EditableText));
    expect(input.focusNode.hasFocus, isTrue);

    await tester.tapAt(const Offset(300, 500));
    await tester.pump();
    expect(input.focusNode.hasFocus, isFalse);
  });

  testWidgets('changing tabs removes focus from the active search field', (
    tester,
  ) async {
    final container = containerFor(FakeSecureStore());
    await container
        .read(serverRepositoryProvider.notifier)
        .save(testServer(), secret: testPasswordSecret);
    await pumpTestApp(tester, container);

    await tester.tap(find.byType(CupertinoSearchTextField));
    await tester.pump();
    final input = tester.widget<EditableText>(find.byType(EditableText));
    expect(input.focusNode.hasFocus, isTrue);

    await tester.tap(find.text('Usage'));
    await tester.pumpAndSettle();
    expect(input.focusNode.hasFocus, isFalse);
  });

  testWidgets('pushing a screen removes focus from the previous field', (
    tester,
  ) async {
    final container = containerFor(FakeSecureStore());
    await pumpTestApp(tester, container);

    await tester.tap(find.byType(CupertinoSearchTextField));
    await tester.pump();
    final input = tester.widget<EditableText>(find.byType(EditableText));
    expect(input.focusNode.hasFocus, isTrue);

    await tester.tap(find.byTooltip('Thêm server'));
    await tester.pumpAndSettle();
    expect(input.focusNode.hasFocus, isFalse);
  });

  testWidgets('badge counts waiting sessions across servers and updates live', (
    tester,
  ) async {
    final a = FakeLanesController(
      'a',
      LaneState(
        lanes: {
          'one': chatLane.copyWith(pendingPermission: 2, pendingQuestion: 1),
          'two': Lane(
            id: 'two',
            title: 'Hai',
            directory: '/p',
            projectId: 'p',
            updatedAt: DateTime.utc(2026),
            pendingQuestion: 1,
          ),
        },
      ),
    );
    final b = FakeLanesController(
      'b',
      LaneState(
        lanes: {
          'three': Lane(
            id: 'three',
            title: 'Ba',
            directory: '/p',
            projectId: 'p',
            updatedAt: DateTime.utc(2026),
            pendingPermission: 1,
          ),
        },
      ),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(
          () => FakeConnectionManager({
            'a': const ServerConnection(),
            'b': const ServerConnection(),
          }),
        ),
        lanesControllerProvider('a').overrideWith(() => a),
        lanesControllerProvider('b').overrideWith(() => b),
      ],
    );
    addTearDown(container.dispose);
    await pumpTestApp(tester, container);
    expect(container.read(waitingSessionCountProvider), 3);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('chat-tab-badge')),
        matching: find.text('3'),
      ),
      findsOneWidget,
    );
    a.emit(LaneState());
    b.emit(LaneState());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-tab-badge')), findsNothing);
  });

  testWidgets(
    'notification opens Chat branch and overlays session without tabs',
    (tester) async {
      final client = FakeChatClient();
      final manager = FakeConnectionManager({
        'server': const ServerConnection(status: ConnectionStatus.ready),
      })..clients['server'] = client;
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          lanesControllerProvider('server').overrideWith(
            () => FakeLanesController(
              'server',
              LaneState(lanes: {chatLane.id: chatLane}),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await pumpTestApp(tester, container);
      container
          .read(notificationCoordinatorProvider)
          .openLane(
            NotificationPayload(serverId: 'server', sessionId: chatLane.id),
          );
      await tester.pumpAndSettle();
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.byType(CupertinoTabBar).hitTestable(), findsNothing);
      const pending = ServerConnection(
        status: ConnectionStatus.verifyingHostKey,
        hostKey: HostKeyInfo(
          host: 'reconnect.example',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:reconnect-fixture',
        ),
      );
      manager.emit('reconnect', pending);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Tin cậy host key?'), findsOneWidget);
      manager.emit('reconnect', pending);
      await tester.pump();
      expect(find.text('Tin cậy host key?'), findsOneWidget);
      await tester.tap(find.text('Tin cậy & kết nối'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(manager.answers, [true]);
      expect(find.byType(ChatScreen), findsOneWidget);
      final router = container.read(routerProvider);
      router.pop();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CupertinoTabBar>(find.byType(CupertinoTabBar))
            .currentIndex,
        1,
      );
      expect(router.routeInformationProvider.value.uri.path, '/chat');
      router.go('remotecli://server/server/session/${chatLane.id}');
      await tester.pumpAndSettle();
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(
        router.routeInformationProvider.value.uri.path,
        '/servers/server/lanes/${chatLane.id}',
      );
    },
  );

  testWidgets('background hint dismissal is persisted', (tester) async {
    final store = FakeSecureStore();
    final container = containerFor(store);
    await pumpTestApp(tester, container);
    expect(find.text('Nhận thông báo khi khoá máy'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Ẩn gợi ý'));
    await tester.pumpAndSettle();
    expect(find.text('Nhận thông báo khi khoá máy'), findsNothing);
    final restarted = containerFor(store);
    expect(
      await restarted.read(backgroundHintDismissedProvider.future),
      isTrue,
    );
  });
}
