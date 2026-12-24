import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/semver.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_tree_guard.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'fake_account_handoff.dart';

// Simulate native snapshots and the bridge ledger, keeping the real service,
// provider callback, archive decorator and tree traversal on every native path.
class _TreeNative extends AccountHandoffNativeClient {
  _TreeNative(super.wire, this.version);
  final OpencodeProtocol version;
  @override
  OpencodeProtocol get protocol => version;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    expect(method, 'GET');
    final parts = path.split('/');
    final parent = path == '/session'
        ? query['parentID']
        : parts.last == 'children'
        ? parts[2]
        : null;
    final Object result = parent != null
        ? rows
              .where((row) => row.parentId == parent)
              .map((row) => row.toJson())
              .toList()
        : rows.singleWhere((row) => row.id == parts[2]).toJson();
    return version == OpencodeProtocol.v1 ? result : {'data': result};
  }
}

class _TreeWire extends AccountHandoffWire {
  final checks = <Map<String, dynamic>>[];
  final closed = <String>{};
  DateTime now = DateTime.utc(2026, 12, 7);
  DateTime? readyAt;
  final protections = <Map<String, dynamic>>[];

  String key(Map<String, dynamic> value) =>
      '${value['backend']}:${value['id']}';
  bool blocked(String root, Object? takeover, List<dynamic> states) {
    final parents = {
      for (final edge in edges)
        key(jsonObject(edge['opened'])): key(jsonObject(edge['opener'])),
    };
    final target = takeover == null ? null : key(jsonObject(takeover));
    if (target != null && parents[target] != root) return true;
    if (protections.any(
      (row) =>
          key(jsonObject(row['session'])) == root &&
          (row['pinned'] == true ||
              row['until'] is num &&
                  row['until'] * 1000 > now.millisecondsSinceEpoch),
    )) {
      return true;
    }
    return parents.entries.any(
      (edge) =>
          edge.value == root &&
          edge.key != target &&
          !closed.contains(edge.key) &&
          !states.any(
            (row) =>
                key(jsonObject(row['session'])) == edge.key &&
                row['closed'] == true,
          ),
    );
  }

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (path == '/session-links/check') {
      checks.add(body!);
      expect(body['edges'], edges);
      return {
        'blocked': blocked(
          key(jsonObject(body['session'])),
          body['takeover'],
          body['states'] as List,
        ),
        'readyAt': readyAt == null
            ? null
            : readyAt!.millisecondsSinceEpoch / 1000,
      };
    }
    if (method == 'PATCH' && body?['reason'] == 'handoff') {
      final id = Uri.parse(path).pathSegments[1];
      final row = rows[id]!;
      if (blocked('${row['backend']}:$id', body?['takeover'], const []) ||
          readyAt != null && now.isBefore(readyAt!)) {
        archivePosts++;
        throw const RcBridgeException(
          'session_children_open',
          'Còn phiên con.',
          status: 409,
        );
      }
    }
    return super.request(
      method,
      path,
      query: query,
      body: body,
      onResponse: onResponse,
    );
  }
}

class _Fixture {
  _Fixture(this.from, this.to, this.version, this.tree) {
    native = _TreeNative(wire, version);
    shared = accountHandoffClient(wire, native);
    final sourceId = from == AgentBackendId.opencode
        ? 'native-source'
        : '${from.name}:source';
    source = OpencodeSession(
      id: sourceId,
      backend: from,
      directory: '/project',
      title: 'Task',
    );
    wire.rows['source'] = AccountHandoffWire.sessionRow(
      'source',
      from.name,
      account: 'claude1',
    );
    if (tree == 'direct' || tree == 'sibling') {
      wire.edges.add({
        'opener': {
          'backend': from.name,
          'id': from == AgentBackendId.opencode ? sourceId : 'source',
        },
        'opened': {
          'backend': to.name,
          'id': to == AgentBackendId.opencode ? 'native-1' : 'destination-1',
        },
      });
    }
    if (tree == 'worker' || tree == 'sibling') {
      wire.edges.add({
        'opener': {
          'backend': from.name,
          'id': from == AgentBackendId.opencode ? sourceId : 'source',
        },
        'opened': {'backend': 'opencode', 'id': 'native-worker'},
      });
      native.rows.add(
        const OpencodeSession(id: 'native-worker', directory: '/project'),
      );
    }
    String? stored;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWith(
          (ref) => ref.watch(guardedSessionClientProvider(transportKey)),
        ),
        lanesControllerProvider('server').overrideWith(
          () => FakeLanesController(
            'server',
            LaneState(
              lanes: {
                sourceId: Lane(
                  id: sourceId,
                  backend: from,
                  title: 'Task',
                  directory: '/project',
                  projectId: 'p',
                  updatedAt: wire.now,
                ),
              },
            ),
          ),
        ),
        sessionTreeGuardProvider('server').overrideWith(
          (ref) => SessionTreeGuard(
            read: () async => stored,
            write: (value) async {
              stored = value;
            },
            now: () => wire.now,
            protections: () => wire.protections,
          ),
        ),
      ],
    );
  }
  final AgentBackendId from, to;
  final OpencodeProtocol version;
  final String tree;
  final wire = _TreeWire();
  late final _TreeNative native;
  late final MultiAgentClient shared;
  late final ProviderContainer container;
  late final OpencodeSession source;
  LaneLink? saved;
  ({String serverId, OpencodeClient source}) get transportKey =>
      (serverId: 'server', source: shared);
  OpencodeClient get client => container.read(laneClientProvider('server'))!;
  Future<void> save(LaneLink link) async {
    saved = link;
  }

  HandoffService get service => container.read(handoffServiceProvider);
  Future<LaneLink> transfer() => service.transfer(
    client: client,
    bridge: wire,
    serverId: 'server',
    lane: source,
    target: HandoffTarget(
      backend: to,
      label: to.name,
      account: to == AgentBackendId.claude ? 'claude2' : null,
    ),
    reason: 'manual',
    saveLink: save,
  );
  Future<LaneLink> resume() => service.resume(
    client: client,
    bridge: wire,
    link: saved!,
    saveLink: save,
  );
  Future<void> close() async {
    container.dispose();
    shared.close();
    await wire.bus.close();
    await wire.close();
  }
}

void main() {
  for (final version in OpencodeProtocol.values) {
    for (final pair in [
      (AgentBackendId.opencode, AgentBackendId.claude),
      (AgentBackendId.opencode, AgentBackendId.antigravity),
      (AgentBackendId.claude, AgentBackendId.opencode),
      (AgentBackendId.antigravity, AgentBackendId.opencode),
    ]) {
      for (final tree in ['fresh', 'worker', 'direct', 'sibling']) {
        test(
          '$version ${pair.$1.name} → ${pair.$2.name} uses both archive gates with $tree tree',
          () async {
            final fixture = _Fixture(pair.$1, pair.$2, version, tree);
            addTearDown(fixture.close);
            final edges = [...fixture.wire.edges];
            final link = await fixture.transfer();
            expect(link.accepted, isTrue);
            expect(fixture.saved!.accepted, isTrue);
            expect(fixture.wire.edges, edges);
            final held = tree == 'worker' || tree == 'sibling';
            expect(
              link.sourceArchive,
              held
                  ? SourceArchiveStatus.waiting
                  : SourceArchiveStatus.completed,
            );
            if (pair.$1 == AgentBackendId.opencode) {
              expect(fixture.wire.checks, hasLength(held ? 1 : 2));
              for (final check in fixture.wire.checks) {
                expect(
                  check['takeover'],
                  tree == 'direct' || tree == 'sibling'
                      ? link.takeoverTarget
                      : isNull,
                );
              }
              expect(
                fixture.wire.calls.where((call) => call == 'archive-native'),
                held ? isEmpty : hasLength(1),
              );
            }
            if (held) {
              fixture.wire.closed.add('opencode:native-worker');
              fixture.native.rows[fixture.native.rows.indexWhere(
                (row) => row.id == 'native-worker',
              )] = OpencodeSession(
                id: 'native-worker',
                directory: '/project',
                archivedAt: fixture.wire.now,
              );
              fixture.wire.readyAt = fixture.wire.now.add(
                const Duration(minutes: 5),
              );
              expect(
                (await fixture.resume()).sourceArchive,
                SourceArchiveStatus.waiting,
              );
              fixture.wire.now = fixture.wire.readyAt!;
              expect(
                (await fixture.resume()).sourceArchive,
                SourceArchiveStatus.completed,
              );
            }
            expect(fixture.wire.creates + fixture.native.creates, 1);
            expect(fixture.wire.promptPosts + fixture.native.prompts, 1);
            expect(fixture.wire.edges, edges);
          },
        );
      }
    }
  }
  for (final protection in ['pin', 'presence', 'permission', 'ownership']) {
    test(
      'guarded native source keeps $protection after accepted and retries only archive',
      () async {
        final fixture = _Fixture(
          AgentBackendId.opencode,
          AgentBackendId.claude,
          OpencodeProtocol.v1,
          'direct',
        );
        addTearDown(fixture.close);
        fixture.wire.onPrompt = (_) async {
          if (protection == 'pin' || protection == 'presence') {
            fixture.wire.protections.add({
              'session': {'backend': 'opencode', 'id': 'native-source'},
              'pinned': protection == 'pin',
              if (protection == 'presence')
                'until':
                    fixture.wire.now
                        .add(const Duration(minutes: 5))
                        .millisecondsSinceEpoch /
                    1000,
            });
          } else if (protection == 'permission') {
            fixture.native.permissions.add(
              const PendingRequest(id: 'live', sessionId: 'native-source'),
            );
          } else {
            fixture.wire.processSignals = true;
            fixture.wire.rows['native-source'] = {
              ...AccountHandoffWire.sessionRow('native-source', 'opencode'),
              'liveKind': 'workflow',
            };
          }
        };
        final link = await fixture.transfer();
        expect(link.accepted, isTrue);
        expect(link.sourceArchive, SourceArchiveStatus.waiting);
        expect(fixture.wire.calls, isNot(contains('archive-native')));
        fixture.wire.protections.clear();
        fixture.native.permissions.clear();
        fixture.wire.rows['native-source']?.remove('liveKind');
        expect(
          (await fixture.resume()).sourceArchive,
          SourceArchiveStatus.completed,
        );
        expect(fixture.wire.promptPosts, 1);
      },
    );
  }
  test('replacing a provider guard keeps client identity and expires the old Ref callbacks', () async {
    final fixture = _Fixture(
      AgentBackendId.opencode,
      AgentBackendId.claude,
      OpencodeProtocol.v1,
      'fresh',
    );
    addTearDown(fixture.close);
    final shared = fixture.client as MultiAgentClient;
    final previousNative = shared.opencode!;
    final previousService = fixture.service;
    fixture.container.invalidate(
      guardedSessionClientProvider(fixture.transportKey),
    );
    fixture.container.invalidate(handoffServiceProvider);
    await fixture.container.pump();
    await expectLater(
      previousNative.updateSession(
        'native-source',
        directory: '/project',
        archivedAt: fixture.wire.now,
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('đã đóng'),
        ),
      ),
    );
    await previousNative.sessions('/project');
    expect(fixture.client, same(shared));
    expect(shared.opencode, isNot(same(previousNative)));
    final link = await fixture.transfer();
    expect(link.sourceArchive, SourceArchiveStatus.completed);
    expect(
      await previousService.canArchiveNativeSource!(fixture.client, link),
      isFalse,
    );
    expect(
      fixture.wire.calls.where((call) => call == 'archive-native'),
      hasLength(1),
    );
  });
}
