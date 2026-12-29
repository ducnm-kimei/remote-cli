import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/features/chat/session_automation.dart';

import '../../support/fake_chat.dart';
import 'automation_test_support.dart';

void main() {
  const oc = AgentBackendId.opencode;
  for (final backend in automationBackends) {
    test(
      '${backend.name}: ten bridge Bash audits update one transient counter',
      () async {
        final logs = <OpencodeDiagnostic>[];
        final h = AutomationHarness(
          diagnostics: logs.add,
          bridgeAutomation: true,
          openCodeBridge: true,
        );
        addTearDown(h.dispose);
        await h.open(backend);
        await h.automation(backend).setAutoAccess(true);
        final progress = h.container.listen(
          autoApprovalProgressProvider(AutomationHarness.key(backend)),
          (_, _) {},
        );
        h.setStatus(backend, 'busy');
        final requests = [
          for (var i = 0; i < 10; i++)
            PermissionRequest(
              id: h.requestId(backend, 'bash-$i'),
              sessionId: AutomationHarness.session(backend),
              permission: 'Bash',
              metadata: {'command': 'pwd'},
            ),
        ];
        final revision = h.state(backend).revision;
        final approvals = <AutoPermissionResolution>[];
        final subscription = h.container
            .read(sessionAutomationHubProvider)
            .approvals
            .listen(approvals.add);
        addTearDown(subscription.cancel);
        for (final entry in requests.indexed) {
          final timeline = h.state(backend).agentTimeline;
          // Bridge-owned approvals arrive as audits without exposing a manual
          // permission card. Normalization may rebuild the timeline object,
          // but must never append transcript rows or advance scroll revision.
          h.automated(backend, entry.$2);
          expect(progress.read(), entry.$1 + 1);
          expect(h.state(backend).agentTimeline.items, timeline.items);
          expect(h.state(backend).revision, revision);
        }
        for (final request in requests) {
          h.automated(backend, request);
          h.ask(request);
        }
        h.automation(backend).snapshot(requests, '/project');
        await flushAutomation();
        expect(progress.read(), 10);
        expect(h.replies(backend), isEmpty);
        expect(h.state(backend).progressEntries, isEmpty);
        expect(h.state(backend).progressAnchors, isEmpty);
        expect(approvals, hasLength(10));
        expect(
          approvals.map((approval) => approval.requestId).toSet(),
          requests.map((r) => r.id).toSet(),
        );
        expect(
          approvals.every((approval) => approval.directory.isEmpty),
          isTrue,
        );
        expect(
          logs.map((log) => log.toJson()).toString(),
          isNot(contains('pwd')),
        );
      },
    );
  }

  for (final status in ['idle', 'completed', 'error', 'aborted']) {
    test('$status resets progress and the next run starts at zero', () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(oc);
      await h.automation(oc).setAutoAccess(true);
      final progress = h.container.listen(
        autoApprovalProgressProvider(AutomationHarness.key(oc)),
        (_, _) {},
      );
      h.setStatus(oc, 'busy');
      final request = h.request(oc, 'first');
      h.ask(request);
      await h.automation(oc).settled(request.id);
      h.automated(oc, request);
      expect(progress.read(), 1);
      h.setStatus(oc, status);
      expect(progress.read(), 0);
      h.setStatus(oc, 'busy');
      h.ask(request);
      h.automated(oc, request);
      await flushAutomation();
      expect(progress.read(), 0);
      final next = h.request(oc, 'next');
      h.ask(next);
      await h.automation(oc).settled(next.id);
      h.automated(oc, next);
      expect(progress.read(), 1);
      expect(h.state(oc).progressEntries, isEmpty);
    });
  }

  for (final ending in ['session.idle', 'session.error', 'final answer']) {
    test('$ending removes progress immediately', () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(oc);
      await h.automation(oc).setAutoAccess(true);
      final progress = h.container.listen(
        autoApprovalProgressProvider(AutomationHarness.key(oc)),
        (_, _) {},
      );
      h.setStatus(oc, 'busy');
      final request = h.request(oc, ending);
      h.ask(request);
      await h.automation(oc).settled(request.id);
      h.automated(oc, request);
      expect(progress.read(), 1);
      if (ending == 'final answer') {
        h.lanes.emitEvent(
          chatEvent('message.part.updated', {
            'part': {
              'id': 'final-text',
              'messageID': 'final',
              'type': 'text',
              'text': 'Đã xong.',
            },
          }),
        );
        h.lanes.emitEvent(
          chatEvent('message.updated', {
            'info': {
              'id': 'final',
              'sessionID': AutomationHarness.session(oc),
              'role': 'assistant',
              'time': {'created': 1, 'completed': 2},
            },
          }),
        );
      } else {
        h.lanes.emitEvent(chatEvent(ending));
      }
      expect(progress.read(), 0);
      expect(h.state(oc).progressEntries, isEmpty);
    });
  }

  test(
    'failed and manually approved permissions do not increment progress',
    () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(oc);
      final progress = h.container.listen(
        autoApprovalProgressProvider(AutomationHarness.key(oc)),
        (_, _) {},
      );
      h.setStatus(oc, 'busy');
      final manual = h.request(oc, 'manual');
      h.ask(manual);
      await h.automation(oc).settled(manual.id);
      expect(
        progress.read(),
        0,
        reason: 'a pending request is not an approval',
      );
      await h.chat(oc).replyPermission(manual, PermissionReply.once);
      expect(progress.read(), 0);
      h.automation(oc).resolve(manual.id);
      await h.automation(oc).setAutoAccess(true);
      final evaluation = h.delayOpenCodePermission();
      final failed = h.request(oc, 'failed');
      h.ask(failed);
      evaluation.complete({
        'handled': false,
        'reason': 'bridge approval failed',
      });
      await h.automation(oc).settled(failed.id);
      expect(progress.read(), 0);
      expect(h.replies(oc), hasLength(1)); // Only the explicit manual reply.
      expect(h.state(oc).progressEntries, isEmpty);
    },
  );

  test(
    'late approval from a finished run does not count in the next run',
    () async {
      final h = AutomationHarness(openCodeBridge: true);
      addTearDown(h.dispose);
      await h.open(oc);
      await h.automation(oc).setAutoAccess(true);
      final progress = h.container.listen(
        autoApprovalProgressProvider(AutomationHarness.key(oc)),
        (_, _) {},
      );
      h.setStatus(oc, 'busy');
      final evaluation = h.delayOpenCodePermission();
      final request = h.request(oc, 'late');
      h.ask(request);
      await flushAutomation();
      expect(h.processedOpenCodePermissions, [request.id]);
      h.setStatus(oc, 'idle');
      h.setStatus(oc, 'busy');
      h.automated(oc, request);
      evaluation.complete({'handled': true});
      await h.automation(oc).settled(request.id);
      expect(progress.read(), 0);
      expect(h.state(oc).progressEntries, isEmpty);
    },
  );

  test('reload and reopening chat never replay the approval journal', () async {
    final h = AutomationHarness();
    addTearDown(h.dispose);
    final chat = await h.open(oc);
    await h.automation(oc).setAutoAccess(true);
    final provider = autoApprovalProgressProvider(AutomationHarness.key(oc));
    var progress = h.container.listen(provider, (_, _) {});
    h.setStatus(oc, 'busy');
    for (final id in ['reload', 'reopen']) {
      final request = h.request(oc, id);
      h.ask(request);
      await h.automation(oc).settled(request.id);
      h.automated(oc, request);
      expect(progress.read(), 1, reason: id);
      if (id == 'reload') {
        await h.chat(oc).reload();
      } else {
        progress.close();
        chat.close();
        await h.container.pump();
        await h.open(oc);
        progress = h.container.listen(provider, (_, _) {});
      }
      expect(progress.read(), 0);
      h.automated(oc, request);
      expect(progress.read(), 0, reason: 'duplicate audit after reload/reopen');
      expect(h.state(oc).progressEntries, isEmpty);
      expect(h.state(oc).progressAnchors, isEmpty);
    }
  });

  test('bridge audit progress is isolated by backend and session', () async {
    final h = AutomationHarness(bridgeAutomation: true, openCodeBridge: true);
    addTearDown(h.dispose);
    final counters = {
      for (final backend in automationBackends)
        backend: h.container.listen(
          autoApprovalProgressProvider(AutomationHarness.key(backend)),
          (_, _) {},
        ),
    };
    for (final backend in automationBackends) {
      await h.open(backend);
      h.setStatus(backend, 'busy');
    }
    for (final backend in automationBackends) {
      h.automated(
        backend,
        PermissionRequest(
          id: h.requestId(backend, 'foreign'),
          sessionId: '${AutomationHarness.session(backend)}-other',
          permission: 'Bash',
        ),
      );
    }
    expect(counters.values.map((counter) => counter.read()), [0, 0, 0]);
    for (final entry in automationBackends.indexed) {
      h.automated(entry.$2, h.request(entry.$2, 'own'));
      expect(counters.values.map((counter) => counter.read()), [
        for (var index = 0; index < automationBackends.length; index++)
          index <= entry.$1 ? 1 : 0,
      ]);
      expect(h.replies(entry.$2), isEmpty);
    }
  });

  test('native handled response and its audit only count once', () async {
    final h = AutomationHarness(openCodeBridge: true);
    addTearDown(h.dispose);
    await h.open(oc);
    await h.automation(oc).setAutoAccess(true);
    final progress = h.container.listen(
      autoApprovalProgressProvider(AutomationHarness.key(oc)),
      (_, _) {},
    );
    h.setStatus(oc, 'busy');
    final evaluation = h.delayOpenCodePermission();
    final request = h.request(oc, 'handled');
    h.ask(request);
    await flushAutomation();
    expect(progress.read(), 0);
    evaluation.complete({'handled': true});
    await h.automation(oc).settled(request.id);
    expect(progress.read(), 1);
    h.automated(oc, request);
    expect(progress.read(), 1);
    expect(h.replies(oc), isEmpty);
    expect(h.state(oc).progressEntries, isEmpty);
  });

  test(
    'restored approved attempts are hidden even when history is busy',
    () async {
      final h = AutomationHarness();
      final chat = await h.open(oc);
      await h.automation(oc).setAutoAccess(true);
      final request = h.request(oc, 'restored');
      h.ask(request);
      await h.automation(oc).settled(request.id);
      h.automated(oc, request);
      final saved = h.container.read(
        sessionAutomationProvider(AutomationHarness.key(oc)),
      );
      await h.container
          .read(sessionPolicyStoreProvider)
          .write(
            sessionPolicyKey(AutomationHarness.key(oc)),
            SessionPolicyRecord(policy: saved.policy, attempts: saved.attempts),
          );
      chat.close();
      await h.dispose();
      final restored = AutomationHarness(storage: h.storage);
      addTearDown(restored.dispose);
      restored.opencode.statuses = {
        AutomationHarness.session(oc): OpencodeSessionStatus(type: 'busy'),
      };
      restored.opencode.permissionList = [request];
      final progress = restored.container.listen(
        autoApprovalProgressProvider(AutomationHarness.key(oc)),
        (_, _) {},
      );
      await restored.open(oc);
      expect(restored.state(oc).thinking, isTrue);
      expect(progress.read(), 0);
      expect(restored.state(oc).progressEntries, isEmpty);
      expect(restored.state(oc).progressAnchors, isEmpty);
      expect(restored.replies(oc), isEmpty);
    },
  );
}
