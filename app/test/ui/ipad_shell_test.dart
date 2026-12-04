import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/usage/usage_repository.dart';
import 'package:remote_cli/router.dart';
import 'package:remote_cli/ui/shell/session_selection.dart';

import '../features/usage/usage_fixtures.dart';
import '../support/fake_chat.dart';
import '../support/fake_connection_manager.dart';
import '../support/fake_lanes.dart';
import '../support/fake_secure_store.dart';
import '../support/server_fixtures.dart';
import '../support/widget_helpers.dart';
import '../support/widget_text_style_expectations.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final width in [768.0, 1194.0]) {
      testWidgets(
        'iPad $width $brightness selects lanes without pushing routes',
        (tester) async {
          tester.platformDispatcher.platformBrightnessTestValue = brightness;
          addTearDown(
            tester.platformDispatcher.clearPlatformBrightnessTestValue,
          );
          final client = FakeChatClient()
            ..history = [textMessage('a', 'Nội dung chat trên iPad')];
          final manager = FakeConnectionManager({
            'server': const ServerConnection(status: ConnectionStatus.ready),
          })..clients['server'] = client;
          final lanes = FakeLanesController(
            'server',
            LaneState(
              lanes: {
                chatLane.id: chatLane.copyWith(title: 'Lane một'),
                'two': Lane(
                  id: 'two',
                  title: 'Lane hai',
                  directory: chatLane.directory,
                  projectId: chatLane.projectId,
                  updatedAt: chatLane.updatedAt,
                ),
              },
            ),
          );
          final container = ProviderContainer(
            overrides: [
              secureStoreProvider.overrideWithValue(FakeSecureStore()),
              connectionManagerProvider.overrideWith(() => manager),
              lanesControllerProvider('server').overrideWith(() => lanes),
              usageRepositoryProvider.overrideWith(PreviewUsageRepository.new),
            ],
          );
          addTearDown(container.dispose);
          await container
              .read(serverRepositoryProvider.notifier)
              .save(testServer(id: 'server'), secret: testPasswordSecret);
          await pumpTestApp(
            tester,
            container,
            location: '/chat',
            size: Size(width, 834),
          );
          expect(find.byKey(const ValueKey('ipad-tabs')), findsOneWidget);
          expectHealthyTextStyles(
            tester,
            find.byKey(const ValueKey('ipad-tabs')),
          );
          expect(find.byType(CupertinoTabBar), findsNothing);
          expect(
            tester.getSize(find.byKey(const ValueKey('ipad-sidebar'))).width,
            380,
          );
          final router = container.read(routerProvider);
          final location = router.routeInformationProvider.value.uri;
          final navigator = tester.state<NavigatorState>(
            find.byType(Navigator).last,
          );
          final didPopBefore = navigator.canPop();
          for (final id in [chatLane.id, 'two', chatLane.id]) {
            await tester.tap(find.byKey(ValueKey('session-row-server/$id')));
            await tester.pumpAndSettle();
            expect(
              tester.widget<ChatScreen>(find.byType(ChatScreen)).lane.id,
              id,
            );
            expect(router.routeInformationProvider.value.uri, location);
            expect(router.canPop(), isFalse);
            expect(navigator.canPop(), didPopBefore);
            expect(container.read(selectedSessionProvider), (
              serverId: 'server',
              sessionId: id,
            ));
            if (id == 'two') {
              await tester.enterText(
                find.byKey(const ValueKey('chat-input')),
                'Bản nháp lane hai',
              );
            }
          }
          await tester.tap(
            find.byKey(const ValueKey('session-row-server/two')),
          );
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<TextField>(find.byKey(const ValueKey('chat-input')))
                .controller!
                .text,
            'Bản nháp lane hai',
          );
          router.go('remotecli://server/server/session/${chatLane.id}');
          await tester.pumpAndSettle();
          expect(
            tester.widget<ChatScreen>(find.byType(ChatScreen)).lane.id,
            chatLane.id,
          );
          expect(router.routeInformationProvider.value.uri.path, '/chat');
          expect(find.byKey(const ValueKey('ipad-tabs')), findsOneWidget);
          await tester.tap(find.text('Connect'));
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip('Cài đặt'));
          await tester.pumpAndSettle();
          expect(find.text('THÔNG BÁO'), findsOneWidget);
          expect(find.byType(ChatScreen), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('767px keeps the phone tab bar', (tester) async {
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(FakeConnectionManager.new),
      ],
    );
    addTearDown(container.dispose);
    await pumpTestApp(tester, container, size: const Size(767, 900));
    expect(find.byType(CupertinoTabBar), findsOneWidget);
    expect(find.byKey(const ValueKey('ipad-split-view')), findsNothing);
  });
}
