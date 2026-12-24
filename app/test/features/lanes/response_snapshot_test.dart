import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/opencode_idle_archive.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

class _History extends FakeLaneClient {
  final calls = <String>[];
  bool offlineHistory = false;
  Completer<void>? gate;
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    calls.add(sessionId);
    expect(limit, 20);
    await gate?.future;
    if (offlineHistory) throw StateError('fixture offline');
    final index = int.parse(sessionId.split('-').last);
    return MessagePage(
      messages: [
        ChatMessage.fromJson({
          'info': {
            'id': '$sessionId-answer',
            'role': 'assistant',
            'finish': 'stop',
            'time': {'completed': 10000 + index},
          },
          'parts': [
            {'type': 'text', 'text': 'Done'},
          ],
        }),
      ],
    );
  }
}

void main() {
  test('unopened sessions retain response order on refresh and restart with a finite lookup budget', () async {
    final storage = FakeSecureStore();
    final client = _History()
      ..projectList = [OpencodeProject(id: 'project', worktree: '/fixture')]
      ..sessionLists = {
        '/fixture': [
          for (var i = 0; i < 12; i++)
            OpencodeSession(
              id: 'session-$i',
              directory: '/fixture',
              projectId: 'project',
              createdAt: DateTime.utc(2025),
              updatedAt: DateTime.utc(2026),
            ),
        ],
      };
    ProviderContainer start() {
      final manager = FakeConnectionManager({
        'server': const ServerConnection(status: ConnectionStatus.ready),
      })..clients['server'] = client;
      return ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(storage),
          sessionCompletionSchedulerProvider.overrideWithValue((_) {}),
          connectionManagerProvider.overrideWith(() => manager),
          sseClientFactoryProvider.overrideWithValue(FakeSseClient.new),
          staleLaneTimerFactoryProvider.overrideWithValue((_, _) => _NoTimer()),
          opencodeIdleArchiveTimerProvider.overrideWithValue(
            (_, _) => _NoTimer(),
          ),
        ],
      );
    }

    Future<void> loaded(ProviderContainer container) async {
      container.read(lanesControllerProvider('server'));
      for (
        var i = 0;
        i < 200 &&
            !container.read(lanesControllerProvider('server')).hasSnapshot;
        i++
      ) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(
        container.read(lanesControllerProvider('server')).hasSnapshot,
        isTrue,
      );
    }

    Future<void> settle() async {
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    // A slow or failing history read neither hides the list nor is recorded.
    client
      ..gate = Completer<void>()
      ..offlineHistory = true;
    final failing = start();
    await loaded(failing);
    client.gate!.complete();
    await settle();
    expect(client.calls, hasLength(8));
    failing.dispose();
    client
      ..gate = null
      ..offlineHistory = false
      ..calls.clear();

    final first = start();
    await loaded(first);
    await settle();
    expect(client.calls, hasLength(8));
    await first.read(lanesControllerProvider('server').notifier).refresh();
    await settle();
    expect(client.calls, hasLength(12));
    final order = first
        .read(lanesControllerProvider('server'))
        .sortedLanes
        .map((lane) => lane.id)
        .toList();
    expect(order.first, 'session-11');
    await first.read(lanesControllerProvider('server').notifier).refresh();
    expect(client.calls, hasLength(12));
    first.dispose();
    client.offlineHistory = true;
    final restarted = start();
    addTearDown(restarted.dispose);
    await loaded(restarted);
    expect(
      restarted
          .read(lanesControllerProvider('server'))
          .sortedLanes
          .map((lane) => lane.id),
      order,
    );
    expect(client.calls, hasLength(12));
  });
}
