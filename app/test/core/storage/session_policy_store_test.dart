import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/storage/session_policy_store.dart';

import '../../support/fake_secure_store.dart';

void main() {
  const scope = (
    serverId: 'server',
    backend: AgentBackendId.opencode,
    sessionId: 'same',
  );
  test('persists independent flags across restart and isolates all three identity fields', () async {
    final storage = FakeSecureStore();
    final store = SessionPolicyStore(storage);
    expect((await store.read(scope)).policy.autoAccess, isFalse);
    expect((await store.read(scope)).policy.autoMerge, isFalse);
    await store.write(
      scope,
      const SessionPolicyRecord(
        policy: SessionPermissionPolicy(autoAccess: true),
      ),
    );
    final restarted = SessionPolicyStore(storage);
    expect((await restarted.read(scope)).policy.autoAccess, isTrue);
    expect((await restarted.read(scope)).policy.autoMerge, isFalse);
    for (final other in [
      (serverId: 'other', backend: AgentBackendId.opencode, sessionId: 'same'),
      (serverId: 'server', backend: AgentBackendId.claude, sessionId: 'same'),
      (
        serverId: 'server',
        backend: AgentBackendId.antigravity,
        sessionId: 'same',
      ),
      (serverId: 'server', backend: AgentBackendId.opencode, sessionId: 'new'),
      (serverId: 'server', backend: AgentBackendId.opencode, sessionId: 'fork'),
      (
        serverId: 'server',
        backend: AgentBackendId.opencode,
        sessionId: 'handoff',
      ),
    ]) {
      final policy = (await restarted.read(other)).policy;
      expect(policy.autoAccess, isFalse);
      expect(policy.autoMerge, isFalse);
      expect(
        SessionPolicyStore.key(other),
        isNot(SessionPolicyStore.key(scope)),
      );
    }
    await restarted.write(
      scope,
      const SessionPolicyRecord(
        policy: SessionPermissionPolicy(autoMerge: true),
      ),
    );
    final restored = (await store.read(scope)).policy;
    expect(restored.autoAccess, isFalse);
    expect(restored.autoMerge, isTrue);
  });

  test(
    'tuple encoding cannot collide when identity values contain separators',
    () {
      expect(
        SessionPolicyStore.key((
          serverId: 'a:b',
          backend: AgentBackendId.claude,
          sessionId: 'c',
        )),
        isNot(
          SessionPolicyStore.key((
            serverId: 'a',
            backend: AgentBackendId.claude,
            sessionId: 'b:c',
          )),
        ),
      );
    },
  );

  test('approved journal survives restart; uncertain reservations require manual review', () async {
    final storage = FakeSecureStore();
    final store = SessionPolicyStore(storage);
    final at = DateTime.utc(2026, 12, 6);
    await store.write(
      scope,
      SessionPolicyRecord(
        attempts: {
          'approved': AutoPermissionAttempt(
            status: AutoPermissionStatus.approved,
            label: 'Read',
            at: at,
          ),
          'in-flight': AutoPermissionAttempt(
            status: AutoPermissionStatus.reserved,
            label: 'git merge',
            at: at,
          ),
        },
      ),
    );
    final restored = await SessionPolicyStore(storage).read(scope);
    expect(
      restored.attempts['approved']!.status,
      AutoPermissionStatus.approved,
    );
    expect(restored.attempts['in-flight']!.status, AutoPermissionStatus.failed);
    expect(restored.attempts['approved']!.at, at);
    expect(storage.values.values.single, isNot(contains('command')));
  });
}
