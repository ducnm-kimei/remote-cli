import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_secure_store.dart';
import 'automation_test_support.dart';

void main() {
  const backend = AgentBackendId.claude;
  final key = AutomationHarness.key(backend);

  test('a capable bridge receives flags and owns approval', () async {
    final h = AutomationHarness(bridgeAutomation: true);
    addTearDown(h.dispose);
    await h.open(backend);
    await flushAutomation();
    expect(h.claude.automationWrites, isEmpty);

    await h.automation(backend).setAutoAccess(true);
    await flushAutomation();
    expect(h.claude.automationWrites.last, {
      'autoAccess': true,
      'autoMerge': null,
    });
    final state = h.container.read(sessionAutomationProvider(key));
    expect(state.bridgeManaged, isTrue);
    expect(state.policy.autoAccess, isTrue);

    // The bridge resolves this request; the app must not post a duplicate reply.
    h.ask(h.request(backend, 'bridge-owned'));
    await flushAutomation();
    expect(h.replies(backend), isEmpty);
  });

  test(
    'the bridge is authoritative over an acknowledged local cache',
    () async {
      final storage = FakeSecureStore();
      await SessionPolicyStore(storage).write(
        sessionPolicyKey(key),
        const SessionPolicyRecord(
          policy: SessionPermissionPolicy(autoAccess: true),
        ),
      );
      final h = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h.dispose);
      await h.open(backend);
      await flushAutomation();
      expect(h.claude.automationWrites, isEmpty);
      expect(
        h.container.read(sessionAutomationProvider(key)).policy.autoAccess,
        isFalse,
      );
    },
  );

  test(
    'an unreadable device cache cannot block authoritative server flags',
    () async {
      final storage = FakeSecureStore()..failReads = true;
      final h = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h.dispose);
      await h.automation(backend).restored;
      await h.automation(backend).setAutoAccess(true);
      await flushAutomation();
      expect(h.claude.automationWrites.last['autoAccess'], isTrue);
      expect(
        h.container.read(sessionAutomationProvider(key)).bridgeManaged,
        isTrue,
      );
      expect(
        h.container.read(sessionAutomationProvider(key)).policy.autoAccess,
        isTrue,
      );
    },
  );

  test('changing access preserves the bridge explicit merge flag', () async {
    final h = AutomationHarness(bridgeAutomation: true);
    addTearDown(h.dispose);
    h.claude.automation = BridgeAutomationState.fromJson({
      'autoAccess': false,
      'autoMerge': true,
      'autoAccessSource': 'session',
      'autoMergeSource': 'session',
    });
    await h.open(backend);
    await flushAutomation();
    await h.automation(backend).setAutoAccess(true);
    await flushAutomation();
    expect(h.claude.automationWrites.last, {
      'autoAccess': true,
      'autoMerge': null,
    });
    expect(
      h.container.read(sessionAutomationProvider(key)).policy.autoMerge,
      isTrue,
    );
  });

  test(
    'bridge inheritance is shown and an explicit child switch wins',
    () async {
      final h = AutomationHarness(bridgeAutomation: true);
      addTearDown(h.dispose);
      h.claude.automation = BridgeAutomationState.fromJson({
        'autoAccess': true,
        'autoMerge': false,
        'autoAccessSource': 'parent',
        'autoMergeSource': 'parent',
        'parentSessionId': 'claude:parent',
      });
      await h.open(backend);
      await flushAutomation();
      final inherited = h.container.read(sessionAutomationProvider(key));
      expect(inherited.bridgeManaged, isTrue);
      expect(inherited.policy.autoAccess, isTrue);
      expect(inherited.followsAccess, isTrue);
      expect(inherited.followsMerge, isTrue);

      await h.automation(backend).setAutoMerge(true);
      await flushAutomation();
      expect(h.claude.automationWrites.last, {
        'autoAccess': null,
        'autoMerge': true,
      });
      final explicit = h.container.read(sessionAutomationProvider(key));
      expect(explicit.policy.autoAccess, isTrue);
      expect(explicit.policy.autoMerge, isTrue);
      expect(explicit.followsAccess, isTrue);
      expect(explicit.followsMerge, isFalse);
    },
  );

  test(
    'a choice made while disconnected is synced when the client returns',
    () async {
      final storage = FakeSecureStore();
      final h = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h.dispose);
      await h.open(backend);
      await flushAutomation();
      await h.automation(backend).setAutoAccess(true);
      await flushAutomation();
      expect(h.claude.automationWrites.last, {
        'autoAccess': true,
        'autoMerge': null,
      });

      h.setClientAvailable(false);
      await flushAutomation();
      expect(h.container.read(laneClientProvider('server')), isNull);
      await h.automation(backend).setAutoAccess(false);
      await flushAutomation();
      expect(
        h.container.read(sessionAutomationProvider(key)).policy.autoAccess,
        isFalse,
      );

      // Reopening with the bridge still explicitly on must send the persisted
      // off choice rather than adopt the old bridge value.
      final h2 = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h2.dispose);
      h2.claude.automation = BridgeAutomationState.fromJson({
        'autoAccess': true,
        'autoMerge': false,
        'autoAccessSource': 'session',
        'autoMergeSource': 'default',
      });
      await h2.open(backend);
      await flushAutomation();
      expect(h2.claude.automationWrites.last, {
        'autoAccess': false,
        'autoMerge': null,
      });
      expect(
        h2.container.read(sessionAutomationProvider(key)).policy.autoAccess,
        isFalse,
      );
    },
  );

  test(
    'a failed off choice is retried on reconnect and beats the old bridge flag',
    () async {
      final storage = FakeSecureStore();
      final h = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h.dispose);
      await h.open(backend);
      await flushAutomation();
      await h.automation(backend).setAutoAccess(true);
      await flushAutomation();
      expect(h.claude.automationWrites.last, {
        'autoAccess': true,
        'autoMerge': null,
      });

      h.claude.failAutomation = true;
      await h.automation(backend).setAutoAccess(false);
      await flushAutomation();
      final failed = h.container.read(sessionAutomationProvider(key));
      expect(failed.policy.autoAccess, isFalse);
      expect(failed.error, contains('có thể vẫn đang theo cờ cũ'));
      h.ask(h.request(backend, 'failed-off'));
      await flushAutomation();
      expect(h.replies(backend), isEmpty);

      // A fresh controller must resend the unconfirmed off choice even though
      // the bridge still reports an explicit on flag.
      final h2 = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h2.dispose);
      h2.claude.automation = BridgeAutomationState.fromJson({
        'autoAccess': true,
        'autoMerge': false,
        'autoAccessSource': 'session',
        'autoMergeSource': 'default',
      });
      await h2.open(backend);
      await flushAutomation();
      expect(h2.claude.automationWrites.last, {
        'autoAccess': false,
        'autoMerge': null,
      });
      expect(
        h2.container.read(sessionAutomationProvider(key)).policy.autoAccess,
        isFalse,
      );

      // The acknowledgement is durable: a later controller keeps it off.
      final h3 = AutomationHarness(storage: storage, bridgeAutomation: true);
      addTearDown(h3.dispose);
      h3.claude.automation = h2.claude.automation;
      await h3.open(backend);
      await flushAutomation();
      expect(
        h3.container.read(sessionAutomationProvider(key)).policy.autoAccess,
        isFalse,
      );
    },
  );

  test(
    'a failed bridge send stays manual without a second approval owner',
    () async {
      final h = AutomationHarness(bridgeAutomation: true);
      addTearDown(h.dispose);
      await h.open(backend);
      await flushAutomation();
      h.claude.failAutomation = true;
      await h.automation(backend).setAutoAccess(true);
      await flushAutomation();
      final state = h.container.read(sessionAutomationProvider(key));
      expect(state.error, contains('Không gửi được cờ xuống bridge'));
      expect(state.bridgeManaged, isFalse);

      h.ask(h.request(backend, 'fallback'));
      await flushAutomation();
      expect(h.replies(backend), isEmpty);
      expect(
        h.container.read(sessionAutomationProvider(key)).visibleRequests,
        hasLength(1),
      );
    },
  );
}
