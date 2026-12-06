import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/features/chat/session_automation.dart';

import '../../support/fake_chat.dart';
import 'automation_test_support.dart';

void main() {
  const oc = AgentBackendId.opencode;
  for (final backend in AgentBackendId.values) {
    test(
      '${backend.name}: ten Bash approvals only update transient progress once',
      () async {
        final logs = <OpencodeDiagnostic>[];
        final h = AutomationHarness(diagnostics: logs.add);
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
        for (final entry in requests.indexed) {
          h.ask(entry.$2);
          final timeline = h.state(backend).agentTimeline;
          await h.automation(backend).settled(entry.$2.id);
          expect(progress.read(), entry.$1 + 1);
          expect(h.state(backend).agentTimeline, same(timeline));
          expect(h.state(backend).revision, revision);
        }
        for (final request in requests) {
          h.ask(request);
        }
        h.automation(backend).snapshot(requests, '/project');
        await flushAutomation();
        expect(progress.read(), 10);
        expect(h.replies(backend), hasLength(10));
        expect(
          h.replies(backend).every((reply) => reply['reply'] == 'once'),
          isTrue,
        );
        expect(h.state(backend).progressEntries, isEmpty);
        expect(h.state(backend).progressAnchors, isEmpty);
        final approved = logs.where(
          (log) => log.event == 'permission.automation.approved',
        );
        expect(approved, hasLength(10));
        expect(
          approved.map((log) => log.messageId).toSet(),
          requests.map((r) => r.id).toSet(),
        );
        expect(approved.every((log) => log.directory.isEmpty), isTrue);
        expect(
          approved.map((log) => log.toJson()).toString(),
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
      expect(progress.read(), 1);
      h.setStatus(oc, status);
      expect(progress.read(), 0);
      h.setStatus(oc, 'busy');
      h.ask(request);
      await flushAutomation();
      expect(progress.read(), 0);
      final next = h.request(oc, 'next');
      h.ask(next);
      await h.automation(oc).settled(next.id);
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
      await h.chat(oc).replyPermission(manual, PermissionReply.once);
      expect(progress.read(), 0);
      h.automation(oc).resolve(manual.id);
      await h.automation(oc).setAutoAccess(true);
      h.opencode.failReply = true;
      final failed = h.request(oc, 'failed');
      h.ask(failed);
      await h.automation(oc).settled(failed.id);
      expect(progress.read(), 0);
      expect(h.state(oc).progressEntries, isEmpty);
    },
  );

  test(
    'late approval from a finished run does not count in the next run',
    () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(oc);
      await h.automation(oc).setAutoAccess(true);
      final progress = h.container.listen(
        autoApprovalProgressProvider(AutomationHarness.key(oc)),
        (_, _) {},
      );
      h.setStatus(oc, 'busy');
      h.opencode.replyGate = Completer<void>();
      final request = h.request(oc, 'late');
      h.ask(request);
      await flushAutomation();
      h.setStatus(oc, 'idle');
      h.setStatus(oc, 'busy');
      h.opencode.replyGate!.complete();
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
      expect(h.state(oc).progressEntries, isEmpty);
      expect(h.state(oc).progressAnchors, isEmpty);
    }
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
