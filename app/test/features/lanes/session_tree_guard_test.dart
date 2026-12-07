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
  Map<String, dynamic>? checked;
  bool blocked = true;
  bool failed = false;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (failed) throw StateError('Offline bridge');
    if (path == '/session-links') return {'edges': edges, 'degraded': false};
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
}
