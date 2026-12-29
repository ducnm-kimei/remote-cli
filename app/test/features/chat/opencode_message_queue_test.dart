import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/terminal_queue_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _DormantTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

void main() {
  late ProviderContainer container;
  late FakeChatClient client;
  late FakeLanesController lanes;
  late FakeSecureStore store;
  var hold = Duration.zero;

  ProviderContainer build() => ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(store),
      outboxTimerProvider.overrideWithValue((_, _) => _DormantTimer()),
      localQueueHoldProvider.overrideWithValue(hold),
      laneClientProvider('server').overrideWithValue(client),
      lanesControllerProvider('server').overrideWith(() => lanes),
    ],
  );

  setUp(() {
    hold = Duration.zero;
    store = FakeSecureStore();
    client = FakeChatClient()
      ..statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = build();
    addTearDown(() => container.dispose());
  });

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: IosTheme.material(Brightness.light),
          home: ChatScreen(serverId: 'server', lane: chatLane),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> send(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const ValueKey('chat-input')), text);
    await tester.pump();
    final busy = find.byKey(const ValueKey('chat-send-busy'));
    await tester.tap(
      busy.evaluate().isNotEmpty
          ? busy
          : find.byKey(const ValueKey('chat-send')),
    );
    await pump(tester);
  }

  void becomeIdle() {
    client.statuses = {};
    lanes.emitEvent(
      chatEvent('session.status', {
        'status': {'type': 'idle'},
      }),
    );
  }

  String queuedId() => container
      .read(
        terminalQueueControllerProvider((
          serverId: 'server',
          sessionId: chatKey.sessionId,
        )),
      )
      .items
      .first
      .id;

  testWidgets(
    'Send on a busy opencode session waits in a bubble, nothing is sent',
    (tester) async {
      await show(tester);
      await send(tester, 'tin chờ');
      expect(client.prompts, isEmpty);
      final id = queuedId();
      expect(find.byKey(ValueKey('queue-item-$id')), findsOneWidget);
      expect(find.text('Đang chờ'), findsOneWidget);
      expect(find.text('Agent đang chạy; sẽ gửi khi rảnh.'), findsOneWidget);
      expect(find.byKey(ValueKey('queue-send-now-$id')), findsOneWidget);
      expect(find.byKey(ValueKey('queue-cancel-$id')), findsOneWidget);
      expect(find.text('Gắn điều khiển'), findsNothing);
      expect(find.text('Gửi khi rảnh'), findsNothing);
    },
  );

  testWidgets(
    'when the session turns idle the prompt is sent once and the bubble is replaced',
    (tester) async {
      container.dispose();
      hold = const Duration(seconds: 2);
      container = build();
      addTearDown(() => container.dispose());
      await show(tester);
      await send(tester, 'một');
      await send(tester, 'hai');
      expect(client.prompts, isEmpty);

      becomeIdle();
      await pump(tester);
      expect(client.prompts.map((p) => p['text']), ['một']);
      // Real messages replace bubbles; the second waits for the first turn.
      expect(find.byType(TextField), findsWidgets);

      client.statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'busy'},
        }),
      );
      await pump(tester);
      becomeIdle();
      await tester.pump(const Duration(seconds: 3));
      await pump(tester);
      expect(client.prompts.map((p) => p['text']), ['một', 'hai']);
      expect(
        container
            .read(
              terminalQueueControllerProvider((
                serverId: 'server',
                sessionId: chatKey.sessionId,
              )),
            )
            .items,
        isEmpty,
      );
    },
  );

  testWidgets('Huỷ means the message is never sent', (tester) async {
    await show(tester);
    await send(tester, 'huỷ đi');
    final id = queuedId();
    await tester.tap(find.byKey(ValueKey('queue-cancel-$id')));
    await pump(tester);
    expect(find.byKey(ValueKey('queue-item-$id')), findsNothing);
    becomeIdle();
    await pump(tester);
    expect(client.prompts, isEmpty);
  });

  testWidgets('Gửi ngay confirms, aborts the turn and then sends', (
    tester,
  ) async {
    await show(tester);
    await send(tester, 'gấp');
    final id = queuedId();
    await tester.tap(find.byKey(ValueKey('queue-send-now-$id')));
    await pump(tester);
    expect(find.text('Dừng lượt đang chạy để gửi ngay?'), findsOneWidget);
    expect(client.aborts, 0);
    await tester.tap(find.text('Dừng và gửi'));
    await pump(tester);
    expect(client.aborts, 1);
    expect(client.prompts.map((p) => p['text']), ['gấp']);
    expect(find.byKey(ValueKey('queue-item-$id')), findsNothing);
  });

  testWidgets(
    'the waiting message survives leaving the app and is sent after restart',
    (tester) async {
      await show(tester);
      await send(tester, 'qua restart');
      expect(client.prompts, isEmpty);
      await tester.pumpWidget(const SizedBox());
      container.dispose();

      // A new app run: same storage, session now idle.
      client.statuses = {};
      lanes = FakeLanesController(
        'server',
        LaneState(lanes: {chatLane.id: chatLane}),
      );
      container = build();
      addTearDown(() => container.dispose());
      await show(tester);
      await pump(tester);
      expect(client.prompts.map((p) => p['text']), ['qua restart']);
    },
  );

  testWidgets('an idle session sends directly without a bubble', (
    tester,
  ) async {
    client.statuses = {};
    await show(tester);
    await send(tester, 'rảnh');
    await pump(tester);
    expect(client.prompts.map((p) => p['text']), ['rảnh']);
    expect(find.text('Đang chờ'), findsNothing);
  });
}
