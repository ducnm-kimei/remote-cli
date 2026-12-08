import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/account_handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'fake_account_handoff.dart';

const resumeKey = (serverId: 'server', sessionId: 'claude:source');
Future<void> settleAccountHandoff() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('account group includes hidden and logged-out destinations with recovery reasons', () async {
    final wire = AccountHandoffWire();
    addTearDown(wire.close);
    addTearDown(wire.bus.close);
    wire.accountsFixture[1]['hidden'] = true;
    wire.accountsFixture.add({
      ...wire.accountsFixture.first,
      'id': 'logged-out',
      'label': 'Logged out',
      'loggedIn': false,
    });
    final lane = Lane(
      id: resumeKey.sessionId,
      backend: AgentBackendId.claude,
      accountId: 'claude1',
      title: 'Task',
      directory: '/project',
      projectId: 'p',
      updatedAt: DateTime.now(),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(
          accountHandoffClient(wire, AccountHandoffNativeClient(wire)),
        ),
        lanesControllerProvider('server').overrideWith(
          () =>
              FakeLanesController('server', LaneState(lanes: {lane.id: lane})),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      accountHandoffProvider(resumeKey),
      (_, _) {},
    );
    addTearDown(subscription.close);
    await settleAccountHandoff();
    final targets = container.read(accountHandoffProvider(resumeKey)).targets;
    final hidden = targets
        .where((target) => target.account == 'claude2')
        .firstOrNull;
    expect(hidden, isNotNull);
    expect(hidden?.disabledReason, 'Tài khoản đã ẩn');
    expect(hidden?.recoveryAction, 'Khôi phục');
    final loggedOut = targets.singleWhere(
      (target) => target.account == 'logged-out',
    );
    expect(loggedOut.enabled, isFalse);
    expect(loggedOut.disabledReason, 'Chưa đăng nhập');
    expect(loggedOut.recoveryAction, 'Đăng nhập');
    expect(targets.any((target) => target.identity == 'opencode:'), isTrue);
  });
  for (final failure in ['/info', '/accounts', 'native-options']) {
    test(
      '$failure failure preserves independent handoff destinations',
      () async {
        final wire = AccountHandoffWire()..failedPaths.add(failure);
        addTearDown(wire.close);
        addTearDown(wire.bus.close);
        wire.rows['source']!['error'] = {'code': 'usage_limit'};
        final lane = Lane(
          id: resumeKey.sessionId,
          backend: AgentBackendId.claude,
          title: 'Task',
          directory: '/project',
          projectId: 'p',
          updatedAt: DateTime.now(),
        );
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            laneClientProvider('server').overrideWithValue(
              accountHandoffClient(wire, AccountHandoffNativeClient(wire)),
            ),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          accountHandoffProvider(resumeKey),
          (_, _) {},
        );
        addTearDown(subscription.close);
        await settleAccountHandoff();
        final snapshot = container.read(accountHandoffProvider(resumeKey));
        expect(snapshot.limited, isTrue);
        expect(
          snapshot.targets.map((t) => t.identity),
          contains(
            failure == 'native-options' ? 'claude:claude2' : 'opencode:',
          ),
        );
        expect(
          snapshot.targets.map((t) => t.identity),
          contains(failure == '/info' ? 'claude:claude2' : 'antigravity:'),
        );
        final failedGroup = failure == '/info'
            ? AgentBackendId.antigravity
            : failure == '/accounts'
            ? AgentBackendId.claude
            : AgentBackendId.opencode;
        expect(snapshot.groupErrors.keys, [failedGroup]);
        final previousCalls = wire.calls.length;
        wire.failedPaths.clear();
        await container
            .read(accountHandoffProvider(resumeKey).notifier)
            .refreshGroup(failedGroup);
        final recovered = container.read(accountHandoffProvider(resumeKey));
        expect(recovered.groupErrors, isEmpty);
        expect(
          recovered.targets.map((t) => t.identity),
          containsAll(['claude:claude2', 'opencode:', 'antigravity:']),
        );
        final retries = wire.calls.skip(previousCalls);
        expect(retries.contains('GET /accounts'), failure == '/accounts');
        expect(retries.contains('GET /info'), failure == '/info');
        expect(retries.contains('native-options'), failure == 'native-options');
      },
    );
  }
  test(
    'slow account metadata does not delay independent CLI destinations',
    () async {
      final wire = AccountHandoffWire();
      final gate = Completer<void>();
      wire.gates['/accounts'] = gate;
      addTearDown(wire.close);
      addTearDown(wire.bus.close);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final lane = Lane(
        id: resumeKey.sessionId,
        backend: AgentBackendId.claude,
        title: 'Task',
        directory: '/project',
        projectId: 'p',
        updatedAt: DateTime.now(),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(
            accountHandoffClient(wire, AccountHandoffNativeClient(wire)),
          ),
          lanesControllerProvider('server').overrideWith(
            () => FakeLanesController(
              'server',
              LaneState(lanes: {lane.id: lane}),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        accountHandoffProvider(resumeKey),
        (_, _) {},
      );
      addTearDown(subscription.close);
      await settleAccountHandoff();
      final snapshot = container.read(accountHandoffProvider(resumeKey));
      expect(snapshot.loading, isTrue);
      expect(snapshot.targets.map((t) => t.identity), contains('opencode:'));
      gate.complete();
      await settleAccountHandoff();
    },
  );
  test('double scheduling and restart keep one daemon job; cancellation is explicit', () async {
    final wire = AccountHandoffWire();
    final storage = FakeSecureStore();
    final first = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(storage)],
    );
    final at = DateTime.now().toUtc().add(const Duration(hours: 1));
    final scheduler = first.read(handoffResumeProvider(resumeKey).notifier);
    await Future.wait([
      scheduler.schedule(wire, at),
      scheduler.schedule(wire, at),
    ]);
    expect(wire.resumePosts, 1);
    first.dispose();
    final restarted = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(storage)],
    );
    addTearDown(restarted.dispose);
    final recovered = restarted.read(handoffResumeProvider(resumeKey).notifier);
    await recovered.schedule(wire, at);
    expect(wire.resumePosts, 1);
    expect(
      restarted.read(handoffResumeProvider(resumeKey))?.id,
      'resume-stable',
    );
    await recovered.cancel(wire);
    expect(restarted.read(handoffResumeProvider(resumeKey)), isNull);
    expect(wire.calls, contains('DELETE /sessions/source/resume-at'));
    await wire.bus.close();
    await wire.close();
  });
  test('metadata hides logged-out CLIs; resume_failed after three daemon reschedules restores target selection', () async {
    final wire = AccountHandoffWire()
      ..antigravityLoggedIn = false
      ..nativeLoggedIn = false;
    wire.rows['source']!['error'] = {'code': 'usage_limit'};
    final native = AccountHandoffNativeClient(wire);
    final lane = Lane(
      id: resumeKey.sessionId,
      backend: AgentBackendId.claude,
      title: 'Task',
      directory: '/project',
      projectId: 'p',
      updatedAt: DateTime.now(),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server')
            .overrideWithValue(accountHandoffClient(wire, native)),
        lanesControllerProvider('server').overrideWith(
          () =>
              FakeLanesController('server', LaneState(lanes: {lane.id: lane})),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(handoffRepositoryProvider.future);
    final subscription = container.listen(
      accountHandoffProvider(resumeKey),
      (_, _) {},
    );
    addTearDown(subscription.close);
    await settleAccountHandoff();
    final snapshot = container.read(accountHandoffProvider(resumeKey));
    expect(snapshot.limited, isTrue);
    expect(snapshot.targets.map((t) => t.identity), ['claude:claude2']);
    final scheduler = container.read(handoffResumeProvider(resumeKey).notifier);
    await scheduler.schedule(
      wire,
      DateTime.now().toUtc().add(const Duration(minutes: 1)),
    );
    wire.emit(
      'session.resume_failed',
      data: {'code': 'usage_limit', 'retries': 3},
    );
    await settleAccountHandoff();
    expect(container.read(handoffResumeProvider(resumeKey)), isNull);
    expect(
      container.read(accountHandoffProvider(resumeKey)).error,
      contains('3 lần hẹn lại'),
    );
    expect(wire.resumePosts, 1);
    container.dispose();
    await wire.bus.close();
    await wire.close();
  });
  test('daemon state restores a changed reset without local receipt and clears sent/cancelled jobs', () async {
    final wire = AccountHandoffWire();
    addTearDown(wire.bus.close);
    addTearDown(wire.close);
    final at = DateTime.now().toUtc().add(const Duration(hours: 2));
    wire.resumeJobs['source'] = {
      'id': 'daemon-job',
      'at': at.toIso8601String(),
      'state': 'pending',
      'retries': 2,
    };
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(FakeSecureStore())],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      handoffResumeProvider(resumeKey).notifier,
    );
    expect(await controller.reconcile(wire), 'pending');
    expect(container.read(handoffResumeProvider(resumeKey))?.at, at);
    await controller.schedule(wire, at);
    expect(wire.resumePosts, 0);
    wire.resumeJobs['source']!['state'] = 'sent';
    expect(await controller.reconcile(wire), 'sent');
    expect(container.read(handoffResumeProvider(resumeKey)), isNull);
    wire.resumeJobs.clear();
    expect(await controller.reconcile(wire), isNull);
  });
  test(
    'lost resume response is reconciled before restart can schedule again',
    () async {
      final wire = AccountHandoffWire()..loseResumeResponse = true;
      addTearDown(wire.bus.close);
      addTearDown(wire.close);
      final storage = FakeSecureStore();
      final first = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(storage)],
      );
      final at = DateTime.now().toUtc().add(const Duration(hours: 1));
      await expectLater(
        first
            .read(handoffResumeProvider(resumeKey).notifier)
            .schedule(wire, at),
        throwsA(isA<Exception>()),
      );
      first.dispose();
      final restarted = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(storage)],
      );
      addTearDown(restarted.dispose);
      await restarted
          .read(handoffResumeProvider(resumeKey).notifier)
          .schedule(wire, at);
      expect(wire.resumePosts, 1);
      expect(
        restarted.read(handoffResumeProvider(resumeKey))?.state,
        'pending',
      );
    },
  );
  test('missed resume_failed is read from bridge on reopening chat with no receipt', () async {
    final wire = AccountHandoffWire();
    addTearDown(wire.bus.close);
    addTearDown(wire.close);
    wire.rows['source']!['error'] = {'code': 'usage_limit'};
    wire.resumeJobs['source'] = {
      'id': 'failed-job',
      'at': DateTime.now().toUtc().toIso8601String(),
      'state': 'failed',
      'retries': 3,
    };
    final lane = Lane(
      id: resumeKey.sessionId,
      backend: AgentBackendId.claude,
      title: 'Task',
      directory: '/project',
      projectId: 'p',
      updatedAt: DateTime.now(),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(
          accountHandoffClient(wire, AccountHandoffNativeClient(wire)),
        ),
        lanesControllerProvider('server').overrideWith(
          () =>
              FakeLanesController('server', LaneState(lanes: {lane.id: lane})),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      accountHandoffProvider(resumeKey),
      (_, _) {},
    );
    addTearDown(subscription.close);
    await settleAccountHandoff();
    expect(
      container.read(accountHandoffProvider(resumeKey)).resumeFailed,
      isTrue,
    );
    expect(
      container.read(accountHandoffProvider(resumeKey)).targets,
      isNotEmpty,
    );
    expect(container.read(handoffResumeProvider(resumeKey)), isNull);
    expect(wire.resumePosts, 0);
  });
}
