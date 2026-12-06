import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/chat/session_automation_controls.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_chat.dart';
import '../../support/fake_secure_store.dart';
import 'automation_test_support.dart';
import 'shell_command_fixture.dart';

void main() {
  testWidgets(
    'existing actions sheet has independent toggles, off by default, and foreground note',
    (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(AgentBackendId.opencode),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_horiz_rounded));
      await tester.pumpAndSettle();
      expect(find.text('Auto access: Tắt'), findsOneWidget);
      expect(find.text('Auto merge: Tắt'), findsOneWidget);
      expect(find.text('Chỉ tự duyệt khi app đang mở'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('auto-access')));
      await tester.pumpAndSettle();
      expect(find.text('Auto access: Bật'), findsOneWidget);
      expect(find.text('Auto merge: Tắt'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('auto-merge')));
      await tester.pumpAndSettle();
      expect(find.text('Auto access: Bật'), findsOneWidget);
      expect(find.text('Auto merge: Bật'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('auto-access')));
      await tester.pumpAndSettle();
      expect(find.text('Auto access: Tắt'), findsOneWidget);
      expect(find.text('Auto merge: Bật'), findsOneWidget);
      expect(h.opencode.prompts, isEmpty);
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'auto reply never flashes a permission card and uses one temporary status line',
    (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.automation(AgentBackendId.opencode).setAutoAccess(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(AgentBackendId.opencode),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      h.setStatus(AgentBackendId.opencode, 'busy');
      await tester.pump();
      final slot = find.byKey(const ValueKey('chat-auto-approval-slot'));
      final height = tester.getSize(slot).height;
      h.opencode.replyGate = Completer<void>();
      h.ask(h.request(AgentBackendId.opencode, 'p'));
      await tester.pump();
      expect(find.byType(PermissionCard), findsNothing);
      h.opencode.replyGate!.complete();
      await tester.pump();
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.textContaining('Đã tự duyệt:'), findsNothing);
      expect(find.text('Đã tự duyệt 1 yêu cầu'), findsOneWidget);
      expect(tester.getSize(slot).height, height);
      expect(find.textContaining('private-input'), findsNothing);
      expect(h.state(AgentBackendId.opencode).progressEntries, isEmpty);
      h.setStatus(AgentBackendId.opencode, 'idle');
      await tester.pumpAndSettle();
      expect(find.textContaining('Đã tự duyệt'), findsNothing);
      expect(slot, findsNothing);
      expect(h.state(AgentBackendId.opencode).progressEntries, isEmpty);
    },
  );

  for (final readingOlder in [false, true]) {
    testWidgets(
      'ten approvals keep one fixed line and preserve scroll (readingOlder=$readingOlder)',
      (tester) async {
        const backend = AgentBackendId.opencode;
        final h = AutomationHarness();
        addTearDown(h.dispose);
        h.opencode.history = [
          for (var i = 0; i < 60; i++)
            textMessage(
              'message-$i',
              'Nội dung tin nhắn số $i',
              role: i.isEven ? 'user' : 'assistant',
              created: i + 1,
            ),
        ];
        await h.automation(backend).setAutoAccess(true);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: h.container,
            child: MaterialApp(
              home: ChatScreen(
                serverId: 'server',
                lane: AutomationHarness.lane(backend),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        h.setStatus(backend, 'busy');
        await tester.pump();
        final list = find.byKey(const ValueKey('chat-messages'));
        final scroll = tester.widget<ListView>(list).controller!;
        if (readingOlder) {
          await tester.drag(list, const Offset(0, 600));
          await tester.pump(const Duration(seconds: 1));
        }
        expect(scroll.offset, readingOlder ? greaterThan(48) : 0);
        final offset = scroll.offset;
        final slot = find.byKey(const ValueKey('chat-auto-approval-slot'));
        final indicator = find.byKey(
          const ValueKey('chat-auto-approval-indicator'),
        );
        final height = tester.getSize(slot).height;
        for (var i = 1; i <= 10; i++) {
          h.opencode.replyGate = Completer<void>();
          h.ask(h.request(backend, 'scroll-$i'));
          await tester.pump();
          final transcript = tester.widget<ListView>(list);
          final revision = h.state(backend).revision;
          h.opencode.replyGate!.complete();
          await tester.pump();
          await tester.pump();
          expect(indicator, findsOneWidget, reason: 'approval $i');
          expect(find.text('Đã tự duyệt $i yêu cầu'), findsOneWidget);
          expect(tester.getSize(slot).height, height);
          expect(scroll.offset, closeTo(offset, .1));
          expect(tester.widget<ListView>(list), same(transcript));
          expect(h.state(backend).revision, revision);
          expect(find.byKey(const ValueKey('new-messages')), findsNothing);
        }
        expect(find.descendant(of: list, matching: indicator), findsNothing);
        h.setStatus(backend, 'idle');
        await tester.pumpAndSettle();
        expect(indicator, findsNothing);
        expect(h.state(backend).progressEntries, isEmpty);
      },
    );
  }

  testWidgets(
    'busy and approvals arriving before the next frame are all counted',
    (tester) async {
      const backend = AgentBackendId.opencode;
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.automation(backend).setAutoAccess(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(backend),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      h.setStatus(backend, 'busy');
      for (var i = 0; i < 10; i++) {
        h.ask(h.request(backend, 'same-frame-$i'));
      }
      await tester.pump();
      await tester.pump();
      expect(find.text('Đã tự duyệt 10 yêu cầu'), findsOneWidget);
      expect(h.state(backend).progressEntries, isEmpty);
      h.setStatus(backend, 'idle');
      await tester.pumpAndSettle();
      expect(find.textContaining('Đã tự duyệt'), findsNothing);
    },
  );

  testWidgets(
    'failed auto reply shows its manual card and an actionable error',
    (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.automation(AgentBackendId.opencode).setAutoAccess(true);
      h.opencode.failReply = true;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(AgentBackendId.opencode),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      h.ask(h.request(AgentBackendId.opencode, 'p'));
      await tester.pumpAndSettle();
      expect(find.byType(PermissionCard), findsOneWidget);
      expect(
        find.text('Không tự duyệt được yêu cầu. Hãy duyệt quyền bằng tay.'),
        findsOneWidget,
      );
      expect(find.textContaining('Đã tự duyệt:'), findsNothing);
    },
  );

  testWidgets(
    'failed send with Auto merge keeps one outbox message and clears the persisted draft',
    (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.automation(AgentBackendId.opencode).setAutoMerge(true);
      h.opencode.failPrompt = true;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(AgentBackendId.opencode),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Làm tiếp',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .controller!
            .text,
        '',
      );
      expect(
        h.container
            .read(
              chatPreferencesProvider(
                AutomationHarness.key(AgentBackendId.opencode),
              ),
            )
            .draft,
        '',
      );
      expect(h.state(AgentBackendId.opencode).messages, hasLength(1));
    },
  );

  testWidgets(
    'backend without permission support disables both controls with a reason',
    (tester) async {
      final client = AutomationBridgeClient(
        AgentBackendId.antigravity,
        permissions: false,
      );
      addTearDown(client.bridge.close);
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server')
              .overrideWith(() => FakeLanesController('server', LaneState())),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: SessionAutomationControls(
                chatKey: (serverId: 'server', sessionId: 'antigravity:s'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final id in ['auto-access', 'auto-merge']) {
        expect(
          tester.widget<CupertinoButton>(find.byKey(ValueKey(id))).onPressed,
          isNull,
        );
      }
      expect(find.text('CLI này chưa hỗ trợ yêu cầu quyền'), findsOneWidget);
    },
  );

  for (final sample in [
    (
      tool: 'Bash',
      metadata: <String, dynamic>{'command': 'git merge x'},
      reason: 'lệnh merge — Auto merge đang tắt',
    ),
    (
      tool: 'AskUserQuestion',
      metadata: <String, dynamic>{},
      reason: 'cần bạn trả lời câu hỏi',
    ),
    (
      tool: 'Bash',
      metadata: <String, dynamic>{'command': 'gh auth login'},
      reason: 'yêu cầu nhập mật khẩu/đăng nhập',
    ),
    (
      tool: 'Bash',
      metadata: <String, dynamic>{'command': r'eval "$VAR"'},
      reason: 'không phân tích được lệnh một cách an toàn',
    ),
    (
      tool: 'Edit',
      metadata: <String, dynamic>{'decision': 'deny'},
      reason: 'yêu cầu có quyết định từ chối (deny)',
    ),
    (
      tool: 'Bash',
      metadata: <String, dynamic>{'command': 'while true; do ls'},
      reason: 'lệnh có cú pháp shell phức tạp chưa phân tích được an toàn',
    ),
  ]) {
    testWidgets('chat card explains ${sample.reason}', (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.automation(AgentBackendId.opencode).setAutoAccess(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(AgentBackendId.opencode),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      h.ask(
        PermissionRequest(
          id: 'blocked',
          sessionId: AutomationHarness.session(AgentBackendId.opencode),
          permission: sample.tool,
          metadata: sample.metadata,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Chưa tự duyệt: ${sample.reason}'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Chưa tự duyệt: ${sample.reason}')).dy,
        lessThan(
          tester.getTopLeft(find.byKey(const ValueKey('blocked-once'))).dy,
        ),
      );
      expect(h.opencode.replies, isEmpty);
    });
  }

  testWidgets(
    'controls and card update live through background, loss, synchronization and approval',
    (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      const backend = AgentBackendId.opencode;
      final automation = h.automation(backend);
      await automation.setAutoAccess(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: const MaterialApp(
            home: Scaffold(
              body: SessionAutomationControls(
                chatKey: (serverId: 'server', sessionId: 'ses_chat'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Đang tự duyệt'), findsOneWidget);
      h.container.read(automationForegroundProvider.notifier).set(false);
      final request = h.request(backend, 'paused');
      automation.observe(request, '/project');
      await tester.pumpAndSettle();
      expect(find.text('Tạm dừng: app ở nền'), findsOneWidget);
      automation.setConnected(false);
      h.container.read(automationForegroundProvider.notifier).set(true);
      await tester.pumpAndSettle();
      expect(find.text('Tạm dừng: mất kết nối'), findsOneWidget);
      automation.setConnected(true);
      await tester.pumpAndSettle();
      expect(
        find.text('Tạm dừng: đang đồng bộ lại sau mất kết nối'),
        findsOneWidget,
      );
      automation.snapshot([], '/project');
      automation.observe(h.request(backend, 'merge', merge: true), '/project');
      await tester.pumpAndSettle();
      expect(
        find.text('Bật nhưng chưa duyệt 1 yêu cầu (xem lý do)'),
        findsOneWidget,
      );
      expect(h.opencode.replies, isEmpty);
    },
  );

  testWidgets(
    'permission panels and automatic replies preserve transcript pixels while reading above',
    (tester) async {
      tester.view.physicalSize = const Size(430, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final h = AutomationHarness();
      addTearDown(h.dispose);
      const backend = AgentBackendId.opencode;
      h.opencode.history = List.generate(
        32,
        (i) => textMessage(
          'm$i',
          'Đang đọc tin $i\n${'nội dung\n' * 4}',
          role: 'user',
          created: i,
        ),
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(backend),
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
      final viewport = tester.getRect(list);
      final anchor = find.byKey(const ValueKey('m28'));
      final anchorPosition = tester.getTopLeft(anchor);
      expect(offset, greaterThan(48));
      void expectStable() {
        expect(scroll.offset, closeTo(offset, .1));
        expect(tester.getRect(list), viewport);
        expect(tester.getTopLeft(anchor), anchorPosition);
        expect(find.byKey(const ValueKey('new-messages')), findsNothing);
      }

      final longCommand = List.generate(40, (i) => 'echo line-$i').join('\n');
      h.ask(
        PermissionRequest(
          id: 'long',
          sessionId: AutomationHarness.session(backend),
          permission: 'Bash',
          patterns: [longCommand],
          always: [longCommand],
          metadata: {'command': longCommand},
        ),
      );
      await tester.pumpAndSettle();
      expectStable();
      expect(
        find.descendant(of: list, matching: find.byType(PermissionCard)),
        findsNothing,
      );
      await tester.tap(find.text('Xem đầy đủ'));
      await tester.pumpAndSettle();
      expectStable();
      final panelScroll = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('pending-permission-cards')),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      panelScroll.jumpTo(panelScroll.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Thu gọn'));
      await tester.pumpAndSettle();
      expectStable();
      await tester.tap(find.byKey(const ValueKey('chat-pending-permission')));
      await tester.pumpAndSettle();
      expectStable();
      await tester.tap(find.byKey(const ValueKey('chat-pending-permission')));
      await tester.pumpAndSettle();
      expectStable();

      h.ask(h.request(backend, 'second'));
      await tester.pumpAndSettle();
      expect(find.text('Đang chờ duyệt quyền (2)'), findsOneWidget);
      expectStable();
      await h.automation(backend).setAutoAccess(true);
      await tester.pumpAndSettle();
      expectStable();
      expect(find.byType(PermissionCard), findsNothing);
      expect(h.opencode.replies, hasLength(2));

      h.ask(
        PermissionRequest(
          id: 'inspection',
          sessionId: AutomationHarness.session(backend),
          permission: 'Bash',
          metadata: {'command': workshopInspectionCommand},
        ),
      );
      await tester.pumpAndSettle();
      expectStable();
      expect(h.opencode.replies, hasLength(3));
      expect(h.state(backend).progressEntries, isEmpty);
      expect(h.state(backend).messages, hasLength(32));
      expect(find.textContaining('worktree list --porcelain'), findsNothing);
      expect(find.textContaining('Đã tự duyệt:'), findsNothing);
      await h.automation(backend).setAutoAccess(false);
      h.ask(h.request(backend, 'ended'));
      await tester.pumpAndSettle();
      expectStable();
      await h.chat(backend).refresh();
      await tester.pumpAndSettle();
      expect(find.text('Yêu cầu quyền đã kết thúc'), findsOneWidget);
      expectStable();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'background card shows a reason and native question keeps its manual explanation',
    (tester) async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      const backend = AgentBackendId.opencode;
      await h.automation(backend).setAutoAccess(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.container,
          child: MaterialApp(
            home: ChatScreen(
              serverId: 'server',
              lane: AutomationHarness.lane(backend),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      h.container.read(automationForegroundProvider.notifier).set(false);
      h.ask(h.request(backend, 'background'));
      await tester.pumpAndSettle();
      expect(find.text('Chưa tự duyệt: app đang ở nền'), findsOneWidget);
      h.automation(backend).resolve(h.requestId(backend, 'background'));
      h.lanes.emitEvent(
        OpencodeEvent(
          type: 'question.asked',
          properties: {
            'id': 'native-question',
            'sessionID': AutomationHarness.session(backend),
            'questions': [
              {'question': 'Chọn cách nào?', 'options': []},
            ],
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Chưa tự duyệt: cần bạn trả lời câu hỏi'),
        findsOneWidget,
      );
    },
  );
}
