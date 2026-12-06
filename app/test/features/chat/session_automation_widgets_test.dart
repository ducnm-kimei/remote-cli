import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/chat/session_automation_controls.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'automation_test_support.dart';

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
    'auto reply never flashes a permission card and adds only a small timeline line',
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
      h.opencode.replyGate = Completer<void>();
      h.ask(h.request(AgentBackendId.opencode, 'p'));
      await tester.pump();
      expect(find.byType(PermissionCard), findsNothing);
      h.opencode.replyGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.text('Đã tự duyệt: Read'), findsOneWidget);
      expect(find.textContaining('private-input'), findsNothing);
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
}
