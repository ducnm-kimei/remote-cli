import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/provider_activity.dart';

import '../../support/fake_provider_client.dart';

void main() {
  test('checks projects, roots, sandboxes and CLI directories and deduplicates sessions', () async {
    final client = FakeProviderClient()
      ..projectList = [
        OpencodeProject(
          id: 'p',
          worktree: '/fixture/project/.worktrees/branch',
          projectRoot: '/fixture/project',
          sandboxes: const ['/fixture/sandbox'],
        ),
      ]
      ..globalList = const [
        OpencodeSession(id: 'attached', directory: '/fixture/cli-directory'),
      ]
      ..statuses['/fixture/cli-directory'] = {
        'attached': const OpencodeSessionStatus(type: 'retry'),
      }
      ..permissions['/fixture/sandbox'] = const [
        PendingRequest(id: 'permission', sessionId: 'waiting'),
      ]
      ..questions['/fixture/project/.worktrees/branch'] = const [
        PendingRequest(id: 'question', sessionId: 'waiting'),
      ];
    final result = await loadProviderActivity(client);
    expect(result.complete, isTrue);
    expect(result.sessionIds, {'attached', 'waiting'});
    expect(result.idle, isFalse);
    expect(
      client.checkedDirectories,
      containsAll([
        null,
        '/fixture/project',
        '/fixture/project/.worktrees/branch',
        '/fixture/sandbox',
        '/fixture/cli-directory',
      ]),
    );
  });

  test(
    'old server discovers sibling worktrees from project-scoped sessions',
    () async {
      final client = FakeProviderClient()
        ..globalList = null
        ..directorySessions['/fixture/project'] = const [
          OpencodeSession(
            id: 'attached',
            directory: '/fixture/sibling-worktree',
          ),
        ]
        ..statuses['/fixture/sibling-worktree'] = {
          'attached': const OpencodeSessionStatus(type: 'busy'),
        };
      final result = await loadProviderActivity(client);
      expect(result.complete, isTrue);
      expect(result.sessionIds, {'attached'});
      expect(client.checkedDirectories, contains('/fixture/sibling-worktree'));
    },
  );

  test('only explicit idle and empty pending lists are safe', () async {
    final client = FakeProviderClient()
      ..statuses[null] = {'done': const OpencodeSessionStatus(type: 'idle')};
    expect((await loadProviderActivity(client)).idle, isTrue);
    client.statuses[null]!['unknown-state'] = const OpencodeSessionStatus(
      type: 'future-state',
    );
    expect((await loadProviderActivity(client)).sessionIds, {'unknown-state'});
  });

  for (final failure in [
    'projects',
    'sessions',
    'status',
    'permission',
    'question',
  ]) {
    test('incomplete $failure check is never idle', () async {
      final client = FakeProviderClient();
      switch (failure) {
        case 'projects':
          client.failDiscovery = true;
        case 'sessions':
          client.failGlobalDiscovery = true;
        case 'status':
          client.failedDirectories.add('/fixture/project');
        case 'permission':
          client.failedPermissions.add('/fixture/project');
        case 'question':
          client.failedQuestions.add('/fixture/project');
      }
      final result = await loadProviderActivity(client);
      expect(result.complete, isFalse);
      expect(result.idle, isFalse);
    });
  }

  test('display lists skip a bad row while the provider check fails', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      final response = switch (request.uri.path) {
        '/project' => [
          null,
          {'id': 'p', 'worktree': '/fixture/project'},
        ],
        '/session/status' => {
          'a': {'type': 'busy'},
          'bad': {},
        },
        _ => [
          {},
          {'id': 'a', 'sessionID': 'a', 'directory': '/fixture/project'},
        ],
      };
      request.response.write(jsonEncode(response));
      unawaited(request.response.close());
    });
    final client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(client.close);
    expect(await client.projects(), hasLength(1));
    expect(await client.sessions('/fixture/project'), hasLength(1));
    expect(await client.globalSessions(), hasLength(1));
    expect((await client.sessionStatus())['a']?.type, 'busy');
    expect(await client.pendingPermissions(), hasLength(1));
    expect((await loadProviderActivity(client)).complete, isFalse);
  });

  for (final fixture in <(String, Object)>[
    ('/project', [null]),
    ('/project', [{}]),
    (
      '/project',
      [
        {
          'id': 'p',
          'worktree': '/fixture/project',
          'sandboxes': [null],
        },
      ],
    ),
    (
      '/project',
      [
        {'id': 'p', 'worktree': 'relative/project'},
      ],
    ),
    ('/experimental/session', [{}]),
    ('/experimental/session', [null]),
    (
      '/experimental/session',
      [
        {'id': 'session-without-directory'},
      ],
    ),
    ('/session', [{}]),
    ('/session', [null]),
    ('/session/status', {'session': {}}),
    ('/session/status', []),
    ('/permission', [{}]),
    ('/permission', [null]),
    (
      '/question',
      [
        {'id': 'question-without-session'},
      ],
    ),
  ]) {
    test(
      'malformed ${fixture.$1} ${jsonEncode(fixture.$2)} cannot authorize disposal',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) {
          final path = request.uri.path;
          if (fixture.$1 == '/session' && path == '/experimental/session') {
            request.response.statusCode = HttpStatus.notFound;
            unawaited(request.response.close());
            return;
          }
          final response = path == fixture.$1
              ? fixture.$2
              : switch (path) {
                  '/project' => [
                    {'id': 'p', 'worktree': '/fixture/project'},
                  ],
                  '/session/status' => <String, Object>{},
                  _ => <Object>[],
                };
          request.response.write(jsonEncode(response));
          unawaited(request.response.close());
        });
        final client = OpencodeClient(
          baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        );
        addTearDown(client.close);
        final result = await loadProviderActivity(client);
        expect(result.complete, isFalse);
        expect(result.idle, isFalse);
      },
    );
  }
}
