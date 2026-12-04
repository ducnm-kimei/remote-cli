// Explicit, read-only smoke: flutter test test/features/chat/history_local_smoke.dart
// Uses only sessions whose directory is this worktree. No prompts or secrets.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';

void main() {
  test(
    'real local history IDs survive pagination, refresh, reconnect and reopen',
    () async {
      final directory = Directory.current.parent.path;
      final client = OpencodeClient(
        baseUrl: Uri.parse('http://127.0.0.1:4096'),
      );
      final sessions = (await client.sessions(directory))
          .where((session) => session.directory == directory)
          .toList();
      expect(
        sessions,
        isNotEmpty,
        reason: 'No session belonging to this worktree.',
      );
      final session = sessions.first;
      final baseline = await client.messages(
        session.id,
        directory: directory,
        limit: null,
      );
      final expectedIds = baseline.map((message) => message.info.id).toSet();
      final lane = Lane(
        id: session.id,
        title: 'Read-only smoke',
        directory: directory,
        projectId: session.projectId,
        updatedAt: DateTime.utc(2026),
      );
      final lanes = FakeLanesController(
        'local-smoke',
        LaneState(lanes: {session.id: lane}),
      );
      final container = ProviderContainer(
        overrides: [
          laneClientProvider('local-smoke').overrideWithValue(client),
          lanesControllerProvider('local-smoke').overrideWith(() => lanes),
          opencodeDiagnosticsProvider.overrideWithValue((_) {}),
        ],
      );
      addTearDown(container.dispose);
      final key = (serverId: 'local-smoke', sessionId: session.id);
      var pages = 0;
      Future<void> drain() async {
        final controller = container.read(chatControllerProvider(key).notifier);
        await controller.refresh().timeout(const Duration(seconds: 20));
        for (
          var page = 0;
          container.read(chatControllerProvider(key)).hasOlderMessages;
          page++
        ) {
          expect(page, lessThan(40), reason: 'Pagination did not terminate.');
          await controller.loadOlder().timeout(const Duration(seconds: 20));
          pages++;
        }
        final state = container.read(chatControllerProvider(key));
        expect(state.error, isNull);
        final ids = state.messages.map((message) => message.info.id).toList();
        expect(ids.toSet(), containsAll(expectedIds));
        expect(ids.toSet().length, ids.length);
        expect(
          ids,
          (state.messages.toList()..sort(compareChatMessages)).map(
            (message) => message.info.id,
          ),
        );
      }

      var subscription = container.listen(
        chatControllerProvider(key),
        (_, _) {},
      );
      await Future<void>.delayed(Duration.zero);
      await drain();
      await container.read(chatControllerProvider(key).notifier).refresh();
      lanes.emitEvent(chatEvent('reconnected'));
      await drain();
      subscription.close();
      await container.pump();
      subscription = container.listen(chatControllerProvider(key), (_, _) {});
      await Future<void>.delayed(Duration.zero);
      await drain();
      subscription.close();
      // Counts only: never print conversation text, config, headers or errors.
      stdout.writeln(
        'HISTORY SMOKE: OK; baseline=${expectedIds.length}; olderPages=$pages',
      );
    },
    timeout: const Timeout(Duration(seconds: 55)),
  );
}
