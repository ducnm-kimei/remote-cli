import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/features/chat/session_automation.dart';

import 'automation_test_support.dart';

void main() {
  for (final supported in [false, true]) {
    test(
      'bridge supported=$supported keeps manual replies available and never races the server',
      () async {
        const backend = AgentBackendId.claude;
        final h = AutomationHarness(bridgeAutomation: supported);
        addTearDown(h.dispose);
        await h.open(backend);
        final automation = h.automation(backend);
        await automation.setAutoAccess(true);
        h.ask(h.request(backend, 'pending'));
        await flushAutomation();
        expect(h.replies(backend), isEmpty);
        final state = h.container.read(
          sessionAutomationProvider(AutomationHarness.key(backend)),
        );
        expect(state.visibleRequests, hasLength(1));
        expect(
          state.reasons.values.single,
          contains(
            supported ? 'bridge chưa cung cấp lý do' : 'backend chưa hỗ trợ',
          ),
        );
        expect(automation.beginManual(h.requestId(backend, 'pending')), isTrue);
        expect(
          automation.beginManual(h.requestId(backend, 'pending')),
          isFalse,
        );
        automation.manualFailed(h.requestId(backend, 'pending'));
        expect(automation.beginManual(h.requestId(backend, 'pending')), isTrue);
      },
    );
  }

  test('no chat is needed to send session flags to the bridge', () async {
    const backend = AgentBackendId.antigravity;
    final h = AutomationHarness(bridgeAutomation: true);
    addTearDown(h.dispose);
    await h.automation(backend).restored;
    await h.automation(backend).setAutoAccess(true);
    await flushAutomation();
    expect(h.antigravity.automationWrites.last['autoAccess'], isTrue);
    expect(h.replies(backend), isEmpty);
  });
}
