import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'activity_fixture.dart';

void main() {
  setUpAll(() async {
    final bytes = ByteData.sublistView(
      await File('test/features/chat/goldens/Roboto.ttf').readAsBytes(),
    );
    for (final family in [
      'Roboto',
      'Menlo',
      'CupertinoSystemText',
      'CupertinoSystemDisplay',
    ]) {
      final loader = FontLoader(family)..addFont(Future.value(bytes));
      await loader.load();
    }
    final icons = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });

  testWidgets(
    'a turn with two activity blocks: closed, expanded, and step output',
    (tester) async {
      tester.view.physicalSize = const Size(430, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final client = FakeChatClient()..history = activityFixture();
      final lanes = FakeLanesController(
        'server',
        LaneState(lanes: {chatLane.id: chatLane}),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(() => lanes),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: IosTheme.material(Brightness.light).copyWith(
              textTheme: IosTheme.material(Brightness.light).textTheme
                  .apply(fontFamily: 'Roboto'),
            ),
            home: RepaintBoundary(
              key: const ValueKey('golden-chat'),
              child: ChatScreen(
                serverId: 'server',
                lane: chatLane,
                now: DateTime.utc(2026, 12, 6),
                timeZoneOffset: Duration.zero,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => precacheImage(
          AssetImage(chatLane.backend.asset!),
          tester.element(find.byType(ChatScreen)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ActivityBlockView), findsNWidgets(2));
      expect(find.byType(ActivityStep), findsNothing);
      expect(find.text('360 token · \$0.00600'), findsOneWidget);
      await expectLater(
        find.byKey(const ValueKey('golden-chat')),
        matchesGoldenFile('goldens/agent_turn_closed.png'),
      );
      await tester.tap(find.text('Đã đọc 1 file, sửa 1 file'));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityStep), findsNWidgets(3));
      await expectLater(
        find.byKey(const ValueKey('golden-chat')),
        matchesGoldenFile('goldens/agent_turn_expanded.png'),
      );
      await tester.tap(find.text('Đọc  lib/lane_state.dart'));
      await tester.pumpAndSettle();
      expect(find.text('Đầu vào'), findsOneWidget);
      expect(find.text('Kiểm tra thành công.'), findsOneWidget);
      await expectLater(
        find.byKey(const ValueKey('golden-chat')),
        matchesGoldenFile('goldens/agent_turn_step.png'),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
