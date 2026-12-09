import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/handoff/handoff_packet.dart';

import 'fake_account_handoff.dart';
import 'handoff_service_test.dart'
    show SummaryRunner, TransferClient, source, selectedModel;

void main() {
  late AccountHandoffWire wire;
  late AccountHandoffNativeClient native;
  late HandoffService service;
  late SummaryRunner runner;
  LaneLink? saved;
  setUp(() {
    wire = AccountHandoffWire();
    native = AccountHandoffNativeClient(wire);
    runner = SummaryRunner();
    service = HandoffService(runner: runner);
    saved = null;
  });
  tearDown(() async {
    await wire.bus.close();
    await wire.close();
  });
  Future<void> save(LaneLink value) async {
    wire.calls.add(value.accepted ? 'save-accepted' : 'save-link');
    saved = LaneLink.fromJson(
      jsonDecode(jsonEncode(value.toJson())) as Map<String, dynamic>,
    );
  }

  Future<LaneLink> transfer(AgentBackendId from, AgentBackendId to) =>
      service.transfer(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        serverId: 'server',
        lane: OpencodeSession(
          id: from == AgentBackendId.opencode
              ? 'native-source'
              : '${from.name}:source',
          title: 'Task',
          directory: '/project',
          backend: from,
        ),
        target: HandoffTarget(
          backend: to,
          label: to.label,
          account: to == AgentBackendId.claude ? 'claude2' : null,
          model: to == AgentBackendId.opencode ? accountHandoffModel : null,
        ),
        depth: HandoffDepth.standard,
        reason: 'limit',
        saveLink: save,
      );
  for (final pair in [
    (AgentBackendId.claude, AgentBackendId.claude),
    (AgentBackendId.claude, AgentBackendId.antigravity),
    (AgentBackendId.claude, AgentBackendId.opencode),
    (AgentBackendId.opencode, AgentBackendId.claude),
  ]) {
    test(
      '${pair.$1.name} → ${pair.$2.name}: packet/create/link/send/archive in shared service',
      () async {
        final link = await transfer(pair.$1, pair.$2);
        expect(link.accepted, isTrue);
        expect(link.sourceArchive, SourceArchiveStatus.completed);
        expect(link.sourceBackend, pair.$1);
        expect(link.targetBackend, pair.$2);
        expect(link.packetId, isNotNull);
        expect(link.visited, hasLength(2));
        final create = wire.calls.indexWhere(
          (c) => c == 'POST /sessions' || c == 'create-native',
        );
        final send = wire.calls.indexWhere(
          (c) => c.endsWith('/prompt') || c == 'prompt-native',
        );
        expect(wire.calls.indexOf('save-link'), lessThan(create));
        expect(wire.calls.lastIndexOf('save-link'), lessThan(send));
        expect(wire.calls.indexOf('save-accepted'), greaterThan(send));
        if (pair.$1 != AgentBackendId.opencode) {
          expect(
            wire.calls.indexOf('POST /sessions/source/handoff-packet'),
            lessThan(create),
          );
          expect(
            wire.bodies['/sessions/source/handoff-packet']!.single['depth'],
            'standard',
          );
          expect(wire.bodies['/sessions/source']!.single, {
            'archived': true,
            'reason': 'handoff',
          });
        } else {
          expect(
            wire.calls.where((c) => c.contains('handoff-packet')),
            isEmpty,
          );
          expect(link.initialPrompt, contains('Original task'));
        }
        expect(link.initialPrompt, startsWith('Bạn đang TIẾP TỤC'));
        expect(link.initialPrompt, contains('PHA 0'));
      },
    );
  }
  for (final finishes in [true, false]) {
    test(
      'pending auth probe ${finishes ? 'is awaited' : 'is not reported as logged out'}',
      () async {
        service = HandoffService(runner: runner, authPollDelay: Duration.zero);
        final account = wire.accountsFixture.last
          ..['loggedIn'] = null
          ..['authReason'] = 'checking';
        if (finishes) {
          Timer.run(() => account['loggedIn'] = true);
          expect(
            (await transfer(
              AgentBackendId.claude,
              AgentBackendId.claude,
            )).accepted,
            isTrue,
          );
        } else {
          await expectLater(
            transfer(AgentBackendId.claude, AgentBackendId.claude),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('Đang kiểm tra'),
              ),
            ),
          );
          expect(wire.creates, 0);
        }
      },
    );
  }

  test('target OpenCode summary uses destination model and mechanical fallback on error', () async {
    runner.fail = true;
    final link = await transfer(AgentBackendId.claude, AgentBackendId.opencode);
    expect(runner.selected?.id, accountHandoffModel.id);
    expect(link.initialPrompt, isNot(contains('{{SUMMARY}}')));
    expect(link.initialPrompt, contains('mechanical fallback'));
  });
  for (final held in [
    {'liveOnTerminal': true, 'liveKind': 'terminal'},
    {'liveKind': 'headless'},
    {'liveKind': 'workflow'},
    {'status': 'active', 'state': 'running'},
    {'status': 'busy', 'state': 'running'},
    {'state': 'waiting', 'waitingFor': 'permission'},
    {'state': 'waiting', 'waitingFor': 'question'},
    {'stalePermission': true},
  ]) {
    for (final destination in [
      AgentBackendId.claude,
      AgentBackendId.opencode,
    ]) {
      test(
        'usage_limit + $held transfers to $destination and defers archive',
        () async {
          wire.rows['source']!.addAll({
            ...held,
            'error': {'code': 'usage_limit'},
          });
          if (held['stalePermission'] == true) {
            wire.permissionsFixture.add({
              'id': 'stale',
              'backend': 'claude',
              'sessionId': 'source',
              'tool': 'bash',
            });
          }
          final link = await transfer(AgentBackendId.claude, destination);
          expect(link.accepted, isTrue);
          expect(link.sourceArchive, SourceArchiveStatus.waiting);
          expect(wire.archivePosts, 0);
          expect(
            wire.calls,
            isNot(contains('POST /sessions/source/interrupt')),
          );
          expect(wire.creates + native.creates, 1);
          expect(wire.promptPosts + native.prompts, 1);
          final recovered = await HandoffService().resume(
            client: accountHandoffClient(wire, native),
            bridge: wire,
            link: saved!,
            saveLink: save,
          );
          expect(recovered.accepted, isTrue);
          expect(wire.creates + native.creates, 1);
          expect(wire.promptPosts + native.prompts, 1);
          expect(wire.archivePosts, 0);
        },
      );
    }
  }
  test(
    'limited handoff does not query stale requests before creating its target',
    () async {
      wire.rows['source']!['error'] = {'code': 'usage_limit'};
      wire.rows['source']!['liveKind'] = 'terminal';
      wire.failedPaths.add('/permissions');
      final link = await transfer(AgentBackendId.claude, AgentBackendId.claude);
      expect(link.accepted, isTrue);
      expect(link.sourceArchive, SourceArchiveStatus.waiting);
      expect(wire.archivePosts, 0);
      expect(
        wire.calls.take(wire.calls.indexOf('POST /sessions')),
        isNot(contains('GET /permissions')),
      );
    },
  );
  test(
    'limited draft survives a lost create response while terminal stays open',
    () async {
      wire.rows['source']!.addAll({
        'error': {'code': 'usage_limit'},
        'liveKind': 'terminal',
        'liveOnTerminal': true,
      });
      wire.loseCreateResponse = true;
      await expectLater(
        transfer(AgentBackendId.claude, AgentBackendId.claude),
        throwsA(isA<TimeoutException>()),
      );
      wire.loseCreateResponse = false;
      final recovered = await HandoffService().resume(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        link: saved!,
        saveLink: save,
      );
      expect(recovered.accepted, isTrue);
      expect(wire.creates, 1);
      expect(wire.promptPosts, 1);
      expect(wire.archivePosts, 0);
    },
  );
  test(
    'busy destination account can receive a separate handoff session',
    () async {
      wire.accountsFixture[1]['busy'] = true;
      final link = await transfer(AgentBackendId.claude, AgentBackendId.claude);
      expect(link.accepted, isTrue);
      expect(wire.creates, 1);
    },
  );
  for (final held in [
    {'liveOnTerminal': true},
    {'liveKind': 'headless'},
    {'status': 'active'},
    {'status': 'busy', 'state': 'running'},
  ]) {
    test('non-limited source with $held still blocks transfer', () async {
      wire.rows['source']!.addAll(held);
      await expectLater(
        transfer(AgentBackendId.claude, AgentBackendId.claude),
        throwsStateError,
      );
      expect(wire.creates, 0);
      expect(wire.promptPosts, 0);
    });
  }
  test('timeout after receipt reconciles without duplicate POST or lost source archive', () async {
    wire
      ..failPrompt = true
      ..acceptLostPrompt = true;
    final link = await transfer(AgentBackendId.claude, AgentBackendId.claude);
    expect(link.accepted, isTrue);
    expect(wire.promptPosts, 1);
    expect(wire.archivePosts, 1);
    await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(wire.promptPosts, 1);
    expect(wire.creates, 1);
  });
  test('archive failure retains accepted link; restart retries archive without prompt', () async {
    wire.failArchive = true;
    final link = await transfer(AgentBackendId.claude, AgentBackendId.claude);
    expect(link.sourceArchive, SourceArchiveStatus.failed);
    expect(link.accepted, isTrue);
    wire.failArchive = false;
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(recovered.sourceArchive, SourceArchiveStatus.completed);
    expect(wire.promptPosts, 1);
    expect(wire.creates, 1);
  });
  test('409 session_children_open retains accepted cleanup and retry never resends continuation', () async {
    wire.archiveError = const RcBridgeException(
      'session_children_open',
      'Phiên còn phiên con đang mở.',
      status: 409,
    );
    final link = await transfer(
      AgentBackendId.claude,
      AgentBackendId.antigravity,
    );
    expect(link.accepted, isTrue);
    expect(saved!.accepted, isTrue);
    expect(link.sourceArchive, SourceArchiveStatus.waiting);
    expect(link.retrySourceArchive, isTrue);
    expect(wire.rows['source']!['archived'], isNull);
    expect(wire.bodies['/sessions/source']!.single, {
      'archived': true,
      'reason': 'handoff',
    });
    final receipt = saved!;
    wire.archiveError = null;
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: receipt,
      saveLink: save,
    );
    expect(recovered.sourceArchive, SourceArchiveStatus.completed);
    expect(wire.creates, 1);
    expect(wire.promptPosts, 1);
    expect(wire.archivePosts, 2);
    expect(
      wire.bodies['/sessions/source']!.last,
      wire.bodies['/sessions/source']!.first,
    );
  });

  for (final owner in ['headless', 'terminal', 'workflow']) {
    test(
      'idle OpenCode source owned by $owner cannot create/send/archive, including restart',
      () async {
        wire.processSignals = true;
        wire.rows['native-source'] = {
          ...AccountHandoffWire.sessionRow('native-source', 'opencode'),
          'status': 'idle',
          'state': 'idle',
        };
        wire.failCreate = true;
        await expectLater(
          transfer(AgentBackendId.opencode, AgentBackendId.claude),
          throwsA(isA<RcBridgeException>()),
        );
        expect(saved, isNotNull);
        final draft = saved!;
        wire.failCreate = false;
        wire.rows['native-source']!['liveKind'] = owner;
        wire.rows['native-source']!['liveOnTerminal'] = owner == 'terminal';
        await expectLater(
          HandoffService().resume(
            client: accountHandoffClient(wire, native),
            bridge: wire,
            link: draft,
            saveLink: save,
          ),
          throwsStateError,
        );
        await expectLater(
          HandoffService().transfer(
            client: accountHandoffClient(wire, native),
            bridge: wire,
            serverId: 'server',
            lane: native.rows.first,
            target: const HandoffTarget(
              backend: AgentBackendId.claude,
              account: 'claude2',
              label: 'claude2',
            ),
            reason: 'manual',
            saveLink: save,
          ),
          throwsStateError,
        );
        expect(wire.creates, 0);
        expect(wire.promptPosts, 0);
        expect(wire.archivePosts, 0);
        expect(wire.calls, isNot(contains('archive-native')));
      },
    );
  }

  for (final request in [
    'native permission',
    'native question',
    'bridge permission',
  ]) {
    test('idle OpenCode with $request cannot hand off', () async {
      const pending = PendingRequest(id: 'p', sessionId: 'native-source');
      if (request == 'native permission') native.permissions.add(pending);
      if (request == 'native question') native.questions.add(pending);
      if (request == 'bridge permission') {
        wire.permissionsFixture.add({
          'id': 'p',
          'backend': 'opencode',
          'sessionId': 'native-source',
          'tool': 'bash',
        });
      }
      await expectLater(
        transfer(AgentBackendId.opencode, AgentBackendId.claude),
        throwsStateError,
      );
      expect(wire.creates, 0);
      expect(wire.promptPosts, 0);
      expect(wire.archivePosts, 0);
      expect(wire.calls, isNot(contains('archive-native')));
    });
  }

  test('OpenCode ownership starting during history blocks before destination creation', () async {
    wire.processSignals = true;
    wire.rows['native-source'] = {
      ...AccountHandoffWire.sessionRow('native-source', 'opencode'),
      'status': 'idle',
      'state': 'idle',
    };
    native.onHistory = (id) async {
      if (id == 'native-source') wire.rows[id]!['liveKind'] = 'headless';
    };
    await expectLater(
      transfer(AgentBackendId.opencode, AgentBackendId.claude),
      throwsStateError,
    );
    expect(wire.creates, 0);
    expect(wire.promptPosts, 0);
    expect(wire.calls, isNot(contains('archive-native')));
  });

  test('OpenCode source running again after create stays unsent across restart until idle', () async {
    var resumeSource = true;
    await expectLater(
      service.transfer(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        serverId: 'server',
        lane: native.rows.first,
        target: const HandoffTarget(
          backend: AgentBackendId.claude,
          account: 'claude2',
          label: 'claude2',
        ),
        reason: 'manual',
        saveLink: (link) async {
          await save(link);
          if (link.newId.isNotEmpty && resumeSource) {
            native.statuses['native-source'] = const OpencodeSessionStatus(
              type: 'busy',
            );
          }
        },
      ),
      throwsStateError,
    );
    expect(saved!.accepted, isFalse);
    expect(wire.creates, 1);
    expect(wire.promptPosts, 0);
    expect(wire.calls, isNot(contains('archive-native')));
    await expectLater(
      HandoffService().resume(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        link: saved!,
        saveLink: save,
      ),
      throwsStateError,
    );
    expect(wire.promptPosts, 0);
    resumeSource = false;
    native.statuses.clear();
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(recovered.accepted, isTrue);
    expect(recovered.sourceArchive, SourceArchiveStatus.completed);
    expect(wire.creates, 1);
    expect(wire.promptPosts, 1);
  });

  test('ownership returning after receipt defers native archive, retry archives without another prompt', () async {
    wire.processSignals = true;
    wire.rows['native-source'] = {
      ...AccountHandoffWire.sessionRow('native-source', 'opencode'),
      'status': 'idle',
      'state': 'idle',
    };
    wire.onPrompt = (_) async {
      wire.rows['native-source']!['liveKind'] = 'workflow';
    };
    final link = await transfer(AgentBackendId.opencode, AgentBackendId.claude);
    expect(link.accepted, isTrue);
    expect(link.sourceArchive, SourceArchiveStatus.waiting);
    expect(wire.calls, isNot(contains('archive-native')));
    wire.rows['native-source']!.remove('liveKind');
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(recovered.sourceArchive, SourceArchiveStatus.completed);
    expect(wire.calls.where((c) => c == 'archive-native'), hasLength(1));
    expect(wire.promptPosts, 1);
  });

  test(
    'native archive integration guard can retain accepted cleanup for task 086',
    () async {
      var allowed = false;
      service = HandoffService(canArchiveNativeSource: (_, _) async => allowed);
      final link = await transfer(
        AgentBackendId.opencode,
        AgentBackendId.claude,
      );
      expect(link.accepted, isTrue);
      expect(link.sourceArchive, SourceArchiveStatus.waiting);
      expect(wire.calls, isNot(contains('archive-native')));
      allowed = true;
      final recovered = await service.resume(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        link: saved!,
        saveLink: save,
      );
      expect(recovered.sourceArchive, SourceArchiveStatus.completed);
      expect(wire.promptPosts, 1);
    },
  );
  test('double tap and restart after bridge create response loss reuse packet and destination', () async {
    wire
      ..packetGate = Completer<void>()
      ..loseCreateResponse = true;
    final a = transfer(AgentBackendId.claude, AgentBackendId.claude);
    final b = transfer(AgentBackendId.claude, AgentBackendId.claude);
    final results = [
      expectLater(a, throwsA(isA<TimeoutException>())),
      expectLater(b, throwsA(isA<TimeoutException>())),
    ];
    wire.packetGate!.complete();
    await Future.wait(results);
    expect(wire.creates, 1);
    expect(saved!.newId, isEmpty);
    expect(wire.archivePosts, 0);
    wire.loseCreateResponse = false;
    final link = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(wire.creates, 1);
    expect(link.accepted, isTrue);
    expect(wire.promptPosts, 1);
  });
  test(
    'native create response loss recovers unique title after restart',
    () async {
      native.loseCreateResponse = true;
      await expectLater(
        transfer(AgentBackendId.claude, AgentBackendId.opencode),
        throwsA(isA<TimeoutException>()),
      );
      expect(native.creates, 1);
      final link = await HandoffService().resume(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        link: saved!,
        saveLink: save,
      );
      expect(link.accepted, isTrue);
      expect(native.creates, 1);
      expect(native.prompts, 1);
    },
  );
  test('OpenCode to bridge retries a durable create key after restart despite a renamed destination', () async {
    wire.loseCreateResponse = true;
    await expectLater(
      transfer(AgentBackendId.opencode, AgentBackendId.claude),
      throwsA(isA<TimeoutException>()),
    );
    expect(saved!.newId, isEmpty);
    expect(saved!.createAttempted, isTrue);
    final stable = saved!.messageId;
    wire.rows['destination-1']!['title'] = 'Renamed after creation';
    wire.loseCreateResponse = false;
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(recovered.newId, 'claude:destination-1');
    expect(recovered.accepted, isTrue);
    expect(wire.creates, 1);
    expect(wire.promptPosts, 1);
    expect(wire.bodies['/sessions']!.map((b) => b['idempotencyKey']), [
      stable,
      stable,
    ]);
  });
  test('permission waiting blocks before packet/create; blocked accounts and visited targets rejected', () async {
    wire.permissionsFixture.add({
      'id': 'p',
      'backend': 'claude',
      'sessionId': 'source',
      'tool': 'bash',
      'input': <String, dynamic>{},
    });
    await expectLater(
      transfer(AgentBackendId.claude, AgentBackendId.claude),
      throwsStateError,
    );
    expect(wire.creates, 0);
    expect(wire.calls.where((c) => c.contains('handoff-packet')), isEmpty);
    wire.permissionsFixture.clear();
    wire.accountsFixture[1]['limit'] = {'blocked': true};
    await expectLater(
      transfer(AgentBackendId.claude, AgentBackendId.claude),
      throwsStateError,
    );
    expect(wire.creates, 0);
  });
  test('native packet retains anchors, redacts secrets and treats unknown tool results as unknown', () {
    final packet = nativeHandoffPacket(
      source: native.rows.first,
      packetId: 'p',
      history: [
        ChatMessage(
          info: MessageInfo(id: 'u', sessionId: 's', role: 'user'),
          parts: [
            ChatPart({
              'type': 'text',
              'text': 'Only change app. API_KEY="fixture-secret-value"',
            }),
          ],
        ),
        ChatMessage(
          info: MessageInfo(id: 'a', sessionId: 's', role: 'assistant'),
          parts: [
            ChatPart({
              'type': 'tool',
              'tool': 'read',
              'state': {
                'input': {'filePath': '/p/.env'},
                'output': 'secret-body',
              },
            }),
          ],
        ),
      ],
    );
    final json = jsonEncode(packet);
    expect(json, isNot(contains('fixture-secret-value')));
    expect(json, isNot(contains('secret-body')));
    expect(packet['currentRequest'], contains('Only change app'));
    expect(
      packet['continuationPrompt'],
      contains('thiếu kết quả đều chưa xác định'),
    );
  });
  test('definite create rejection preserves source and permits retry of its retained packet', () async {
    wire.failCreate = true;
    await expectLater(
      transfer(AgentBackendId.claude, AgentBackendId.claude),
      throwsA(isA<Exception>()),
    );
    expect(wire.creates, 0);
    expect(wire.promptPosts, 0);
    expect(wire.archivePosts, 0);
    expect(saved!.createAttempted, isFalse);
    wire.failCreate = false;
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(recovered.accepted, isTrue);
    expect(wire.creates, 1);
  });
  test('restart between create and saving destination ID uses title and stable message ID', () async {
    var failSave = true;
    await expectLater(
      service.transfer(
        client: accountHandoffClient(wire, native),
        bridge: wire,
        serverId: 'server',
        lane: const OpencodeSession(
          id: 'claude:source',
          backend: AgentBackendId.claude,
          directory: '/project',
        ),
        target: const HandoffTarget(
          backend: AgentBackendId.opencode,
          label: 'opencode',
          model: accountHandoffModel,
        ),
        reason: 'manual',
        saveLink: (link) async {
          if (link.newId.isNotEmpty && failSave) {
            failSave = false;
            throw StateError('disk failure');
          }
          await save(link);
        },
      ),
      throwsStateError,
    );
    expect(saved!.newId, isEmpty);
    expect(saved!.createAttempted, isTrue);
    expect(native.creates, 1);
    final messageId = saved!.messageId;
    final recovered = await HandoffService().resume(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      link: saved!,
      saveLink: save,
    );
    expect(native.creates, 1);
    expect(recovered.messageId, messageId);
    expect(recovered.accepted, isTrue);
  });
  test(
    'pending receipt cannot acknowledge handoff or archive source',
    () async {
      wire.failPrompt = true;
      await expectLater(
        transfer(AgentBackendId.claude, AgentBackendId.claude),
        throwsA(isA<TimeoutException>()),
      );
      wire.received['destination-1'] = [
        {
          'id': saved!.messageId,
          'role': 'user',
          'pending': true,
          'createdAt': '2026-12-07T00:00:00Z',
          'parts': <Map<String, dynamic>>[],
        },
      ];
      await expectLater(
        HandoffService().resume(
          client: accountHandoffClient(wire, native),
          bridge: wire,
          link: saved!,
          saveLink: save,
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(saved!.accepted, isFalse);
      expect(wire.archivePosts, 0);
      expect(wire.creates, 1);
    },
  );
  test('native original anchors survive another bridge packet and visited destinations stay blocked', () async {
    final first = await transfer(
      AgentBackendId.opencode,
      AgentBackendId.claude,
    );
    final client = accountHandoffClient(wire, native);
    final source = OpencodeSession(
      id: first.newId,
      directory: '/project',
      backend: AgentBackendId.claude,
    );
    final second = await service.transfer(
      client: client,
      bridge: wire,
      serverId: 'server',
      lane: source,
      target: const HandoffTarget(
        backend: AgentBackendId.antigravity,
        label: 'Antigravity',
      ),
      reason: 'manual',
      predecessor: first,
      saveLink: save,
    );
    expect(second.anchors['goal'], contains('Original task'));
    expect(second.initialPrompt, contains('Original task'));
    expect(
      second.visited,
      containsAll(['opencode:', 'claude:claude2', 'antigravity:']),
    );
    await expectLater(
      service.transfer(
        client: client,
        bridge: wire,
        serverId: 'server',
        lane: OpencodeSession(
          id: second.newId,
          directory: '/project',
          backend: AgentBackendId.antigravity,
        ),
        target: const HandoffTarget(
          backend: AgentBackendId.opencode,
          label: 'opencode',
        ),
        predecessor: second,
        reason: 'manual',
        saveLink: save,
      ),
      throwsStateError,
    );
  });
  test('expired draft refreshes the packet once without another destination or message ID', () async {
    wire.expirePacketOnce = true;
    final links = <LaneLink>[];
    final link = await service.transfer(
      client: accountHandoffClient(wire, native),
      bridge: wire,
      serverId: 'server',
      lane: const OpencodeSession(
        id: 'claude:source',
        backend: AgentBackendId.claude,
        directory: '/project',
      ),
      target: const HandoffTarget(
        backend: AgentBackendId.claude,
        account: 'claude2',
        label: 'claude2',
      ),
      reason: 'manual',
      saveLink: (value) async {
        links.add(value);
        await save(value);
      },
    );
    expect(wire.creates, 1);
    expect(wire.promptPosts, 1);
    expect(link.accepted, isTrue);
    expect(links.map((l) => l.packetId).toSet(), hasLength(2));
    expect(links.map((l) => l.messageId).toSet(), hasLength(1));
    expect(
      wire.calls.where((c) => c.endsWith('/handoff-packet')),
      hasLength(2),
    );
  });
  test('ordinary context rollover preserves the earlier account chain and original anchors', () async {
    const prior = LaneLink(
      serverId: 'server',
      oldId: 'claude:prior',
      newId: 'old',
      oldTitle: 'Source',
      newTitle: 'Native',
      directory: '/project',
      messageId: 'stable',
      summary: 'summary',
      reason: 'manual',
      packetId: 'packet',
      visited: ['claude:claude1', 'opencode:'],
      anchors: {'goal': 'keep the original goal'},
    );
    final link = await service.transfer(
      client: TransferClient(),
      serverId: 'server',
      lane: source,
      model: selectedModel,
      reason: 'context',
      predecessor: prior,
      history: const [],
      saveLink: save,
    );
    expect(link.anchors['goal'], 'keep the original goal');
    expect(link.visited, ['claude:claude1', 'opencode:']);
  });

  Future<LaneLink> transferWithForce({
    required Future<bool> Function() confirmForceClose,
    required Future<String?> Function() forceArchiveSource,
    Future<bool> Function(String warning)? confirmContinueAfterWarning,
  }) => service.transfer(
    client: accountHandoffClient(wire, native),
    bridge: wire,
    serverId: 'server',
    lane: const OpencodeSession(
      id: 'claude:source',
      backend: AgentBackendId.claude,
      directory: '/project',
    ),
    target: const HandoffTarget(
      backend: AgentBackendId.claude,
      account: 'claude2',
      label: 'claude2',
    ),
    reason: 'manual',
    saveLink: save,
    confirmForceClose: confirmForceClose,
    forceArchiveSource: forceArchiveSource,
    confirmContinueAfterWarning: confirmContinueAfterWarning,
  );

  test('terminal-held idle source is force-closed before the destination is created', () async {
    wire.rows['source']!.addAll({
      'liveKind': 'terminal',
      'liveOnTerminal': true,
    });
    var confirmations = 0;
    var forced = 0;
    final link = await transferWithForce(
      confirmForceClose: () async {
        confirmations++;
        return true;
      },
      forceArchiveSource: () async {
        forced++;
        wire.calls.add('force-archive');
        wire.rows['source']!
          ..remove('liveKind')
          ..remove('liveOnTerminal')
          ..['archived'] = true
          ..['archivedAt'] = DateTime.now().toUtc().toIso8601String();
        return null;
      },
    );
    expect(confirmations, 1);
    expect(forced, 1);
    expect(
      wire.calls.indexOf('force-archive'),
      lessThan(wire.calls.indexOf('POST /sessions')),
    );
    expect(link.accepted, isTrue);
    expect(link.sourceArchive, SourceArchiveStatus.completed);
    expect(wire.creates, 1);
    expect(wire.promptPosts, 1);
  });

  test(
    'a packet build failure stops before force-closing the source',
    () async {
      wire.rows['source']!['liveKind'] = 'terminal';
      wire.failedPaths.add('/sessions/source/handoff-packet');
      var confirmations = 0;
      var forced = 0;
      await expectLater(
        transferWithForce(
          confirmForceClose: () async {
            confirmations++;
            return true;
          },
          forceArchiveSource: () async {
            forced++;
            return null;
          },
        ),
        throwsA(isA<RcBridgeException>()),
      );
      expect(confirmations, 0);
      expect(forced, 0);
      expect(wire.creates, 0);
    },
  );

  for (final held in [
    {'state': 'running'},
    {'status': 'active'},
    {'state': 'waiting', 'waitingFor': 'permission'},
    {'state': 'waiting', 'waitingFor': 'question'},
  ]) {
    test(
      'running or waiting source $held is refused without force-closing',
      () async {
        wire.rows['source']!.addAll(held);
        var confirmations = 0;
        var forced = 0;
        await expectLater(
          transferWithForce(
            confirmForceClose: () async {
              confirmations++;
              return true;
            },
            forceArchiveSource: () async {
              forced++;
              return null;
            },
          ),
          throwsStateError,
        );
        expect(confirmations, 0);
        expect(forced, 0);
        expect(wire.creates, 0);
      },
    );
  }

  test(
    'missing forceArchive capability explains the terminal-without-rcc cause',
    () async {
      wire.forceArchiveCapability = false;
      wire.rows['source']!['liveKind'] = 'terminal';
      var forced = 0;
      await expectLater(
        transferWithForce(
          confirmForceClose: () async => true,
          forceArchiveSource: () async {
            forced++;
            return null;
          },
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('rcc'), contains('bridge')),
          ),
        ),
      );
      expect(forced, 0);
      expect(wire.creates, 0);
    },
  );

  test(
    'process_not_identified asks again and defaults to not continuing',
    () async {
      wire.rows['source']!['liveKind'] = 'terminal';
      await expectLater(
        transferWithForce(
          confirmForceClose: () async => true,
          forceArchiveSource: () async => 'process_not_identified',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('tiến trình có thể còn chạy'),
          ),
        ),
      );
      expect(wire.creates, 0);
    },
  );

  test(
    'process_not_identified continues only when the user confirms',
    () async {
      wire.rows['source']!['liveKind'] = 'terminal';
      String? warning;
      final link = await transferWithForce(
        confirmForceClose: () async => true,
        forceArchiveSource: () async => 'process_not_identified',
        confirmContinueAfterWarning: (value) async {
          warning = value;
          return true;
        },
      );
      expect(warning, 'process_not_identified');
      expect(link.accepted, isTrue);
      expect(wire.creates, 1);
      expect(wire.promptPosts, 1);
    },
  );
}
