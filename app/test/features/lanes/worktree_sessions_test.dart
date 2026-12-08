import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_completion.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

const _root = '/workspace/remote-cli';
const _deleted = '$_root/.worktrees/001';
const _sandbox = '$_root/.worktrees/081';

Map<String, dynamic> _session(
  String id,
  String directory, {
  String? title,
  bool archived = false,
  String? parent,
}) => {
  'id': id,
  'projectID': 'repo',
  'directory': directory,
  'title': title ?? id,
  'parentID': ?parent,
  'time': {'updated': 2000, if (archived) 'archived': 1000},
};

class _Server {
  _Server({this.global = true, this.paginate = true});

  final bool global;
  final bool paginate;
  final requests = <Uri>[];
  final rows = [
    _session('root', _root),
    _session('task', _sandbox, title: 'task 081: Workflow'),
    _session('archived', '$_root/.worktrees/082', archived: true),
    _session('child', _sandbox, parent: 'task'),
    _session('handoff', _sandbox, title: 'handoff (tạm) 081'),
    _session('onboarding', _sandbox, title: 'setup-assistant'),
  ];
  final sandboxes = List.generate(
    15,
    (i) => '$_root/.worktrees/${(81 + i).toString().padLeft(3, '0')}',
  );
  Completer<void>? sessionGate;
  int activeLists = 0;
  int maxActiveLists = 0;
  bool failPermissions = false;
  late final HttpServer server;
  late final OpencodeClient client;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    server.listen(_handle);
    addTearDown(() async {
      client.close();
      await server.close(force: true);
    });
  }

  int count(String path) => requests.where((uri) => uri.path == path).length;

  Future<void> _handle(HttpRequest request) async {
    requests.add(request.uri);
    final path = request.uri.path;
    final directory = request.uri.queryParameters['directory'];
    Object body = [];
    if (path == '/project') {
      body = [
        {'id': 'repo', 'worktree': _deleted, 'sandboxes': sandboxes},
      ];
    } else if (path == '/experimental/session') {
      if (!global) {
        request.response.statusCode = 404;
      } else {
        expect(request.uri.queryParameters['directory'], isNull);
        expect(request.uri.queryParameters['archived'], 'true');
        if (!paginate) {
          body = rows;
        } else if (request.uri.queryParameters['cursor'] == null) {
          request.response.headers.set('x-next-cursor', '1000');
          body = rows.take(2).toList();
        } else {
          expect(request.uri.queryParameters['cursor'], '1000');
          // Overlap between pages must not duplicate a session.
          body = rows.skip(1).toList();
        }
      }
    } else if (path == '/session') {
      expect(request.uri.queryParameters['scope'], 'project');
      activeLists++;
      if (activeLists > maxActiveLists) maxActiveLists = activeLists;
      await sessionGate?.future;
      if (directory == _deleted || directory == '$_root/.worktrees/085') {
        request.response.statusCode = directory == _deleted ? 404 : 500;
      } else {
        body = [
          for (final row in rows)
            if (row['directory'] == directory ||
                directory == _sandbox && row['id'] == 'root')
              row,
        ];
      }
      activeLists--;
    } else if (path == '/session/status') {
      body = directory == _sandbox
          ? {
              'task': {'type': 'busy'},
            }
          : <String, Object>{};
    } else if (path == '/permission' || path == '/question') {
      if (path == '/permission' && failPermissions && directory == _root) {
        request.response.statusCode = 500;
      } else if (directory == _sandbox) {
        body = [
          {'id': path == '/permission' ? 'per' : 'que', 'sessionID': 'task'},
        ];
      }
    } else if (!path.endsWith('/message') && path != '/session/task/todo') {
      request.response.statusCode = 404;
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

class _Harness {
  _Harness(OpencodeClient client) {
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        // Discovery assertions are independent of the idle archive sweep.
        staleLaneClockProvider.overrideWithValue(
          () => DateTime.fromMillisecondsSinceEpoch(2000, isUtc: true),
        ),
        laneClientProvider('server').overrideWithValue(client),
        sseClientFactoryProvider.overrideWithValue((_) => sse),
        sessionCompletionSchedulerProvider.overrideWithValue((_) {}),
      ],
    );
    addTearDown(container.dispose);
  }

  final sse = FakeSseClient(Uri.parse('http://127.0.0.1:1'));
  late final ProviderContainer container;
  LaneState get state => container.read(lanesControllerProvider('server'));
  LanesController get controller =>
      container.read(lanesControllerProvider('server').notifier);

  Future<void> start() async {
    state;
    await Future<void>.delayed(Duration.zero);
    await refresh();
  }

  // History windows are read after the snapshot is published.
  Future<void> refresh() async {
    await controller.refresh();
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}

void _expectSessions(_Harness harness) {
  final state = harness.state;
  expect(state.error, isNull);
  expect(state.hasSnapshot, isTrue);
  expect(
    state.lanes.keys,
    unorderedEquals(['root', 'task', 'archived', 'handoff', 'onboarding']),
  );
  expect(state.groups, hasLength(1));
  expect(state.groups.single.project.name, 'remote-cli');
  final lane = state.lanes['task']!;
  expect(lane.directory, _sandbox);
  expect(lane.projectId, 'repo');
  expect(lane.status, LaneStatus.busy);
  expect(lane.pendingPermission, 1);
  expect(lane.pendingQuestion, 1);
  expect(state.projectLabel(lane), 'remote-cli');
  expect(state.worktreeLabel(lane), '081');
  expect(state.worktreeLabel(state.lanes['root']!), isNull);
  expect(state.childSessionIds, {'child'});
  expect(state.lanes['archived']!.archivedAt, isNotNull);
  final visible = harness.container.read(visibleLanesProvider('server'));
  expect(visible.lanes.keys, unorderedEquals(['root', 'task', 'archived']));
  expect(canAutoCompleteSession(lane, const SessionFlags()), isFalse);
}

void _expectResponseReads(_Server server, Set<String> ids) {
  final reads = server.requests
      .where(
        (uri) =>
            uri.path.endsWith('/message') &&
            uri.queryParameters['limit'] == '20',
      )
      .toList();
  expect(reads.map((uri) => uri.path.split('/')[2]), unorderedEquals(ids));
  expect(reads.length, lessThanOrEqualTo(8));
  for (final uri in reads) {
    expect(
      uri.queryParameters['directory'],
      server.rows.singleWhere(
        (row) => row['id'] == uri.path.split('/')[2],
      )['directory'],
    );
  }
}

void main() {
  test('root and sandbox paths group under the most specific repository', () {
    final projects = [
      OpencodeProject(
        id: 'repo',
        worktree: _deleted,
        sandboxes: [_sandbox, '/external/feature'],
      ),
      OpencodeProject(id: 'nested', worktree: '$_root/subrepo'),
    ];
    final state = laneSnapshot(
      projects: projects,
      sessions: const [
        OpencodeSession(id: 'root', directory: _root),
        OpencodeSession(id: 'branch', directory: _sandbox),
        OpencodeSession(id: 'external', directory: '/external/feature'),
        OpencodeSession(id: 'nested', directory: '$_root/subrepo/src'),
        OpencodeSession(
          id: 'claude:branch',
          directory: _sandbox,
          backend: AgentBackendId.claude,
        ),
      ],
      statuses: const {},
      permissions: const [],
      questions: const [],
      previous: LaneState(),
    );
    expect(state.lanes['root']!.projectId, 'repo');
    expect(state.lanes['branch']!.projectId, 'repo');
    expect(state.lanes['external']!.projectId, 'repo');
    expect(state.lanes['nested']!.projectId, 'nested');
    expect(state.projectLabel(state.lanes['external']!), 'remote-cli');
    expect(state.worktreeLabel(state.lanes['external']!), 'feature');
    expect(state.worktreeLabel(state.lanes['claude:branch']!), '081');
  });

  test('v1 uses a single global list request for one page', () async {
    final server = _Server(paginate: false);
    await server.start();
    final harness = _Harness(server.client);
    await harness.start();
    _expectSessions(harness);
    expect(server.count('/experimental/session'), 1);
    _expectResponseReads(server, {'root', 'archived', 'handoff', 'onboarding'});
    expect(server.requests, hasLength(17));
  });

  test(
    'v1 global snapshot pages through worktrees before any SSE event',
    () async {
      final server = _Server();
      await server.start();
      final harness = _Harness(server.client);
      await harness.start();
      _expectSessions(harness);
      expect(server.count('/project'), 1);
      expect(server.count('/experimental/session'), 2);
      expect(server.count('/session'), 0);
      for (final path in ['/session/status', '/permission', '/question']) {
        expect(server.count(path), 3);
        expect(
          server.requests
              .where((uri) => uri.path == path)
              .map((uri) => uri.queryParameters['directory'])
              .toSet(),
          {_root, _sandbox, '$_root/.worktrees/082'},
        );
      }
      // 1 project + 2 pages + 9 live requests + 4 response windows + activity/todo.
      _expectResponseReads(server, {
        'root',
        'archived',
        'handoff',
        'onboarding',
      });
      expect(server.requests, hasLength(18));

      server.rows.add(_session('fresh', '$_root/.worktrees/083'));
      server.requests.clear();
      await harness.refresh();
      _expectResponseReads(server, {'fresh'});
      expect(harness.state.lanes['fresh']!.projectId, 'repo');
      expect(harness.state.worktreeLabel(harness.state.lanes['fresh']!), '083');

      harness.sse.emit(
        const OpencodeEvent(
          type: 'permission.replied',
          directory: _sandbox,
          properties: {'sessionID': 'task', 'requestID': 'per'},
        ),
      );
      harness.sse.emit(
        const OpencodeEvent(
          type: 'session.updated',
          directory: _sandbox,
          properties: {
            'info': {'id': 'task', 'title': 'Updated workflow'},
          },
        ),
      );
      expect(harness.state.lanes['task']!.directory, _sandbox);
      expect(harness.state.lanes['task']!.pendingPermission, 0);
      expect(harness.state.lanes['task']!.title, 'Updated workflow');
      expect(harness.state.worktreeLabel(harness.state.lanes['task']!), '081');
    },
  );

  test('v1 fallback includes repo root and every sandbox despite directory failures', () async {
    final server = _Server(global: false);
    await server.start();
    final harness = _Harness(server.client);
    await harness.start();
    _expectSessions(harness);
    expect(server.count('/experimental/session'), 1);
    expect(server.count('/session'), 17);
    expect(
      server.requests
          .where((uri) => uri.path == '/session')
          .map((uri) => uri.queryParameters['directory'])
          .toSet(),
      {_root, _deleted, ...server.sandboxes},
    );
    // The unsupported probe is paid once per client connection.
    _expectResponseReads(server, {'root', 'archived', 'handoff', 'onboarding'});
    expect(server.requests, hasLength(34));
    server.requests.clear();
    await harness.refresh();
    _expectSessions(harness);
    expect(server.count('/experimental/session'), 0);
    _expectResponseReads(server, {});
    expect(server.requests, hasLength(29));
  });

  test('fallback bounds concurrent directory lists at four', () async {
    final server = _Server(global: false)..sessionGate = Completer<void>();
    await server.start();
    final harness = _Harness(server.client);
    final loading = harness.start();
    for (var i = 0; i < 100 && server.activeLists < 4; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(server.activeLists, 4);
    expect(server.count('/session'), 4);
    server.sessionGate!.complete();
    await loading;
    _expectSessions(harness);
    expect(server.maxActiveLists, 4);
  });

  test('unavailable live state keeps other directories and prevents auto-completion', () async {
    final server = _Server()..failPermissions = true;
    await server.start();
    final harness = _Harness(server.client);
    await harness.start();
    expect(harness.state.error, isNull);
    expect(harness.state.lanes['task']!.status, LaneStatus.busy);
    final unavailable = harness.state.lanes['root']!;
    expect(unavailable.status, LaneStatus.error);
    expect(canAutoCompleteSession(unavailable, const SessionFlags()), isFalse);
  });
}
