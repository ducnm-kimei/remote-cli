import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';

import '../../support/fake_secure_store.dart';
import 'handoff_service_test.dart'
    show TransferClient, SummaryRunner, source, selectedModel;

const pendingLink = LaneLink(
  serverId: 's',
  oldId: 'old',
  newId: 'new',
  oldTitle: 'Task',
  newTitle: 'Task (tiếp 1)',
  directory: '/project',
  messageId: 'stable',
  summary: 'summary',
  reason: 'budget',
  initialPrompt: 'continue',
  model: selectedModel,
  agent: 'build',
  sourceArchive: SourceArchiveStatus.pending,
);

void main() {
  test('acknowledged but unwritten marker postpones archive until its message is visible', () async {
    final client = TransferClient()..deferMarker = true;
    final pending = await HandoffService(runner: SummaryRunner()).transfer(
      client: client,
      serverId: 's',
      lane: source,
      model: selectedModel,
      reason: 'manual',
      history: [],
      writeMarker: true,
      saveLink: (_) async {},
    );
    expect(pending.accepted, true);
    expect(pending.markerComplete, false);
    expect(pending.sourceArchive, SourceArchiveStatus.pending);
    expect(client.archives, isEmpty);
    client.receipts['old'] = [
      ChatMessage(
        info: MessageInfo(
          id: pending.markerMessageId!,
          sessionId: 'old',
          role: 'user',
        ),
      ),
    ];
    final completed = await HandoffService().resume(
      client: client,
      link: pending,
      saveLink: (_) async {},
    );
    expect(completed.sourceArchive, SourceArchiveStatus.completed);
    expect(completed.markerComplete, true);
    expect(client.prompts, hasLength(2));
  });

  test(
    'unverified source identity and directory never archive unrelated sessions',
    () async {
      for (final change in [
        {'oldId': 'missing'},
        {'newId': 'old'},
        {'directory': '/another-project'},
      ]) {
        final client = TransferClient();
        final link = LaneLink.fromJson({...pendingLink.toJson(), ...change});
        final result = await HandoffService().resume(
          client: client,
          link: link,
          saveLink: (_) async {},
        );
        expect(result.sourceArchive, SourceArchiveStatus.failed);
        expect(client.archives, isEmpty);
        expect(client.deletes, 0);
      }
    },
  );

  test('lost PATCH and reconciliation responses are resolved from server after restart', () async {
    final client = TransferClient()
      ..loseArchiveResponse = true
      ..failReconciliation = true;
    final pending = await HandoffService().resume(
      client: client,
      link: pendingLink,
      saveLink: (_) async {},
    );
    expect(pending.accepted, true);
    expect(pending.sourceArchive, SourceArchiveStatus.failed);
    expect(client.archivedAt, isNotNull);
    client.failReconciliation = false;
    final done = await HandoffService().resume(
      client: client,
      link: pending,
      saveLink: (_) async {},
    );
    expect(done.sourceArchive, SourceArchiveStatus.completed);
    expect(client.archives, hasLength(1));
    expect(client.prompts, isEmpty);
  });

  test('unsupported PATCH is reported explicitly even if capability metadata claims support', () async {
    final client = TransferClient()
      ..failArchive = true
      ..archiveFailureStatus = 405;
    final link = await HandoffService().resume(
      client: client,
      link: pendingLink,
      saveLink: (_) async {},
    );
    expect(link.sourceArchive, SourceArchiveStatus.unsupported);
    expect(client.deletes, 0);
    expect(client.archivedAt, isNull);
  });

  test('persists link and acceptance before marker, then archives only the source', () async {
    final client = TransferClient();
    final saved = <LaneLink>[];
    final link = await HandoffService(runner: SummaryRunner()).transfer(
      client: client,
      serverId: 's',
      lane: source,
      model: selectedModel,
      reason: 'budget',
      history: [],
      writeMarker: true,
      saveLink: (link) async {
        client.operations.add(
          'save:${link.accepted}:${link.markerComplete}:${link.sourceArchive.name}',
        );
        saved.add(link);
      },
    );
    final changes = client.operations.where(
      (operation) =>
          operation.startsWith('save:') ||
          operation.startsWith('prompt:') ||
          operation.startsWith('marker:') ||
          operation.startsWith('archive:'),
    );
    expect(changes, [
      'save:false:false:pending',
      'prompt:new',
      'save:true:false:pending',
      'marker:old',
      'save:true:true:pending',
      'archive:old:/project',
      'save:true:true:completed',
    ]);
    expect(link.sourceArchive, SourceArchiveStatus.completed);
    expect(client.archives.single, (id: 'old', directory: '/project'));
    expect(client.deletes, 0);
    expect(saved.last.markerComplete, true);
    expect(await client.messages('old', directory: '/project'), isNotEmpty);
  });

  test(
    'create failure and acceptance persistence failure leave source available',
    () async {
      final client = TransferClient()..failCreate = true;
      final service = HandoffService(runner: SummaryRunner());
      Future<LaneLink> transfer(Future<void> Function(LaneLink) save) =>
          service.transfer(
            client: client,
            serverId: 's',
            lane: source,
            model: selectedModel,
            reason: 'budget',
            history: [],
            saveLink: save,
          );
      await expectLater(transfer((_) async {}), throwsStateError);
      expect(client.archives, isEmpty);
      client.failCreate = false;
      await expectLater(
        transfer((link) async {
          if (link.accepted) throw StateError('confirmation not durable');
        }),
        throwsStateError,
      );
      expect(client.archives, isEmpty);
      expect(client.archivedAt, isNull);
    },
  );

  test('timeout after server receipt reconciles stable prompt ID on restart then archives', () async {
    final client = TransferClient()
      ..failPrompt = true
      ..acceptFailedPrompt = true;
    LaneLink? retained;
    Future<void> save(LaneLink link) async {
      retained = link;
    }

    await expectLater(
      HandoffService(runner: SummaryRunner()).transfer(
        client: client,
        serverId: 's',
        lane: source,
        model: selectedModel,
        reason: 'budget',
        history: [],
        writeMarker: true,
        saveLink: save,
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(retained?.accepted, false);
    expect(client.archives, isEmpty);
    client.failPrompt = false;
    final link = await HandoffService().resume(
      client: client,
      link: retained!,
      saveLink: save,
    );
    expect(link.sourceArchive, SourceArchiveStatus.completed);
    expect(
      client.prompts.where((prompt) => prompt['id'] == 'new'),
      hasLength(1),
    );
    expect(client.prompts.last['id'], 'old');
    expect(client.creates, 1);
  });

  test(
    'archive HTTP failure preserves accepted successor and retry only archives',
    () async {
      final client = TransferClient()..failArchive = true;
      LaneLink retained = pendingLink;
      Future<void> save(LaneLink link) async {
        retained = link;
      }

      final failed = await HandoffService().resume(
        client: client,
        link: retained,
        saveLink: save,
      );
      expect(failed.accepted, true);
      expect(failed.sourceArchive, SourceArchiveStatus.failed);
      expect(failed.archiveMessage, contains('Đã bàn giao'));
      expect(client.prompts, isEmpty);
      client.failArchive = false;
      final done = await HandoffService().resume(
        client: client,
        link: retained,
        saveLink: save,
      );
      expect(done.sourceArchive, SourceArchiveStatus.completed);
      expect(client.prompts, isEmpty);
      expect(client.creates, 0);
      expect(client.archives, hasLength(2));
    },
  );

  for (final waiting in ['busy', 'permission', 'question']) {
    test(
      'source $waiting postpones archive and resumes without redelivery',
      () async {
        final client = TransferClient();
        if (waiting == 'busy') client.sourceBusy = true;
        if (waiting == 'permission') {
          client.permissions.add(
            const PendingRequest(id: 'p', sessionId: 'old'),
          );
        }
        if (waiting == 'question') {
          client.questions.add(const PendingRequest(id: 'q', sessionId: 'old'));
        }
        // Unrelated sessions never block the verified handoff source.
        client.permissions.add(
          const PendingRequest(id: 'other', sessionId: 'unrelated'),
        );
        var link = await HandoffService().resume(
          client: client,
          link: pendingLink,
          saveLink: (_) async {},
        );
        expect(link.sourceArchive, SourceArchiveStatus.waiting);
        expect(client.archives, isEmpty);
        client.sourceBusy = false;
        client.permissions.removeWhere((request) => request.sessionId == 'old');
        client.questions.clear();
        link = await HandoffService().resume(
          client: client,
          link: link,
          saveLink: (_) async {},
        );
        expect(link.sourceArchive, SourceArchiveStatus.completed);
        expect(client.prompts, isEmpty);
      },
    );
  }

  test('source restarting after marker is rechecked before PATCH; marker stays durable', () async {
    final client = TransferClient()..busyAfterMarker = true;
    var link = await HandoffService(runner: SummaryRunner()).transfer(
      client: client,
      serverId: 's',
      lane: source,
      model: selectedModel,
      reason: 'manual',
      history: [],
      writeMarker: true,
      saveLink: (_) async {},
    );
    expect(link.accepted, true);
    expect(link.sourceArchive, SourceArchiveStatus.waiting);
    expect(link.markerComplete, true);
    expect(client.archives, isEmpty);
    client.sourceBusy = false;
    link = await HandoffService().resume(
      client: client,
      link: link,
      saveLink: (_) async {},
    );
    expect(link.sourceArchive, SourceArchiveStatus.completed);
    expect(client.prompts, hasLength(2));
    expect(client.creates, 1);
  });

  test(
    'lost marker response waits and reconciles its stable ID before archiving',
    () async {
      final client = TransferClient()
        ..failMarker = true
        ..acceptFailedMarker = true;
      var link = await HandoffService(runner: SummaryRunner()).transfer(
        client: client,
        serverId: 's',
        lane: source,
        model: selectedModel,
        reason: 'manual',
        history: [],
        writeMarker: true,
        saveLink: (_) async {},
      );
      expect(link.sourceArchive, SourceArchiveStatus.failed);
      expect(link.markerComplete, false);
      expect(client.archives, isEmpty);
      client.failMarker = false;
      link = await HandoffService().resume(
        client: client,
        link: link,
        saveLink: (_) async {},
      );
      expect(link.markerComplete, true);
      expect(link.sourceArchive, SourceArchiveStatus.completed);
      expect(client.prompts, hasLength(2));
    },
  );

  test('lost PATCH response reconciles server archive and never overwrites later restore', () async {
    final client = TransferClient()..loseArchiveResponse = true;
    final service = HandoffService();
    final link = await service.resume(
      client: client,
      link: pendingLink,
      saveLink: (_) async {},
    );
    expect(link.sourceArchive, SourceArchiveStatus.completed);
    expect(client.archives, hasLength(1));
    client.archivedAt =
        null; // User explicitly restores after cleanup completed.
    final restarted = LaneLink.fromJson(
      jsonDecode(jsonEncode(link.toJson())) as Map<String, dynamic>,
    );
    await HandoffService().resume(
      client: client,
      link: restarted,
      saveLink: (_) async {},
    );
    expect(client.archives, hasLength(1));
    expect(client.archivedAt, isNull);
  });

  test('completion storage failure reconciles server on restart without another PATCH', () async {
    final client = TransferClient();
    var retained = pendingLink;
    final link = await HandoffService().resume(
      client: client,
      link: retained,
      saveLink: (next) async {
        if (next.sourceArchive == SourceArchiveStatus.completed) {
          throw StateError('disk full');
        }
        retained = next;
      },
    );
    expect(link.accepted, true);
    expect(link.sourceArchive, SourceArchiveStatus.failed);
    expect(client.archives, hasLength(1));
    final done = await HandoffService().resume(
      client: client,
      link: retained,
      saveLink: (_) async {},
    );
    expect(done.sourceArchive, SourceArchiveStatus.completed);
    expect(client.archives, hasLength(1));
  });

  test('unsupported archive is explicit, survives persistence, and never deletes source', () async {
    final client = TransferClient()..archiveSupported = false;
    final link = await HandoffService().resume(
      client: client,
      link: pendingLink,
      saveLink: (_) async {},
    );
    expect(link.sourceArchive, SourceArchiveStatus.unsupported);
    expect(link.archiveMessage, contains('chưa hỗ trợ lưu trữ'));
    expect(link.retrySourceArchive, false);
    expect(client.deletes, 0);
    expect(client.archives, isEmpty);
    client.archiveSupported =
        true; // A subsequent reconnect can see an upgrade.
    expect(
      (await HandoffService().resume(
        client: client,
        link: link,
        saveLink: (_) async {},
      )).sourceArchive,
      SourceArchiveStatus.completed,
    );
  });

  test('old lane_links.v1 remains readable and only interrupted legacy delivery opts into cleanup', () async {
    final oldJson = pendingLink.toJson()
      ..remove('sourceArchive')
      ..remove('markerMessageId')
      ..remove('markerComplete');
    final store = FakeSecureStore()
      ..values['lane_links.v1'] = jsonEncode([oldJson]);
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    final old = (await container.read(handoffRepositoryProvider.future))
        .outgoing('s', 'old')!;
    expect(old.accepted, true);
    expect(old.sourceArchive, SourceArchiveStatus.notRequested);
    expect(old.needsSourceArchive, false);
    final interrupted = LaneLink.fromJson({...oldJson, 'accepted': false});
    expect(interrupted.sourceArchive, SourceArchiveStatus.pending);
    final client = TransferClient();
    expect(
      (await HandoffService().resume(
        client: client,
        link: interrupted,
        saveLink: (_) async {},
      )).sourceArchive,
      SourceArchiveStatus.completed,
    );
    expect(client.prompts.single['messageId'], 'stable');
  });
}
