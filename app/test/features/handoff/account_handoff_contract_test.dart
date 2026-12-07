import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/storage/session_policy_store.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_notifications.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'fake_account_handoff.dart';
import 'handoff_service_test.dart' show SummaryRunner;

void main() {
  for (final tree in ['fresh', 'direct', 'worker', 'sibling']) {
    test(
      'HTTP handoff archive uses $tree tree and retries cleanup without resending',
      () async {
        final direct = tree == 'direct' || tree == 'sibling';
        final hasWorker = tree == 'worker' || tree == 'sibling';
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final bridge = RcBridgeClient(
          baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
          password: 'fixture',
        );
        const sourceId = 'claude:account:source';
        const destinationId = 'antigravity:remote:destination';
        final source = AccountHandoffWire.sessionRow(
          sourceId,
          'claude',
          account: 'claude1',
        );
        final destination = AccountHandoffWire.sessionRow(
          destinationId,
          'antigravity',
        );
        final archiveBodies = <Map<String, dynamic>>[];
        final ledger = [
          if (direct)
            {
              'opener': {'backend': 'claude', 'id': sourceId},
              'opened': {'backend': 'antigravity', 'id': destinationId},
            },
          if (hasWorker)
            {
              'opener': {'backend': 'claude', 'id': sourceId},
              'opened': {'backend': 'opencode', 'id': 'ses_worker'},
            },
        ];
        var creates = 0, prompts = 0;
        var received = false, archived = false, workerClosed = false;
        server.listen((request) async {
          final raw = await utf8.decoder.bind(request).join();
          final body = raw.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(raw) as Map<String, dynamic>;
          final path = request.uri.pathSegments;
          request.response.headers.contentType = ContentType.json;
          Object response;
          if (path.first == 'accounts') {
            response = [];
          } else if (path.first == 'permissions') {
            response = [];
          } else if (path.first == 'session-links') {
            response = {'degraded': false, 'edges': ledger};
          } else if (path.length == 1 && request.method == 'POST') {
            creates++;
            response = destination;
          } else if (path.last == 'handoff-packet') {
            response = {'packetId': 'p', 'continuationPrompt': 'PHA 0 → PHA 1'};
          } else if (path.last == 'messages') {
            response = [
              if (received)
                {
                  'id': 'receipt',
                  'role': 'user',
                  'createdAt': '2026-12-07T00:00:00Z',
                  'parts': <Object>[],
                },
            ];
          } else if (path.last == 'prompt') {
            prompts++;
            received = true;
            response = {'id': body['id'], 'accepted': true, 'duplicate': false};
          } else if (request.method == 'PATCH') {
            expect(path, ['sessions', sourceId]);
            expect(received, isTrue);
            archiveBodies.add(body);
            if (hasWorker && !workerClosed) {
              request.response.statusCode = 409;
              response = {
                'error': {
                  'code': 'session_children_open',
                  'message': 'Còn phiên con đang mở.',
                },
              };
            } else {
              archived = true;
              response = {
                ...source,
                'archived': true,
                'archivedAt': '2026-12-07T01:00:00Z',
              };
            }
          } else {
            response = {
              ...source,
              if (archived) ...{
                'archived': true,
                'archivedAt': '2026-12-07T01:00:00Z',
              },
            };
          }
          request.response.write(jsonEncode(response));
          await request.response.close();
        });
        final client = MultiAgentClient(
          opencode: null,
          bridge: bridge,
          backends: {
            for (final backend in [
              AgentBackendId.claude,
              AgentBackendId.antigravity,
            ])
              backend: BridgeSessionClient(
                bridge,
                backend,
                BridgeBackendInfo.fromJson({
                  'id': backend.name,
                  'installed': true,
                  'capabilities': {
                    'sessions': true,
                    'history': true,
                    'prompt': true,
                    'permissions': true,
                    'archive': true,
                  },
                }),
              ),
          },
        );
        LaneLink? persisted;
        Future<void> save(LaneLink link) async {
          persisted = LaneLink.fromJson(
            jsonDecode(jsonEncode(link.toJson())) as Map<String, dynamic>,
          );
        }

        try {
          final link = await HandoffService().transfer(
            client: client,
            bridge: bridge,
            serverId: 'server',
            lane: const OpencodeSession(
              id: 'claude:$sourceId',
              backend: AgentBackendId.claude,
              directory: '/project',
            ),
            target: const HandoffTarget(
              backend: AgentBackendId.antigravity,
              label: 'Antigravity',
            ),
            reason: 'manual',
            saveLink: save,
          );
          expect(link.accepted, isTrue);
          expect(
            link.sourceArchive,
            hasWorker
                ? SourceArchiveStatus.waiting
                : SourceArchiveStatus.completed,
          );
          expect(persisted!.accepted, isTrue);
          expect(archived, !hasWorker);
          workerClosed = true;
          final recovered = await HandoffService().resume(
            client: client,
            bridge: bridge,
            link: persisted!,
            saveLink: save,
          );
          expect(recovered.sourceArchive, SourceArchiveStatus.completed);
          expect(creates, 1);
          expect(prompts, 1);
          expect(archiveBodies, [
            for (var i = 0; i < (hasWorker ? 2 : 1); i++)
              {
                'archived': true,
                'reason': 'handoff',
                if (direct)
                  'takeover': {'backend': 'antigravity', 'id': destinationId},
              },
          ]);
        } finally {
          await bridge.close();
          await server.close(force: true);
        }
      },
    );
  }

  test('wire packet/create/resume/cancel preserve IDs, depth, permissions and UTC time', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'fixture',
      timeout: const Duration(milliseconds: 150),
    );
    final calls = <String>[];
    final bodies = <Map<String, dynamic>>[];
    server.listen((request) async {
      calls.add('${request.method} ${request.uri.path}');
      final raw = await utf8.decoder.bind(request).join();
      if (raw.isNotEmpty) bodies.add(jsonDecode(raw) as Map<String, dynamic>);
      request.response.headers.contentType = ContentType.json;
      Object body = {'ok': true};
      if (request.uri.path.endsWith('/handoff-packet')) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        body = {'packetId': 'packet'};
      } else if (request.uri.path == '/sessions') {
        body = {
          ...AccountHandoffWire.sessionRow('dest', 'claude'),
          'handoffPacketId': 'packet',
          'permissions': {'permissionMode': 'interactive', 'autoAccess': false},
        };
      } else if (request.method == 'GET') {
        body = {
          'id': 'resume-id',
          'at': '2030-01-01T03:30:00.000Z',
          'state': 'pending',
          'retries': 1,
        };
      } else if (request.method == 'POST') {
        body = {
          'sessionId': 'source',
          'at': bodies.last['at'],
          'id': 'resume-id',
        };
      }
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    try {
      expect(
        (await client.handoffPacket(
          'account:source',
          target: {'backend': 'claude', 'account': 'claude2'},
          reason: 'limit',
          depth: 'standard',
        ))['packetId'],
        'packet',
      );
      final created = await client.createSession(
        backend: 'claude',
        directory: '/project',
        account: 'claude2',
        handoffPacketId: 'packet',
        permissions: {'permissionMode': 'interactive', 'autoAccess': false},
      );
      expect(created.handoffPacketId, 'packet');
      expect(created.permissions['autoAccess'], isFalse);
      final at = DateTime.parse('2030-01-01T10:30:00+07:00');
      await client.resumeAt('account:source', at: at, prompt: 'continue');
      expect(
        (await client.resumeStatus('account:source'))?['state'],
        'pending',
      );
      await client.cancelResume('account:source');
      expect(calls, [
        'POST /sessions/account%3Asource/handoff-packet',
        'POST /sessions',
        'POST /sessions/account%3Asource/resume-at',
        'GET /sessions/account%3Asource/resume-at',
        'DELETE /sessions/account%3Asource/resume-at',
      ]);
      expect(bodies[0]['depth'], 'standard');
      expect(bodies[1]['handoffPacketId'], 'packet');
      expect(bodies[2]['at'], '2030-01-01T03:30:00.000Z');
    } finally {
      await client.close();
      await server.close(force: true);
    }
  });

  for (final enabled in [false, true]) {
    test(
      'target inherits source auto access=$enabled before the first continuation prompt',
      () async {
        final wire = AccountHandoffWire();
        final native = AccountHandoffNativeClient(wire);
        final storage = FakeSecureStore();
        final store = SessionPolicyStore(storage);
        await store.write(
          (
            serverId: 'server',
            backend: AgentBackendId.claude,
            sessionId: 'source',
          ),
          SessionPolicyRecord(
            policy: SessionPermissionPolicy(
              autoAccess: enabled,
              autoMerge: enabled,
            ),
          ),
        );
        final lane = Lane(
          id: 'claude:source',
          backend: AgentBackendId.claude,
          accountId: 'claude1',
          title: 'Task',
          directory: '/project',
          projectId: 'p',
          updatedAt: DateTime.now(),
        );
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(storage),
            laneClientProvider('server')
                .overrideWithValue(accountHandoffClient(wire, native)),
            lanesControllerProvider('server').overrideWith(
              () => FakeLanesController(
                'server',
                LaneState(lanes: {lane.id: lane}),
              ),
            ),
            handoffServiceProvider.overrideWithValue(
              HandoffService(runner: SummaryRunner()),
            ),
          ],
        );
        try {
          wire.onPrompt = (id) async {
            final policy = (await store.read((
              serverId: 'server',
              backend: AgentBackendId.claude,
              sessionId: id,
            ))).policy;
            expect(policy.autoAccess, enabled);
            expect(policy.autoMerge, enabled);
          };
          final link = await container
              .read(handoffControllerProvider('server').notifier)
              .transferAccount(
                lane.id,
                target: const HandoffTarget(
                  backend: AgentBackendId.claude,
                  account: 'claude2',
                  label: 'claude2',
                ),
                depth: HandoffDepth.lite,
                limited: false,
              );
          expect(link?.accepted, isTrue);
          expect(link?.autoAccess, enabled);
          expect(wire.promptPosts, 1);
        } finally {
          container.dispose();
          await wire.bus.close();
          await wire.close();
        }
      },
    );
  }
  test('draft handoffs stay recoverable and keep source visible until acknowledgement', () {
    const link = LaneLink(
      serverId: 'server',
      oldId: 'old',
      newId: 'new',
      oldTitle: 'Task',
      newTitle: 'Next',
      directory: '/project',
      messageId: 'stable',
      summary: '',
      reason: 'manual',
      packetId: 'packet',
      accepted: false,
    );
    final draft = HandoffData(links: [link]);
    expect(draft.outgoing('server', 'old'), isNull);
    expect(draft.outgoing('server', 'old', includePending: true), link);
    expect(
      HandoffData(links: [link.markAccepted()]).outgoing('server', 'old'),
      isNotNull,
    );
  });
  test('usage limit produces one dedicated alert and normalized error status without generic duplicate', () async {
    final wire = AccountHandoffWire();
    final client = accountHandoffClient(wire, AccountHandoffNativeClient(wire));
    final event = BridgeEvent.fromJson({
      'id': 'limit',
      'type': 'session.error',
      'backend': 'claude',
      'sessionId': 'source',
      'at': '2026-12-07T00:00:00Z',
      'data': <String, dynamic>{'code': 'usage_limit'},
    });
    final normalized = client.backends[AgentBackendId.claude]!
        .normalizeEvent(event)
        .toList();
    expect(normalized.map((e) => e.type), [
      'session.status',
      'session.usage_limit',
    ]);
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        lanesControllerProvider('server')
            .overrideWith(() => FakeLanesController('server', LaneState())),
      ],
    );
    try {
      final ref = container.read(Provider((ref) => ref));
      await Future.wait([
        notifyUsageLimit(ref, 'server', 'claude:source', event),
        notifyUsageLimit(ref, 'server', 'claude:source', event),
      ]);
      expect(
        container.read(notificationBannerProvider)?.title,
        contains('hết limit — chọn tài khoản'),
      );
      expect(
        container.read(notificationBannerProvider)?.kind,
        NotificationKind.handoff,
      );
      container.read(notificationBannerProvider.notifier).dismiss();
      await notifyUsageLimit(ref, 'server', 'claude:source', event);
      expect(container.read(notificationBannerProvider), isNull);
    } finally {
      container.dispose();
      await wire.bus.close();
      await wire.close();
    }
  });
  test(
    'only a definitely uncreated draft can be discarded to choose another CLI',
    () async {
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(FakeSecureStore())],
      );
      try {
        await container.read(handoffRepositoryProvider.future);
        final repo = container.read(handoffRepositoryProvider.notifier);
        const draft = LaneLink(
          serverId: 'server',
          oldId: 'old',
          newId: '',
          oldTitle: 'Task',
          newTitle: 'Target',
          directory: '/project',
          messageId: 'stable',
          summary: '',
          reason: 'manual',
          packetId: 'packet',
          accepted: false,
        );
        await repo.link(draft);
        await repo.discardUncreated('server', 'old');
        expect(
          (await container.read(handoffRepositoryProvider.future)).links,
          isEmpty,
        );
        await repo.link(draft.copyWith(createAttempted: true));
        await expectLater(
          repo.discardUncreated('server', 'old'),
          throwsStateError,
        );
        expect(
          (await container.read(handoffRepositoryProvider.future)).links,
          hasLength(1),
        );
        await repo.link(draft.copyWith(newId: 'created'));
        await expectLater(
          repo.discardUncreated('server', 'old'),
          throwsStateError,
        );
      } finally {
        container.dispose();
      }
    },
  );
}
