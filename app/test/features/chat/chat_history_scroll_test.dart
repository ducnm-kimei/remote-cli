import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'history_fixture.dart';

void main() {
  testWidgets(
    'older pages, refresh errors and retry preserve chat scroll and draft',
    (tester) async {
      final client = HistoryClient();
      overlappingPages(client, longHistory());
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
            home: ChatScreen(serverId: 'server', lane: chatLane),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('chat-messages'));
      final scroll = tester.widget<ListView>(list).controller!;
      await tester.drag(list, const Offset(0, 600));
      await tester.pumpAndSettle();
      final offset = scroll.offset;
      expect(offset, greaterThan(48));
      final input = find.byKey(const ValueKey('chat-input'));
      await tester.enterText(input, 'Bản nháp');
      final controller = container.read(
        chatControllerProvider(chatKey).notifier,
      );
      final loading = controller.loadOlder();
      await tester.pumpAndSettle();
      await loading;
      expect(
        container.read(chatControllerProvider(chatKey)).messages,
        hasLength(195),
      );
      expect(scroll.offset, closeTo(offset, 2));
      expect(tester.widget<ListView>(list).controller, same(scroll));
      expect(tester.widget<TextField>(input).controller!.text, 'Bản nháp');
      final olderButton = find.byKey(const ValueKey('chat-older'));
      await tester.scrollUntilVisible(
        olderButton,
        4000,
        scrollable: find
            .descendant(of: list, matching: find.byType(Scrollable))
            .first,
        maxScrolls: 40,
      );
      await tester.pumpAndSettle();
      final olderOffset = scroll.offset;
      await tester.tap(
        find.descendant(of: olderButton, matching: find.byType(TextButton)),
      );
      await tester.pumpAndSettle();
      expect(
        container.read(chatControllerProvider(chatKey)).messages,
        hasLength(235),
      );
      expect(scroll.offset, closeTo(olderOffset, 2));
      expect(
        container.read(chatControllerProvider(chatKey)).hasOlderMessages,
        isFalse,
      );
      scroll.jumpTo(offset);
      await tester.pumpAndSettle();

      client.failures['message'] = [
        OpencodeHttpException(401, 'GET', '/session/ses_chat/message'),
      ];
      final refreshing = controller.refresh();
      await tester.pumpAndSettle();
      await refreshing;
      expect(
        container.read(chatControllerProvider(chatKey)).messages,
        hasLength(235),
      );
      expect(
        find.textContaining('GET /session/ses_chat/message: HTTP 401'),
        findsOneWidget,
      );
      expect(scroll.offset, closeTo(offset, 2));
      await tester.tap(find.byKey(const ValueKey('chat-reload')));
      await tester.pumpAndSettle();
      expect(container.read(chatControllerProvider(chatKey)).error, isNull);
      expect(
        container.read(chatControllerProvider(chatKey)).messages,
        hasLength(235),
      );
      expect(scroll.offset, closeTo(offset, 2));
      expect(tester.widget<TextField>(input).controller!.text, 'Bản nháp');
    },
  );
}
