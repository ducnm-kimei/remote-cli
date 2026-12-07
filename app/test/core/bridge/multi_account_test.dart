import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_cli_picker.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

void main() {
  setUpAll(() {
    HttpOverrides.global = null;
  });
  late HttpServer server;
  late RcBridgeClient wire;
  late BridgeSessionClient claude;
  late MultiAgentClient multi;
  final lists = <String, int>{};
  final prompts = <Map<String, dynamic>>[];
  final queries = <Map<String, String>>[];
  var active = false;
  var failList = false;
  var paging = false;
  var archivePaging = false;
  Completer<void>? pageGate;
  Completer<void>? pageStarted;
  var becameActive = false;
  var workflow = false;
  final sseResponses = <HttpResponse>[];
  Map<String, dynamic> row(int i, String backend) => {
    'id': backend == 'claude' ? 'account${i % 2}:session$i' : 'agy:session$i',
    'backend': backend,
    'title': 'Session $i',
    'directory': '/project/$i',
    'createdAt': '2026-12-05T10:00:00Z',
    'updatedAt': '2026-12-05T10:00:00Z',
    'status': active && backend == 'claude' ? 'active' : 'idle',
    'origin': 'terminal',
    'state': active && backend == 'claude' ? 'running' : 'finished',
    if (workflow && backend == 'opencode') ...{
      'id': 'ses_workflow',
      'origin': 'workflow',
      'state': 'running',
      'status': 'active',
      'liveKind': 'headless',
      'liveOnTerminal': false,
    },
    if (backend == 'claude') ...{
      'account': 'account${i % 2}',
      'accountLabel': 'claude${i % 2 + 1}',
    },
  };

  setUp(() async {
    lists.clear();
    prompts.clear();
    queries.clear();
    sseResponses.clear();
    active = false;
    failList = false;
    paging = false;
    archivePaging = false;
    pageGate = null;
    pageStarted = null;
    becameActive = false;
    workflow = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path;
      final backend = request.uri.queryParameters['backend'] ?? 'claude';
      Object result = <Object>[];
      if (path == '/events') {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.bufferOutput = false;
        request.response.write(': hb\n\n');
        await request.response.flush();
        sseResponses.add(request.response);
        return;
      }
      if (path == '/accounts') {
        result = [
          for (final id in ['default', 'hidden', 'ready'])
            {
              'id': id,
              'label': id,
              'configDir': '/home/fixture/.claude-$id',
              'loggedIn': id != 'default',
              'hidden': id == 'hidden',
            },
        ];
      } else if (path == '/sessions' && request.method == 'GET') {
        request.response.headers.set('X-RC-Scanned-At', '2026-12-06T08:09:00Z');
        lists.update(backend, (count) => count + 1, ifAbsent: () => 1);
        queries.add(request.uri.queryParameters);
        if (failList) {
          request.response.statusCode = 503;
          result = {
            'error': {
              'code': 'claude_sessions_unreadable',
              'message': 'Không đọc được thư mục session Claude.',
            },
          };
        } else if (paging) {
          final archived =
              archivePaging && request.uri.queryParameters['archived'] == '1';
          if (request.uri.queryParameters['before'] == null) {
            request.response.headers.set(
              'X-RC-Next-Cursor',
              archived ? 'archived-two' : 'page-two',
            );
            result = [
              {
                ...row(archived ? 2 : 0, backend),
                if (archivePaging) 'archived': archived,
              },
            ];
          } else {
            pageStarted?.complete();
            await pageGate?.future;
            result = [
              {
                ...row(archived ? 3 : 1, backend),
                if (archivePaging) 'archived': archived,
              },
            ];
          }
        } else {
          result = [for (var i = 0; i < 300; i++) row(i, backend)];
        }
      } else if (path.endsWith('/prompt')) {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        prompts.add(body);
        if (becameActive && body['confirmActive'] != true) {
          request.response.statusCode = 409;
          result = {
            'error': {
              'code': 'session_active',
              'message': 'Session đang chạy ở terminal — vẫn gửi?',
            },
          };
        } else {
          result = {'id': body['id'], 'accepted': true, 'duplicate': false};
        }
      } else if (path == '/sessions' && request.method == 'POST') {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        result = {
          ...row(0, 'claude'),
          'account': body['account'],
          'id': '${body['account']}:created',
        };
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(result));
      await request.response.close();
    });
    wire = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'fixture',
    );
    BridgeSessionClient adapter(AgentBackendId backend) => BridgeSessionClient(
      wire,
      backend,
      BridgeBackendInfo.fromJson({
        'id': backend.name,
        'installed': true,
        'capabilities': {
          'sessions': true,
          'prompt': true,
          'history': true,
          'permissions': true,
        },
        'accounts': [
          for (var i = 0; i < 2; i++)
            {
              'id': 'account$i',
              'label': 'claude${i + 1}',
              'configDir': '/home/fixture/.claude-$i',
            },
        ],
      }),
    );
    claude = adapter(AgentBackendId.claude);
    multi = MultiAgentClient(
      opencode: FakeLaneClient(),
      backends: {
        AgentBackendId.claude: claude,
        AgentBackendId.antigravity: adapter(AgentBackendId.antigravity),
      },
      bridge: wire,
    );
  });

  tearDown(() async {
    await wire.close();
    await server.close(force: true);
  });

  test('300 directories share one list per backend per refresh, including projects and statuses', () async {
    multi.beginRefresh();
    final projects = await multi.projects();
    expect(projects, hasLength(300));
    await Future.wait([
      for (final project in projects) ...[
        multi.sessions(project.worktree),
        multi.sessionStatus(directory: project.worktree),
      ],
    ]);
    expect(lists, {'claude': 1, 'antigravity': 1});
    multi.beginRefresh();
    await Future.wait([multi.sessions(''), multi.sessionStatus()]);
    expect(lists, {'claude': 2, 'antigravity': 2});
  });

  test('implicit new session selects the visible authenticated account from the latest registry', () async {
    await wire.accounts(includeHidden: true);
    expect(claude.accounts.map((a) => a.id), ['default', 'hidden', 'ready']);
    final created = await claude.createForAccount('/project');
    expect((created as AccountSession).source.account, 'ready');
    await expectLater(
      claude.createForAccount('/project', account: 'hidden'),
      throwsStateError,
    );
    await expectLater(
      claude.createForAccount('/project', account: 'default'),
      throwsStateError,
    );
  });

  test(
    'manual scan sends refresh=1, coalesces callers and remembers scannedAt',
    () async {
      await Future.wait([wire.scanSessions(), wire.scanSessions()]);
      expect(queries.where((query) => query['refresh'] == '1'), hasLength(1));
      expect(wire.scannedAt, DateTime.utc(2026, 12, 6, 8, 9));
    },
  );

  test('opencode run process overrides an idle native server until process disappears', () async {
    workflow = true;
    wire.processSignals = true;
    final sessions = <String, OpencodeSession>{
      'ses_workflow': const OpencodeSession(
        id: 'ses_workflow',
        title: 'Native title',
        directory: '/project',
      ),
    };
    final statuses = <String, OpencodeSessionStatus>{};
    await multi.applyProcessSnapshot(sessions, statuses);
    expect(statuses['ses_workflow']!.type, 'busy');
    expect(
      (sessions['ses_workflow'] as AccountSession).source.liveKind,
      'headless',
    );
    expect(sessions['ses_workflow']!.title, 'Native title');
    workflow = false;
    multi.beginRefresh();
    statuses.clear();
    await multi.applyProcessSnapshot(sessions, statuses);
    expect(statuses, isEmpty);
  });

  test('LanesController v1 refresh with 300 directories sends one list/backend and surfaces bridge errors', () async {
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    });
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        laneClientProvider('server').overrideWithValue(multi),
        sseClientFactoryProvider.overrideWithValue(FakeSseClient.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(lanesControllerProvider('server'));
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!container.read(lanesControllerProvider('server')).hasSnapshot &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final snapshot = container.read(lanesControllerProvider('server'));
    expect(snapshot.lanes, hasLength(600));
    expect(snapshot.lanes['claude:account0:session0']!.accountLabel, 'claude1');
    expect(
      snapshot.lanes['claude:account0:session0']!.origin,
      SessionOrigin.terminal,
    );
    expect(
      snapshot.lanes['claude:account0:session0']!.sessionState,
      AgentSessionState.finished,
    );
    expect(lists, {'claude': 1, 'antigravity': 1, 'opencode': 1});
    await container.read(lanesControllerProvider('server').notifier).refresh();
    expect(lists, {'claude': 2, 'antigravity': 2, 'opencode': 2});
    final silent = container
        .read(lanesControllerProvider('server').notifier)
        .refresh(silent: true);
    expect(
      container.read(lanesControllerProvider('server')).isLoading,
      isFalse,
    );
    await silent;
    expect(lists, {'claude': 3, 'antigravity': 3, 'opencode': 3});
    failList = true;
    await container.read(lanesControllerProvider('server').notifier).refresh();
    expect(
      container.read(lanesControllerProvider('server')).error,
      contains('rc-bridge: Không đọc được'),
    );
    expect(
      container.read(lanesControllerProvider('server')).lanes,
      hasLength(600),
    );
  });

  test('active prompt waits for consent, cancellation sends nothing, approval reaches wire', () async {
    active = true;
    final sessions = await claude.sessions('');
    final decision = Completer<bool>();
    claude.confirmActiveSend = (_) => decision.future;
    final pending = claude.promptAsync(
      sessions.first.id,
      directory: '/project/0',
      text: 'Hello',
    );
    await Future<void>.delayed(Duration.zero);
    expect(prompts, isEmpty);
    decision.complete(false);
    await expectLater(pending, throwsA(isA<OpencodeHttpException>()));
    expect(prompts, isEmpty);
    claude.confirmActiveSend = (_) async => true;
    await claude.promptAsync(
      sessions.first.id,
      directory: '/project/0',
      text: 'Hello',
    );
    expect(prompts.single['confirmActive'], isTrue);
  });

  test(
    'cursor loads older account-scoped rows without refetching per directory',
    () async {
      paging = true;
      final first = await claude.sessions('');
      expect(first.single.id, 'claude:account0:session0');
      expect(claude.hasMore, isTrue);
      final second = await claude.loadMore();
      expect(second.single.id, 'claude:account1:session1');
      expect(claude.hasMore, isFalse);
      expect(await claude.sessions(''), hasLength(2));
      expect(queries.last['before'], 'page-two');
      expect(lists['claude'], 2);
      claude.beginRefresh(preservePages: true);
      final retained = await claude.sessions('');
      expect(
        retained.map((session) => session.id),
        containsAll([first.single.id, second.single.id]),
      );
      expect(claude.hasMore, isFalse);
      expect(lists['claude'], 3);
      claude.beginRefresh();
      expect(await claude.sessions(''), hasLength(1));
      expect(claude.hasMore, isTrue);
      final created = await claude.createForAccount(
        '/project/0',
        account: 'account1',
      );
      expect((created as AccountSession).source.account, 'account1');
    },
  );

  test('last account persists separately and login command quotes its config directory', () async {
    final store = FakeSecureStore();
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    await container.read(recentClaudeAccountProvider.future);
    await container
        .read(recentClaudeAccountProvider.notifier)
        .remember('server', 'account1');
    container.dispose();
    final restored = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(restored.dispose);
    expect(
      (await restored.read(recentClaudeAccountProvider.future))['server'],
      'account1',
    );
    final service = CliLoginService(
      FakeSshConnection(),
      configDir: '/home/fixture/account with spaces',
    );
    final command = service.command(
      AgentBackendId.claude,
      'login',
      '/bin/claude',
    );
    expect(command, contains('--auth-config-dir'));
    expect(command, contains('account with spaces'));
  });

  test('silent refresh retains ordinary and archived pages with independent cursors', () async {
    paging = true;
    archivePaging = true;
    final client = BridgeSessionClient(
      wire,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({
        'id': 'claude',
        'installed': true,
        'capabilities': {'sessions': true, 'archive': true},
      }),
    );
    expect(await client.sessions(''), hasLength(2));
    expect(lists['claude'], 2);
    expect((await client.loadMore()).single.archivedAt, isNull);
    expect(queries.last['before'], 'page-two');
    client.beginRefresh(preservePages: true);
    expect(await client.sessions(''), hasLength(3));
    expect(lists['claude'], 5);
    expect(client.hasMore, isTrue);
    final archived = (await client.loadMore()).single;
    expect(queries.last['archived'], '1');
    expect(queries.last['before'], 'archived-two');
    expect(archived.archivedAt, isNotNull);
    expect((archived as AccountSession).source.archived, isTrue);
    expect(client.hasMore, isFalse);
    client.beginRefresh(preservePages: true);
    final retained = await client.sessions('');
    expect(retained, hasLength(4));
    expect(retained.where((row) => row.archivedAt != null), hasLength(2));
    expect(client.hasMore, isFalse);
    client.beginRefresh();
    expect(await client.sessions(''), hasLength(2));
    expect(client.hasMore, isTrue);
  });

  test('concurrent load-more shares one request and stale pages cannot replace a refreshed snapshot', () async {
    paging = true;
    await claude.sessions('');
    pageGate = Completer<void>();
    pageStarted = Completer<void>();
    final first = claude.loadMore();
    final duplicate = claude.loadMore();
    await pageStarted!.future;
    expect(lists['claude'], 2);
    claude.beginRefresh();
    final fresh = await claude.sessions('');
    pageGate!.complete();
    expect(await first, isEmpty);
    expect(await duplicate, isEmpty);
    expect(
      (await claude.sessions('')).map((row) => row.id),
      fresh.map((row) => row.id),
    );
    expect(claude.hasMore, isTrue);
    expect(lists['claude'], 3);
  });

  test('server rejects newly active session before send; confirmed retry preserves prompt ID', () async {
    final session = (await claude.sessions('')).first;
    becameActive = true;
    var confirmations = 0;
    claude.confirmActiveSend = (_) async {
      confirmations++;
      expect(prompts, hasLength(1));
      return true;
    };
    await claude.promptAsync(
      session.id,
      directory: session.directory,
      text: 'Hello',
    );
    expect(confirmations, 1);
    expect(prompts, hasLength(2));
    expect(prompts.last['id'], prompts.first['id']);
    expect(prompts.last['confirmActive'], isTrue);
  });

  test(
    'an authenticated alias enables Claude only on its own server',
    () async {
      final manager = FakeConnectionManager({
        for (final id in ['one', 'two'])
          id: const ServerConnection(
            status: ConnectionStatus.ready,
            enabledBackends: {AgentBackendId.claude},
          ),
      });
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          for (final id in ['one', 'two']) ...[
            controllableBackendsProvider(id)
                .overrideWithValue({AgentBackendId.claude}),
            claudeAccountInfoProvider(id).overrideWith(
              (ref) async => [
                BridgeAccount.fromJson({
                  'id': '$id-default',
                  'label': '.claude',
                  'configDir': '/$id/.claude',
                  'loggedIn': false,
                }),
                if (id == 'one')
                  BridgeAccount.fromJson({
                    'id': 'one-alias',
                    'label': 'claude3',
                    'configDir': '/one/.claude-acc3',
                    'loggedIn': true,
                  }),
              ],
            ),
          ],
        ],
      );
      addTearDown(container.dispose);
      for (final id in ['one', 'two']) {
        await container
            .read(serverRepositoryProvider.notifier)
            .save(
              testServer(id: id).withBackends({AgentBackendId.claude}),
              secret: testPasswordSecret,
            );
        await container.read(claudeAccountInfoProvider(id).future);
      }
      expect(
        container.read(sessionReadyBackendsProvider('one')),
        contains(AgentBackendId.claude),
      );
      expect(container.read(sessionReadyBackendsProvider('two')), isEmpty);
    },
  );

  testWidgets(
    'terminal confirmation requires explicit Vẫn gửi and supports cancellation',
    (tester) async {
      bool? result;
      await tester.pumpWidget(
        CupertinoApp(
          home: Builder(
            builder: (context) => CupertinoButton(
              child: const Text('Gửi'),
              onPressed: () async {
                result = await confirmTerminalSessionSend(context);
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('Gửi'));
      await tester.pumpAndSettle();
      expect(result, isNull);
      expect(
        find.text('Session đang chạy ở terminal — vẫn gửi?'),
        findsOneWidget,
      );
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
      expect(result, isFalse);
      await tester.tap(find.text('Gửi'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Vẫn gửi'));
      await tester.pumpAndSettle();
      expect(result, isTrue);
    },
  );
}
