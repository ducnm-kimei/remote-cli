import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/chat/session_automation_controls.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';

import '../../support/fake_bypass_bridge.dart';
import 'automation_test_support.dart';

void main() {
  testWidgets('server bypass replaces the two automation switches', (
    tester,
  ) async {
    final bridge = BypassBridgeClient(true);
    final h = AutomationHarness(transport: bridge.connection);
    addTearDown(h.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: h.container,
        child: MaterialApp(
          home: Scaffold(
            body: SessionAutomationControls(
              chatKey: AutomationHarness.key(AgentBackendId.claude),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Đang bỏ qua quyền (cài đặt server)'), findsOneWidget);
    expect(find.byKey(const ValueKey('auto-access')), findsNothing);
    expect(find.byKey(const ValueKey('auto-merge')), findsNothing);

    bridge.enabled = false;
    h.container.invalidate(bypassPermissionsProvider('server'));
    await tester.pumpAndSettle();
    expect(find.text('Đang bỏ qua quyền (cài đặt server)'), findsNothing);
    expect(find.byKey(const ValueKey('auto-access')), findsOneWidget);
    expect(find.byKey(const ValueKey('auto-merge')), findsOneWidget);
  });

  testWidgets(
    'bridge manual reason is displayed; resolution removes pending card/count',
    (tester) async {
      const backend = AgentBackendId.claude;
      final h = AutomationHarness(bridgeAutomation: true);
      addTearDown(h.dispose);
      await h.automation(backend).restored;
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
      h.ask(
        PermissionRequest(
          id: h.requestId(backend, 'manual'),
          sessionId: AutomationHarness.session(backend),
          permission: 'Bash',
          metadata: const {
            'command': 'git merge topic',
            'automationReason': 'lệnh merge — Auto merge đang tắt',
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Chưa tự duyệt: lệnh merge — Auto merge đang tắt'),
        findsOneWidget,
      );
      expect(find.text('Đang chờ duyệt quyền (1)'), findsOneWidget);
      h.lanes.emitEvent(
        OpencodeEvent(
          type: 'permission.replied',
          properties: {
            'sessionID': AutomationHarness.session(backend),
            'requestID': h.requestId(backend, 'manual'),
            'automatic': true,
            'label': 'git merge',
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.textContaining('Đang chờ duyệt quyền ('), findsNothing);
      expect(h.replies(backend), isEmpty);
    },
  );

  testWidgets(
    'native arrival before bridge reply stays hidden and is processed once',
    (tester) async {
      const backend = AgentBackendId.opencode;
      final h = AutomationHarness(openCodeBridge: true);
      addTearDown(h.dispose);
      await h.automation(backend).restored;
      await h.automation(backend).setAutoAccess(true);
      final gate = h.delayOpenCodePermission();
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
      final request = h.request(backend, 'native-race');
      h.ask(request);
      h.ask(request);
      await tester.pumpAndSettle();
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.textContaining('Đang chờ duyệt quyền ('), findsNothing);
      expect(h.processedOpenCodePermissions, ['native-race']);
      var settled = false;
      final finished = h
          .automation(backend)
          .settled(request.id)
          .then((_) => settled = true);
      await tester.pump();
      expect(
        settled,
        isFalse,
      ); // Notification gateway must await the server verdict.
      gate.complete({'handled': true, 'decision': 'once', 'reason': null});
      await tester.pumpAndSettle();
      await finished;
      final automation = h.container.read(
        sessionAutomationProvider(AutomationHarness.key(backend)),
      );
      expect(automation.hides(request.id), isTrue);
      expect(
        automation.attempts[request.id]?.status,
        AutoPermissionStatus.approved,
      );
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.textContaining('Đang chờ duyệt quyền ('), findsNothing);
      expect(h.replies(backend), isEmpty);
    },
  );

  testWidgets('native manual verdict reveals its card with the server reason', (
    tester,
  ) async {
    const backend = AgentBackendId.opencode;
    final h = AutomationHarness(openCodeBridge: true);
    addTearDown(h.dispose);
    await h.automation(backend).restored;
    await h.automation(backend).setAutoAccess(true);
    final gate = h.delayOpenCodePermission();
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
    h.ask(h.request(backend, 'native-merge', merge: true));
    await tester.pumpAndSettle();
    expect(find.byType(PermissionCard), findsNothing);
    gate.complete({
      'handled': false,
      'decision': 'ask',
      'reason': 'lệnh merge — Auto merge đang tắt',
    });
    await tester.pumpAndSettle();
    expect(find.byType(PermissionCard), findsOneWidget);
    expect(
      find.text('Chưa tự duyệt: lệnh merge — Auto merge đang tắt'),
      findsOneWidget,
    );
    expect(find.text('Đang chờ duyệt quyền (1)'), findsOneWidget);
    expect(h.replies(backend), isEmpty);
  });

  testWidgets('server-only approvals never introduce a permission card', (
    tester,
  ) async {
    const backend = AgentBackendId.claude;
    final h = AutomationHarness(bridgeAutomation: true);
    addTearDown(h.dispose);
    await h.automation(backend).restored;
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
    for (var index = 0; index < 4; index++) {
      h.lanes.emitEvent(
        OpencodeEvent(
          type: 'permission.replied',
          properties: {
            'sessionID': AutomationHarness.session(backend),
            'requestID': h.requestId(backend, 'approved-$index'),
            'automatic': true,
            'label': 'bash',
          },
        ),
      );
      await tester.pump();
      expect(find.byType(PermissionCard), findsNothing);
      expect(find.textContaining('Đang chờ duyệt quyền ('), findsNothing);
    }
    expect(find.text('Đã tự duyệt 4 yêu cầu'), findsOneWidget);
    expect(h.replies(backend), isEmpty);
  });
}
