import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'fake_handoff.dart';
import 'handoff_controller_test.dart' show flush;
import 'handoff_service_test.dart' show SummaryRunner;

class SnapshotArchiveClient extends ArchiveChatClient {
  Completer<List<OpencodeSession>>? nextSessions;

  @override
  Future<List<OpencodeSession>> sessions(String directory) async {
    final gate = nextSessions;
    nextSessions = null;
    return gate == null ? super.sessions(directory) : gate.future;
  }
}

void main() {
  test('server archive survives an older in-flight snapshot, SSE, refresh and reconnect; restore stays restored', () async {
    final client = SnapshotArchiveClient();
    final runner = SummaryRunner();
    final sse = FakeSseClient(client.baseUrl);
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        sseClientFactoryProvider.overrideWithValue((_) => sse),
        handoffServiceProvider.overrideWithValue(
          HandoffService(runner: runner),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(handoffRepositoryProvider.future);
    final lanes = container.read(lanesControllerProvider('server').notifier);
    await flush();
    final before = [...client.sessionLists[chatLane.directory]!];
    final snapshotGate = Completer<List<OpencodeSession>>();
    client.nextSessions = snapshotGate;
    final oldSnapshot = lanes.refresh();
    await flush();
    final transfer = container
        .read(handoffControllerProvider('server').notifier)
        .transfer(chatLane.id, manual: true);
    await flush();
    expect(client.updates.single.id, chatLane.id);
    snapshotGate.complete(before);
    await oldSnapshot;
    final link = await transfer;
    expect(link?.sourceArchive, SourceArchiveStatus.completed);

    void expectArchived() {
      final state = container.read(lanesControllerProvider('server'));
      expect(state.lanes[chatLane.id]?.archivedAt, isNotNull);
      expect(
        isSessionArchived(state.lanes[chatLane.id]!, const SessionFlags()),
        true,
      );
    }

    expectArchived();
    sse.emit(
      chatEvent('session.updated', {
        'info': {
          'id': chatLane.id,
          'time': {'updated': 1, 'archived': 0},
        },
      }),
    );
    expectArchived();
    await lanes.refresh();
    expectArchived();
    sse.emit(chatEvent('reconnected'));
    await flush();
    expectArchived();
    expect(client.updates, hasLength(1));
    expect(
      client.prompts.where((prompt) => prompt['sessionID'] == link?.newId),
      hasLength(1),
    );

    final archived = container
        .read(lanesControllerProvider('server'))
        .lanes[chatLane.id]!;
    await lanes.archiveLane(archived, restore: true);
    await container
        .read(handoffControllerProvider('server').notifier)
        .recoverPending();
    await lanes.refresh();
    sse.emit(chatEvent('reconnected'));
    await flush();
    expect(
      container
          .read(lanesControllerProvider('server'))
          .lanes[chatLane.id]
          ?.archivedAt,
      isNull,
    );
    expect(client.updates, hasLength(2));
    expect(client.updates.last.restore, true);
    expect(runner.calls, 1);
    expect(client.deletions, isEmpty);
  });
}
