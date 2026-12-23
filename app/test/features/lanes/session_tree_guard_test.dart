import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/core/opencode/semver.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/session_tree_guard.dart';

import '../../support/fake_chat.dart';

final at = DateTime.utc(2026, 12, 7, 12);
Lane lane(String id) =>
    Lane(id: id, title: id, directory: '/p', projectId: 'p', updatedAt: at);

class Wire extends OpencodeClient {
  Wire(this.version) : super(baseUrl: Uri.parse('http://127.0.0.1:1'));
  final OpencodeProtocol version;
  final rows = <String, Map<String, dynamic>>{};
  int archives = 0;
  bool failed = false;
  @override
  OpencodeProtocol get protocol => version;
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {};
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      [];
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async =>
      [];
  void add(String id, {String? parent, Map<String, dynamic>? metadata}) {
    rows[id] = {
      ...OpencodeSession(
        id: id,
        directory: '/p',
        parentId: parent,
        updatedAt: at,
      ).toJson(),
      'metadata': metadata,
    };
  }

  Object wrap(Object value) =>
      protocol == OpencodeProtocol.v1 ? value : {'data': value};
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
    if (failed) throw StateError('Unreadable');
    final parts = path.split('/');
    if (method == 'PATCH') {
      archives++;
      return wrap(rows[parts[2]]!);
    }
    if (path == '/session' || path.endsWith('/children')) {
      final parent = path == '/session' ? query['parentID'] : parts[2];
      return wrap(
        rows.values.where((row) => row['parentID'] == parent).toList(),
      );
    }
    if (!rows.containsKey(parts[2])) {
      throw OpencodeHttpException(404, method, path);
    }
    return wrap(rows[parts[2]]!);
  }
}

class BridgeWire extends RcBridgeClient {
  BridgeWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final edges = <Map<String, dynamic>>[];
  final scopes = <String, Map<String, dynamic>>{};
  final reads = <Map<String, String>>[];
  Map<String, dynamic>? checked;
  bool blocked = true;
  bool failed = false;
  bool degraded = false;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (failed) throw StateError('Offline bridge');
    if (path == '/session-links') {
      reads.add(query);
      return {'edges': edges, ...?scopes[query['id']], 'degraded': degraded};
    }
    checked = body;
    return {'blocked': blocked, 'readyAt': null};
  }
}

void main() {
  test('archive transport retains custom chat, snapshot and prompt implementations', () async {
    final source = FakeChatClient()..archiveSupported = true;
    var checks = 0;
    final client = guardSessionTransport(source, (_, _) async {
      checks++;
      throw StateError('Open child');
    });
    client.setDefaultSystemPrompt(() async => 'session prompt');
    expect(await source.defaultSystemPrompt(), 'session prompt');
    expect(await client.projects(), source.projectList);
    expect(await client.sessions('/project'), source.sessionLists['/project']);
    expect(await client.globalSessions(), isNull);
    expect(await client.chatOptions(directory: '/project'), source.options);
    await client.promptAsync('ses_chat', directory: '/project', text: 'hello');
    expect(source.prompts.single['text'], 'hello');
    expect(await client.supportsSessionArchive(), true);
    await expectLater(
      client.updateSession('ses_chat', directory: '/project', archivedAt: at),
      throwsStateError,
    );
    expect(checks, 1);
    expect(source.updates, isEmpty);
  });

  for (final protocol in OpencodeProtocol.values) {
    test(
      '$protocol standalone native archive retains source pin and presence even for a leaf or takeover',
      () async {
        final wire = Wire(protocol)..add('ses_root');
        String? stored;
        final protections = <Map<String, dynamic>>[];
        final guard = SessionTreeGuard(
          read: () async => stored,
          write: (value) async {
            stored = value;
          },
          now: () => at,
          protections: () => protections,
        );
        for (final direct in [false, true]) {
          if (direct) wire.add('ses_target', parent: 'ses_root');
          for (final pinned in [true, false]) {
            protections.add({
              'session': {'backend': 'opencode', 'id': 'ses_root'},
              'pinned': pinned,
              if (!pinned)
                'until':
                    at.add(const Duration(minutes: 5)).millisecondsSinceEpoch /
                    1000,
            });
            expect(
              await guard.allows(
                wire,
                lane('ses_root'),
                takeover: direct ? 'opencode:ses_target' : null,
              ),
              isFalse,
            );
            protections.clear();
          }
          expect(
            await guard.allows(
              wire,
              lane('ses_root'),
              takeover: direct ? 'opencode:ses_target' : null,
            ),
            isTrue,
          );
        }
      },
    );
    test(
      '$protocol takeover requires fresh direct metadata and keeps an open sibling',
      () async {
        final wire = Wire(protocol)
          ..add('ses_root')
          ..add('ses_target');
        String? stored;
        final guard = SessionTreeGuard(
          read: () async => stored,
          write: (value) async {
            stored = value;
          },
          now: () => at,
        );
        final local = LaneState(sessionParents: {'ses_target': 'ses_root'});
        expect(
          await guard.allows(
            wire,
            lane('ses_root'),
            local: local,
            takeover: 'opencode:ses_target',
          ),
          false,
        );
        wire.rows['ses_target']!['parentID'] = 'ses_root';
        expect(
          await guard.allows(
            wire,
            lane('ses_root'),
            takeover: 'opencode:ses_target',
          ),
          true,
        );
        wire.add('ses_sibling', parent: 'ses_root');
        expect(
          await guard.allows(
            wire,
            lane('ses_root'),
            takeover: 'opencode:ses_target',
          ),
          false,
        );
        wire.add('ses_leaf', parent: 'ses_target');
        expect(
          await guard.allows(
            wire,
            lane('ses_root'),
            takeover: 'opencode:ses_leaf',
          ),
          false,
        );
      },
    );
    test(
      '$protocol snapshots persist rcParent without hiding a normal worker or changing opener on resume',
      () async {
        final wire = Wire(protocol)
          ..add('ses_root')
          ..add('ses_worker');
        String? stored;
        final guard = SessionTreeGuard(
          read: () async => stored,
          write: (value) async {
            stored = value;
          },
          now: () => at,
        );
        await guard.observeMetadata(
          wire.wrap([
            wire.rows['ses_root'],
            {
              ...wire.rows['ses_worker']!,
              'metadata': {
                'rcParent': {'backend': 'opencode', 'id': 'ses_root'},
              },
            },
          ]),
        );
        expect(await guard.allows(wire, lane('ses_root')), false);
        expect(wire.rows['ses_worker']!['parentID'], null);
        await expectLater(
          guard.observeMetadata([
            {
              ...wire.rows['ses_worker']!,
              'metadata': {
                'rcParent': {'backend': 'claude', 'id': 'another'},
              },
            },
          ]),
          throwsStateError,
        );
        expect(
          jsonDecode(stored!)['parents']['opencode:ses_worker'],
          'opencode:ses_root',
        );
      },
    );
    test(
      '$protocol closes three native levels bottom up and persists across restart',
      () async {
        final wire = Wire(protocol)
          ..add('ses_root')
          ..add('ses_child', parent: 'ses_root')
          ..add('ses_leaf', parent: 'ses_child');
        String? stored;
        var clock = at;
        SessionTreeGuard guard() => SessionTreeGuard(
          read: () async => stored,
          write: (value) async {
            stored = value;
          },
          now: () => clock,
        );
        expect(await guard().allows(wire, lane('ses_root')), false);
        expect(await guard().allows(wire, lane('ses_child')), false);
        expect(await guard().allows(wire, lane('ses_leaf')), true);
        wire.rows['ses_leaf']!['time']['archived'] =
            clock.millisecondsSinceEpoch;
        expect(await guard().allows(wire, lane('ses_child')), false);
        clock = clock.add(const Duration(minutes: 5));
        expect(await guard().allows(wire, lane('ses_child')), true);
        wire.rows['ses_child']!['time']['archived'] =
            clock.millisecondsSinceEpoch;
        expect(await guard().allows(wire, lane('ses_root')), false);
        clock = clock.add(const Duration(minutes: 5));
        expect(await guard().allows(wire, lane('ses_root')), true);
        wire.rows['ses_leaf']!['time']['archived'] = 0;
        expect(await guard().allows(wire, lane('ses_root')), false);
      },
    );

    test(
      '$protocol missing state holds, confirmed deletion releases, cycles fail',
      () async {
        final wire = Wire(protocol)
          ..add('ses_root')
          ..add('ses_child', parent: 'ses_root');
        String? stored;
        var clock = at;
        final guard = SessionTreeGuard(
          read: () async => stored,
          write: (value) async {
            stored = value;
          },
          now: () => clock,
        );
        expect(await guard.allows(wire, lane('ses_root')), false);
        wire.failed = true;
        await expectLater(
          guard.allows(wire, lane('ses_root')),
          throwsStateError,
        );
        wire.failed = false;
        wire.rows.remove('ses_child');
        expect(await guard.allows(wire, lane('ses_root')), false);
        clock = clock.add(const Duration(minutes: 5));
        expect(await guard.allows(wire, lane('ses_root')), true);
        wire.add('ses_child', parent: 'ses_root');
        wire.rows['ses_root']!['parentID'] = 'ses_child';
        await expectLater(
          guard.allows(wire, lane('ses_root')),
          throwsStateError,
        );
      },
    );

    test(
      '$protocol native archive transport gates handoff and manual archive bypasses',
      () async {
        final wire = Wire(protocol)..add('ses_root');
        final transport = guardSessionTransport(wire, (_, _) async {
          throw StateError('Open child');
        });
        await expectLater(
          transport.updateSession('ses_root', directory: '/p', archivedAt: at),
          throwsStateError,
        );
        expect(wire.archives, 0);
        await runZoned(
          () => transport.updateSession(
            'ses_root',
            directory: '/p',
            archivedAt: at,
          ),
          zoneValues: {manualSessionArchive: true},
        );
        expect(wire.archives, 1);
        expect(transport is OpencodeV2Client, protocol == OpencodeProtocol.v2);
      },
    );
  }

  test('mixed CLI tree supplies authenticated native grandchild state to common ledger', () async {
    final native = Wire(OpencodeProtocol.v1)
      ..add('ses_root')
      ..add('ses_leaf');
    final bridge = BridgeWire();
    addTearDown(bridge.close);
    bridge.edges.addAll([
      {
        'opener': {'backend': 'opencode', 'id': 'ses_root'},
        'opened': {'backend': 'claude', 'id': 'account:worker'},
      },
      {
        'opener': {'backend': 'claude', 'id': 'account:worker'},
        'opened': {'backend': 'opencode', 'id': 'ses_leaf'},
      },
    ]);
    final shared = MultiAgentClient(
      opencode: native,
      backends: {},
      bridge: bridge,
    );
    String? stored;
    final guard = SessionTreeGuard(
      read: () async => stored,
      write: (value) async {
        stored = value;
      },
      now: () => at,
    );
    expect(await guard.allows(shared, lane('ses_root')), false);
    final states = bridge.checked!['states'] as List;
    expect(
      states.any(
        (row) => row['session']['id'] == 'ses_leaf' && row['closed'] == false,
      ),
      true,
    );
    bridge.blocked = false;
    expect(await guard.allows(shared, lane('ses_root')), true);
    bridge.failed = true;
    await expectLater(guard.allows(shared, lane('ses_root')), throwsStateError);
    expect(
      jsonDecode(stored!)['parents']['opencode:ses_leaf'],
      'claude:account:worker',
    );
  });

  Map<String, dynamic> edge(String parent, String child) => {
    'opener': relationRef(parent),
    'opened': relationRef(child),
  };

  for (final scoped in [false, true]) {
    test(
      'archive sends the expected merged edges with scoped=$scoped',
      () async {
        const root = 'opencode:ses_root';
        const nativeChild = 'opencode:ses_native';
        const worker = 'claude:account:worker';
        const newer = 'claude:account:newer';
        final direct = edge(root, worker);
        final unrelated = edge('claude:account:other', 'claude:account:child');
        final downstream = edge(nativeChild, 'opencode:ses_downstream');
        final bridge = BridgeWire()
          ..edges.addAll([direct, unrelated, downstream]);
        addTearDown(bridge.close);
        if (scoped) {
          bridge.scopes.addAll({
            'ses_root': {
              'scoped': true,
              'nodes': [
                for (final key in [root, worker, newer]) relationRef(key),
              ],
              'edges': [direct],
            },
            'ses_native': {
              'scoped': true,
              'nodes': [
                relationRef(nativeChild),
                relationRef('opencode:ses_downstream'),
              ],
              'edges': [downstream],
            },
          });
        }
        final native = Wire(OpencodeProtocol.v1)
          ..add('ses_root')
          ..add('ses_native', parent: 'ses_root')
          ..add('ses_downstream')
          ..add('ses_managed', metadata: {'rcParent': relationRef(root)});
        final shared = MultiAgentClient(
          opencode: native,
          backends: {},
          bridge: bridge,
        );
        String stored = jsonEncode({
          'parents': {
            'opencode:ses_managed': root,
            'claude:account:child': 'claude:account:other',
            'opencode:ses_other_child': 'opencode:ses_other',
            'claude:account:lineage_child': newer,
          },
        });
        final guard = SessionTreeGuard(
          read: () async => stored,
          write: (value) async {
            stored = value;
          },
          now: () => at,
          protections: () => [
            {'session': relationRef(worker), 'pinned': true},
          ],
        );
        if (scoped) {
          bridge.scopes['ses_managed'] = {
            'scoped': true,
            'nodes': [relationRef('opencode:ses_managed')],
            'edges': [],
          };
        }
        expect(
          await guard.allows(shared, lane('ses_root'), takeover: worker),
          false,
        );
        expect(bridge.reads, [
          {'backend': 'opencode', 'id': 'ses_root'},
          if (scoped) ...[
            {'backend': 'opencode', 'id': 'ses_managed'},
            {'backend': 'opencode', 'id': 'ses_native'},
          ],
        ]);
        final checked = bridge.checked!;
        expect(
          checked['edges'],
          unorderedEquals([
            direct,
            edge(root, nativeChild),
            downstream,
            edge(root, 'opencode:ses_managed'),
            edge(newer, 'claude:account:lineage_child'),
            if (!scoped) ...[
              unrelated,
              edge('opencode:ses_other', 'opencode:ses_other_child'),
            ],
          ]),
        );
        expect(checked['takeover'], relationRef(worker));
        expect(checked['protections'], [
          {'session': relationRef(worker), 'pinned': true},
        ]);
        expect(
          (checked['states'] as List).map((row) => row['session']['id']),
          unorderedEquals([
            'ses_root',
            'ses_native',
            'ses_managed',
            'ses_downstream',
          ]),
        );
        expect(
          jsonDecode(stored)['parents']['claude:account:child'],
          'claude:account:other',
        );
        bridge.blocked = false;
        expect(
          await guard.allows(shared, lane('ses_root'), takeover: worker),
          true,
        );
        bridge.checked = null;
        bridge.degraded = true;
        expect(await guard.allows(shared, lane('ses_root')), false);
        expect(bridge.checked, isNull);
        bridge.degraded = false;
        bridge.failed = true;
        await expectLater(
          guard.allows(shared, lane('ses_root')),
          throwsStateError,
        );
        expect(bridge.checked, isNull);
      },
    );
  }

  test(
    'children recorded under an older leader generation belong to the newest',
    () async {
      const older = 'opencode:ses_old_leader';
      const root = 'opencode:ses_new_leader';
      const child = 'opencode:ses_lane';
      final bridge = BridgeWire()
        ..scopes['ses_new_leader'] = {
          'scoped': true,
          'nodes': [
            for (final key in [root, older, child]) relationRef(key),
          ],
          'edges': [edge(older, child)],
          'lineage': [
            {'previous': relationRef(older), 'newer': relationRef(root)},
          ],
        };
      addTearDown(bridge.close);
      final native = Wire(OpencodeProtocol.v1)
        ..add('ses_new_leader')
        ..add('ses_lane', metadata: {'rcParent': relationRef(older)});
      final shared = MultiAgentClient(
        opencode: native,
        backends: {},
        bridge: bridge,
      );
      final guard = SessionTreeGuard(
        read: () async => null,
        write: (_) async {},
        now: () => at,
      );
      expect(await guard.allows(shared, lane('ses_new_leader')), false);
      final checked = bridge.checked!;
      expect(
        (checked['states'] as List).map((row) => row['session']['id']),
        unorderedEquals(['ses_new_leader', 'ses_lane']),
      );
      expect(checked['edges'], [edge(older, child)]);
    },
  );

  test('scoped ancestors expose opener conflicts and cycles', () async {
    const root = 'opencode:ses_root';
    const opener = 'claude:account:opener';
    final bridge = BridgeWire();
    addTearDown(bridge.close);
    final scope = bridge.scopes['ses_root'] = {
      'scoped': true,
      'nodes': [relationRef(root), relationRef(opener)],
      'edges': [edge(opener, root)],
    };
    final native = Wire(OpencodeProtocol.v1)..add('ses_root');
    final shared = MultiAgentClient(
      opencode: native,
      backends: {},
      bridge: bridge,
    );
    String? stored = jsonEncode({
      'parents': {root: 'claude:account:previous'},
    });
    final guard = SessionTreeGuard(
      read: () async => stored,
      write: (value) async {
        stored = value;
      },
      now: () => at,
    );
    await expectLater(guard.allows(shared, lane('ses_root')), throwsStateError);
    expect(bridge.checked, isNull);
    stored = null;
    scope['edges'] = [edge(opener, root), edge(root, opener)];
    await expectLater(guard.allows(shared, lane('ses_root')), throwsStateError);
    expect(bridge.checked, isNull);
  });

  test(
    'direct child lookup scopes the opener and accepts legacy snapshots',
    () async {
      final bridge = BridgeWire();
      addTearDown(bridge.close);
      final opener = relationRef('claude:account:root');
      final opened = relationRef('opencode:ses_child');
      final direct = edge('claude:account:root', 'opencode:ses_child');
      bridge.edges.add(direct);
      expect(
        await bridge.isDirectSessionChild(opener: opener, opened: opened),
        true,
      );
      bridge.scopes['account:root'] = {
        'scoped': true,
        'nodes': [opener, opened],
        'edges': [direct],
      };
      expect(
        await bridge.isDirectSessionChild(opener: opener, opened: opened),
        true,
      );
      expect(bridge.reads, [opener, opener]);
      bridge.degraded = true;
      await expectLater(
        bridge.isDirectSessionChild(opener: opener, opened: opened),
        throwsFormatException,
      );
    },
  );

  group('185 owner report / pending reply / deleted child', () {
    SessionTreeGuard make(
      List<String> store, {
      Future<bool> Function(Lane)? holds,
    }) => SessionTreeGuard(
      read: () async => store.isEmpty ? null : store.last,
      write: (value) async => store.add(value),
      now: () => at,
      holds: holds,
    );

    test('bridge check receives the directories of the branch', () async {
      final bridge = BridgeWire()
        ..blocked = false
        ..edges.add({
          'opener': relationRef('opencode:ses_root'),
          'opened': relationRef('opencode:ses_child'),
        });
      addTearDown(bridge.close);
      final native = Wire(OpencodeProtocol.v1)
        ..add('ses_root')
        ..add('ses_child', parent: 'ses_root');
      final shared = MultiAgentClient(
        opencode: native,
        backends: {},
        bridge: bridge,
      );
      expect(await make([]).allows(shared, lane('ses_root')), isTrue);
      final directories = bridge.checked!['directories'] as List;
      expect(
        directories.map((row) => row['session']['id']),
        containsAll(['ses_root', 'ses_child']),
      );
      expect(directories.every((row) => row['directory'] == '/p'), isTrue);
    });

    test('bridge owner_report block keeps the leader', () async {
      final bridge = BridgeWire()..blocked = true;
      addTearDown(bridge.close);
      final shared = MultiAgentClient(
        opencode: Wire(OpencodeProtocol.v1)..add('ses_root'),
        backends: {},
        bridge: bridge,
      );
      expect(await make([]).allows(shared, lane('ses_root')), isFalse);
    });

    test(
      'a pending reply on the session or a child keeps the leader',
      () async {
        final native = Wire(OpencodeProtocol.v1)
          ..add('ses_root')
          ..add('ses_child', parent: 'ses_root');
        native.rows['ses_child']!['time'] = {
          ...native.rows['ses_child']!['time'] as Map<String, dynamic>,
          'archived': 1,
        };
        final local = LaneState(
          lanes: {'ses_root': lane('ses_root'), 'ses_child': lane('ses_child')},
          displayParents: {'opencode:ses_child': 'opencode:ses_root'},
        );
        for (final holder in ['ses_root', 'ses_child']) {
          final store = <String>[];
          final guard = make(store, holds: (row) async => row.id == holder);
          expect(
            await guard.allows(native, lane('ses_root'), local: local),
            isFalse,
          );
          // Held before any tree read: nothing was recorded.
          expect(store, isEmpty);
        }
        final store = <String>[];
        await make(
          store,
          holds: (row) async => false,
        ).allows(native, lane('ses_root'), local: local);
        expect(store, isNotEmpty);
      },
    );

    test('a waiting child (question card) keeps the leader', () async {
      final native = Wire(OpencodeProtocol.v1)..add('ses_root');
      final local = LaneState(
        lanes: {
          'ses_root': lane('ses_root'),
          'ses_child': lane('ses_child').copyWith(pendingQuestion: 1),
        },
        displayParents: {'opencode:ses_child': 'opencode:ses_root'},
      );
      expect(
        await make([]).allows(native, lane('ses_root'), local: local),
        isFalse,
      );
    });

    test('a child deleted from the store counts as closed when the bridge saw the edge', () async {
      final bridge = BridgeWire()
        ..blocked = false
        ..edges.add({
          'opener': relationRef('opencode:ses_root'),
          'opened': relationRef('opencode:ses_gone'),
        });
      addTearDown(bridge.close);
      final shared = MultiAgentClient(
        opencode: Wire(OpencodeProtocol.v1)..add('ses_root'),
        backends: {},
        bridge: bridge,
      );
      expect(await make([]).allows(shared, lane('ses_root')), isTrue);
      final states = bridge.checked!['states'] as List;
      expect(
        states.any(
          (row) => row['session']['id'] == 'ses_gone' && row['closed'] == true,
        ),
        isTrue,
      );
    });

    test('an unknown 404 with no bridge edge still fails closed', () async {
      final native = Wire(OpencodeProtocol.v1)..add('ses_root');
      final local = LaneState(sessionParents: {'ses_gone': 'ses_root'});
      await expectLater(
        make([]).allows(native, lane('ses_root'), local: local),
        throwsA(isA<OpencodeHttpException>()),
      );
    });
  });
}
