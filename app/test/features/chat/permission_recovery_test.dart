import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _RecoveryClient extends FakeChatClient {
  Object? permissionError;
  Object? replyError;
  int permissionReads = 0;

  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async {
    permissionReads++;
    if (permissionError case final error?) throw error;
    return permissionList;
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    replies.add({'id': requestId, 'reply': reply.name});
    if (replyError case final error?) throw error;
    permissionList = [];
  }
}

void main() {
  late _RecoveryClient client;
  late FakeLanesController lanes;
  late ProviderContainer container;
  ChatController controller() =>
      container.read(chatControllerProvider(chatKey).notifier);

  setUp(() {
    client = _RecoveryClient();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
  });
  tearDown(() => container.dispose());

  Future<void> showChat(WidgetTester tester) async {
    tester.view.physicalSize = const Size(430, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: ChatScreen(serverId: 'server', lane: chatLane),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets(
    'SSE drops while busy: retain card, keep approval enabled, stop thinking, reconcile idle',
    (tester) async {
      client.permissionList = [chatPermission()];
      client.statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
      await showChat(tester);
      expect(container.read(chatControllerProvider(chatKey)).thinking, isTrue);
      lanes.emitEvent(chatEvent('reconnecting'));
      await tester.pump();
      final offline = container.read(chatControllerProvider(chatKey));
      expect(offline.connected, isFalse);
      expect(offline.thinking, isFalse);
      expect(offline.requests, hasLength(1));
      expect(find.byKey(const ValueKey('pending-activity')), findsNothing);
      expect(find.byKey(const ValueKey('chat-status-line')), findsOneWidget);
      // Replies are never blocked: offline taps are stored and retried.
      for (final choice in PermissionReply.values) {
        expect(
          tester
              .widget<CupertinoButton>(
                find.descendant(
                  of: find.byKey(ValueKey('per_1-${choice.name}')),
                  matching: find.byType(CupertinoButton),
                ),
              )
              .onPressed,
          isNotNull,
        );
      }
      client.permissionList = [];
      client.statuses = {};
      client.history = [textMessage('after', 'Đã đồng bộ lịch sử')];
      lanes.emitEvent(chatEvent('reconnected'));
      await tester.pumpAndSettle();
      final recovered = container.read(chatControllerProvider(chatKey));
      expect(recovered.canReply, isTrue);
      expect(recovered.busy, isFalse);
      expect(recovered.requests, isEmpty);
      expect(find.text('Yêu cầu quyền đã kết thúc'), findsOneWidget);
      expect(find.text('Đã đồng bộ lịch sử'), findsOneWidget);
    },
  );

  testWidgets(
    'busy polling restores a missed permission without an anchor and successful reply clears it',
    (tester) async {
      client.statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
      await showChat(tester);
      final before = client.permissionReads;
      client.permissionList = [chatPermission()];
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(client.permissionReads, greaterThan(before));
      final state = container.read(chatControllerProvider(chatKey));
      expect(
        state.agentTimeline.items.whereType<RequestTimelineItem>(),
        hasLength(1),
      );
      expect(state.requestAnchors, isEmpty);
      expect(find.text(r'$ npm test'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('per_1-once')));
      await tester.pump();
      // No permission.replied event: HTTP acknowledgement must still converge.
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PermissionCard), findsNothing);
      expect(container.read(chatControllerProvider(chatKey)).replying, isEmpty);
      expect(container.read(chatControllerProvider(chatKey)).busy, isTrue);
    },
  );

  testWidgets(
    'pending indicator toggles the fixed card without scrolling to its old anchor',
    (tester) async {
      client.history = [textMessage('anchor', 'Trước khi xin quyền')];
      await showChat(tester);
      lanes.emitEvent(
        chatEvent('permission.asked', {
          'id': 'per_1',
          'permission': 'bash',
          'patterns': ['npm test'],
          'metadata': {'command': 'npm test'},
        }),
      );
      for (var i = 0; i < 24; i++) {
        lanes.emitEvent(
          chatEvent('message.updated', {
            'info': {
              'id': 'later-$i',
              'role': 'user',
              'time': {'created': i + 10},
            },
          }),
        );
        lanes.emitEvent(
          chatEvent('message.part.updated', {
            'part': {
              'id': 'part-$i',
              'messageID': 'later-$i',
              'type': 'text',
              'text': 'Tin tiếp theo $i\n${'nội dung\n' * 4}',
            },
          }),
        );
      }
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('per_1-once')).hitTestable(),
        findsOneWidget,
      );
      final list = find.byKey(const ValueKey('chat-messages'));
      final scroll = tester.widget<ListView>(list).controller!;
      final offset = scroll.offset;
      await tester.tap(find.byKey(const ValueKey('chat-pending-permission')));
      await tester.pumpAndSettle();
      expect(find.byType(PermissionCard), findsNothing);
      expect(scroll.offset, offset);
      await tester.tap(find.byKey(const ValueKey('chat-pending-permission')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('per_1-once')).hitTestable(),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'permission 404 reports expiry and removes stale card after refresh',
    (tester) async {
      client.permissionList = [chatPermission()];
      await showChat(tester);
      client.permissionList = [];
      client.replyError = OpencodeHttpException(
        404,
        'POST',
        '/permission/{id}/reply',
      );
      await tester.tap(find.byKey(const ValueKey('per_1-once')));
      await tester.pumpAndSettle();
      expect(container.read(chatControllerProvider(chatKey)).replying, isEmpty);
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.textContaining('Yêu cầu quyền đã'), findsOneWidget);
    },
  );

  testWidgets(
    'permission timeout preserves the card and permits retry on the same tunnel',
    (tester) async {
      client.permissionList = [chatPermission()];
      await showChat(tester);
      client.replyError = TimeoutException('simulated transport timeout');
      await tester.tap(find.byKey(const ValueKey('per_1-once')));
      await tester.pump();
      // Run the bounded automatic retries to exhaustion.
      await tester.pump(const Duration(seconds: 90));
      await tester.pump();
      expect(container.read(chatControllerProvider(chatKey)).connected, isTrue);
      expect(container.read(chatControllerProvider(chatKey)).replying, isEmpty);
      expect(find.byType(PermissionCard), findsOneWidget);
      expect(
        find.text('Chưa gửi được câu trả lời. Chạm Thử lại để gửi.'),
        findsOneWidget,
      );
      client.replyError = null;
      await tester.tap(find.byKey(const ValueKey('pending-reply-retry')));
      await tester.pumpAndSettle();
      expect(client.replies.last['reply'], 'once');
    },
  );

  testWidgets(
    'permission read failure still renders independently loaded history',
    (tester) async {
      client.permissionError = const FormatException('invalid permission list');
      client.history = [textMessage('history', 'Lịch sử vẫn còn')];
      await showChat(tester);
      expect(find.text('Lịch sử vẫn còn'), findsOneWidget);
      expect(container.read(chatControllerProvider(chatKey)).loading, isFalse);
      client.permissionError = null;
      await controller().reload();
      await tester.pumpAndSettle();
      expect(container.read(chatControllerProvider(chatKey)).canReply, isTrue);
    },
  );

  testWidgets('Claude Edit displays file path with a readable tool title', (
    tester,
  ) async {
    client.permissionList = [
      PermissionRequest(
        id: 'edit',
        sessionId: chatKey.sessionId,
        permission: 'Edit',
        metadata: {'file_path': 'lib/example.dart'},
      ),
    ];
    await showChat(tester);
    expect(find.text('Sửa file'), findsOneWidget);
    expect(find.text('lib/example.dart'), findsOneWidget);
  });

  testWidgets('repeated backend request timeouts do not declare SSH lost', (
    tester,
  ) async {
    client.statuses = {
      chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
    };
    await showChat(tester);
    client.permissionError = TimeoutException('fake stalled server');
    final refreshing = controller().refresh();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 350));
    await refreshing;
    await tester.pump(const Duration(milliseconds: 300));
    final state = container.read(chatControllerProvider(chatKey));
    expect(state.connected, isTrue);
    expect(state.error, isNull);
    expect(state.retrying, isTrue);
    expect(find.text('Thử lại'), findsNothing);
  });
}
