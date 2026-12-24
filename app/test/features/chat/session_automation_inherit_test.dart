import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

void main() {
  late FakeSecureStore storage;

  ProviderContainer open({Map<String, String> parents = const {}}) {
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(storage),
        laneClientProvider('s').overrideWithValue(FakeChatClient()),
        lanesControllerProvider('s').overrideWith(
          () => FakeLanesController('s', LaneState(sessionParents: parents)),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<SessionAutomationController> automation(
    ProviderContainer container,
    String id,
  ) async {
    final controller = container.read(
      sessionAutomationProvider((serverId: 's', sessionId: id)).notifier,
    );
    await controller.restored;
    return controller;
  }

  setUp(() => storage = FakeSecureStore());

  test('child follows its parent until the user picks a mode', () async {
    final container = open(parents: {'child': 'root', 'grandchild': 'child'});
    final root = await automation(container, 'root');
    await root.setAutoAccess(true);
    final grandchild = await automation(container, 'grandchild');
    final child = await automation(container, 'child');
    expect(child.currentPolicy.autoAccess, isTrue);
    expect(grandchild.currentPolicy.autoAccess, isTrue);

    await root.setAutoAccess(false);
    await Future<void>.delayed(Duration.zero);
    expect(child.currentPolicy.autoAccess, isFalse);
    expect(grandchild.currentPolicy.autoAccess, isFalse);

    await child.setAutoMerge(true);
    await root.setAutoAccess(true);
    await Future<void>.delayed(Duration.zero);
    // Each switch follows independently: only Auto merge was pinned here.
    expect(child.currentPolicy.autoAccess, isTrue);
    expect(child.currentPolicy.autoMerge, isTrue);
  });

  test('successor inherits from the session it continues', () async {
    final first = open();
    await first
        .read(handoffRepositoryProvider.notifier)
        .link(
          const LaneLink(
            serverId: 's',
            oldId: 'old',
            newId: 'new',
            oldTitle: 'Task',
            newTitle: 'Task',
            directory: '/p',
            messageId: 'm',
            summary: 'summary',
            reason: 'budget',
          ),
        );
    await (await automation(first, 'old')).setAutoAccess(true);
    // A restart reads the same durable choices.
    final next = await automation(open(), 'new');
    expect(next.currentPolicy.autoAccess, isTrue);
    expect(next.currentPolicy.autoMerge, isFalse);
  });

  test('a parent cycle grants nothing and does not hang', () async {
    final container = open(parents: {'a': 'b', 'b': 'a'});
    expect((await automation(container, 'a')).currentPolicy.autoAccess, false);
  });
}
