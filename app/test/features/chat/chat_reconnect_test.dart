import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/chat/chat_status_line.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/lanes_screen.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

void main() {
  testWidgets(
    'reconnect keeps the same chat tree, draft and scroll offset; retry uses new client',
    (tester) async {
      final client = FakeChatClient()
        ..history = List.generate(
          30,
          (i) =>
              textMessage('msg_$i', 'Tin $i\n${'nội dung\n' * 4}', created: i),
        );
      final manager = FakeConnectionManager({
        'server': const ServerConnection(status: ConnectionStatus.ready),
      })..clients['server'] = client;
      final lanes = FakeLanesController(
        'server',
        LaneState(lanes: {chatLane.id: chatLane}),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          lanesControllerProvider('server').overrideWith(() => lanes),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: LanesScreen(
              serverId: 'server',
              selectedSessionId: chatLane.id,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('chat-messages'));
      final scroll = tester.widget<ListView>(list).controller!;
      await tester.drag(list, const Offset(0, 600));
      await tester.pumpAndSettle();
      final offset = scroll.offset;
      final input = find.byKey(const ValueKey('chat-input'));
      await tester.enterText(input, 'Bản nháp giữ nguyên');
      await tester.pumpAndSettle();
      final text = tester.widget<TextField>(input).controller;
      final chat = container.read(chatControllerProvider(chatKey).notifier);

      manager.emit(
        'server',
        const ServerConnection(
          status: ConnectionStatus.reconnecting,
          reconnectAttempt: 2,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.byKey(const ValueKey('chat-status-line')), findsOneWidget);
      expect(find.textContaining('Đang kết nối lại'), findsNothing);
      // The spinner waits: a gap that heals quickly is not announced.
      await tester.pump(const Duration(seconds: 5));
      expect(find.bySemanticsLabel('Đang kết nối lại'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-disconnected')), findsNothing);
      expect(find.textContaining('Claude đang chờ'), findsNothing);
      expect(tester.widget<ListView>(list).controller, same(scroll));
      expect(scroll.offset, closeTo(offset, 2));
      expect(tester.widget<TextField>(input).controller, same(text));
      expect(text!.text, 'Bản nháp giữ nguyên');
      expect(
        container.read(chatControllerProvider(chatKey).notifier),
        same(chat),
      );
      await tester.pump(ChatStatusLine.patience);
      await tester.tap(find.text('Thử lại'));
      await tester.pump();
      expect(manager.retryCalls, ['server']);

      final replacement = FakeChatClient()
        ..history = [
          ...client.history,
          textMessage('msg_new', 'Tin mới sau khi nối lại', created: 100),
        ];
      manager.clients['server'] = replacement;
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Đang kết nối lại'), findsNothing);
      expect(scroll.offset, closeTo(offset, 2));
      expect(text.text, 'Bản nháp giữ nguyên');
      expect(replacement.historyDirectories, ['/project']);
      expect(replacement.prompts, isEmpty);
      expect(find.text('↓ Tin mới'), findsOneWidget);
    },
  );

  testWidgets('disconnected OpenCode session names its own backend', (
    tester,
  ) async {
    final manager = FakeConnectionManager();
    final lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: LanesScreen(serverId: 'server', selectedSessionId: chatLane.id),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-status-line')), findsOneWidget);
    expect(find.textContaining('Mất kết nối'), findsNothing);
    expect(find.textContaining('Claude'), findsNothing);
  });
}
