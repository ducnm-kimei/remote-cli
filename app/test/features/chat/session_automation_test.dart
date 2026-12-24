import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/chat/session_automation.dart';

import 'automation_test_support.dart';

void main() {
  for (final backend in automationBackends) {
    test(
      '$backend never replies from the device, including reconnect',
      () async {
        final h = AutomationHarness();
        addTearDown(h.dispose);
        await h.open(backend);
        final automation = h.automation(backend);
        await automation.setAutoAccess(true);
        h.ask(h.request(backend, 'pending'));
        await flushAutomation();
        expect(h.replies(backend), isEmpty);
        expect(
          h.container
              .read(sessionAutomationProvider(AutomationHarness.key(backend)))
              .visibleRequests,
          hasLength(1),
        );
        automation.setConnected(false);
        automation.setConnected(true);
        automation.completeSynchronization();
        await flushAutomation();
        expect(h.replies(backend), isEmpty);
        expect(automation.beginManual(h.requestId(backend, 'pending')), isTrue);
      },
    );

    test('$backend displays the server reason without reclassifying', () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(backend);
      await h.automation(backend).setAutoAccess(true);
      h.ask(
        PermissionRequest(
          id: h.requestId(backend, 'manual'),
          sessionId: AutomationHarness.session(backend),
          permission: 'Read',
          metadata: const {
            'automationReason': 'yêu cầu nhập mật khẩu/đăng nhập',
          },
        ),
      );
      await flushAutomation();
      final state = h.container.read(
        sessionAutomationProvider(AutomationHarness.key(backend)),
      );
      expect(state.reasons.values.single, 'yêu cầu nhập mật khẩu/đăng nhập');
      expect(
        (state.explain(
          state.visibleRequests.single,
        ) as ExplainedPermissionRequest).reason,
        'yêu cầu nhập mật khẩu/đăng nhập',
      );
      expect(h.replies(backend), isEmpty);
    });

    test('$backend server approval removes cards and ignores replay', () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(backend);
      final automation = h.automation(backend);
      final request = h.request(backend, 'approved');
      h.ask(request);
      await flushAutomation();
      final events = <AutoPermissionResolution>[];
      final subscription = h.container
          .read(sessionAutomationHubProvider)
          .approvals
          .listen(events.add);
      addTearDown(subscription.cancel);
      h.lanes.emitEvent(
        OpencodeEvent(
          type: 'permission.replied',
          properties: {
            'sessionID': request.sessionId,
            'requestID': request.id,
            'automatic': true,
            'label': 'Read',
          },
        ),
      );
      await flushAutomation();
      automation.resolve(request.id, automaticLabel: 'Read');
      h.ask(request);
      await flushAutomation();
      final state = h.container.read(
        sessionAutomationProvider(AutomationHarness.key(backend)),
      );
      expect(state.visibleRequests, isEmpty);
      expect(h.state(backend).requests, isEmpty);
      expect(events, hasLength(1));
      expect(h.replies(backend), isEmpty);
    });
  }
}
