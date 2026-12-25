import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/todo.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/cleanup_screen.dart';
import 'package:remote_cli/features/lanes/session_cli_picker.dart';
import 'package:remote_cli/features/lanes/opencode_idle_archive.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/project_group_preferences.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/router.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';
import 'refresh_bridge_fixture.dart';
import '../handoff/fake_account_handoff.dart';

class _DormantTimer implements Timer {
  bool _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

class _ServerChatClient extends FakeChatClient {
  _ServerChatClient(this.port);
  bool failOptions = false;

  @override
  Future<ChatOptions> chatOptions({required String directory}) async {
    if (failOptions) throw TimeoutException('test');
    return super.chatOptions(directory: directory);
  }

  final int port;

  @override
  Uri get baseUrl => Uri.parse('http://127.0.0.1:$port');
}

class _WorkflowFixtureSession extends OpencodeSession {
  _WorkflowFixtureSession(this.nativeId)
    : super(
        id: 'claude:$nativeId',
        title: 'Workflow $nativeId',
        directory: '/workspace/backend',
        projectId: 'backend',
      );
  final String nativeId;
  @override
  Map<String, dynamic> toJson() => {
    ...super.toJson(),
    'backend': 'claude',
    'origin': 'workflow',
    'state': 'running',
    'bridgeStatus': 'active',
    'liveOnTerminal': false,
    'liveKind': 'headless',
    if (nativeId == 'child') 'parentSessionId': 'claude:parent',
  };
}

void main() {
  late ProviderContainer container;
  late FakeChatClient mac;
  late FakeChatClient vps;
  late FakeConnectionManager manager;
  late Map<String, FakeSseClient> streams;
  late Map<String, RefreshBridgeClient> bridges;
  late DateTime now;

  Future<void> show(
    WidgetTester tester, {
    String location = '/chat',
    bool emptyMacSessions = false,
    bool singleWaitingMac = false,
    bool bridgeScans = false,
    bool codexReady = false,
    Size size = const Size(390, 844),
  }) async {
    now = DateTime.utc(2026, 12, 5, 1);
    mac = _ServerChatClient(11001)
      ..projectList = [
        OpencodeProject(id: 'backend', worktree: '/workspace/backend'),
        OpencodeProject(id: 'web', worktree: '/workspace/web'),
      ]
      ..sessionLists = {
        '/workspace/backend': [
          const OpencodeSession(
            id: 'question',
            projectId: 'backend',
            directory: '/workspace/backend',
            title: 'Cần trả lời',
          ),
          const OpencodeSession(
            id: 'running',
            projectId: 'backend',
            directory: '/workspace/backend',
            title: 'Đang chỉnh middleware',
          ),
        ],
        '/workspace/web': [
          const OpencodeSession(
            id: 'idle',
            projectId: 'web',
            directory: '/workspace/web',
            title: 'Màn hình đăng nhập',
          ),
        ],
      }
      ..questions = [const PendingRequest(id: 'que_1', sessionId: 'question')]
      ..statuses = {'running': const OpencodeSessionStatus(type: 'busy')};
    if (emptyMacSessions) {
      mac.sessionLists = {
        for (final project in mac.projectList) project.worktree: [],
      };
      mac.questions = [];
      mac.statuses = {};
    } else if (singleWaitingMac) {
      mac.sessionLists = {
        '/workspace/backend': [
          const OpencodeSession(
            id: 'question',
            projectId: 'backend',
            directory: '/workspace/backend',
            title: 'Cần trả lời',
          ),
        ],
        '/workspace/web': [],
      };
      mac.questions = [
        const PendingRequest(id: 'que_1', sessionId: 'question'),
      ];
      mac.statuses = {};
    }
    vps = _ServerChatClient(11002)
      ..projectList = [OpencodeProject(id: 'api', worktree: '/srv/api')]
      ..sessionLists = {
        '/srv/api': [
          const OpencodeSession(
            id: 'deploy',
            projectId: 'api',
            directory: '/srv/api',
            title: 'Deploy staging',
          ),
        ],
      };
    final a = testServer(id: 'mac', name: 'Mac mini');
    final b = testServer(id: 'vps', name: 'vps-prod');
    manager =
        FakeConnectionManager({
            a.id: const ServerConnection(status: ConnectionStatus.ready),
            b.id: const ServerConnection(status: ConnectionStatus.ready),
          })
          ..clients[a.id] = mac
          ..clients[b.id] = vps;
    bridges = {};
    if (bridgeScans) {
      for (final entry in {'mac': mac, 'vps': vps}.entries) {
        final bridge = bridges[entry.key] = RefreshBridgeClient();
        addTearDown(bridge.close);
        manager.clients[entry.key] = MultiAgentClient(
          opencode: entry.value,
          backends: {},
          bridge: bridge,
        );
      }
    }
    streams = {};
    container = ProviderContainer(
      overrides: [
        outboxTimerProvider.overrideWithValue((_, _) => _DormantTimer()),
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        if (codexReady)
          sessionReadyBackendsProvider('mac')
              .overrideWithValue({AgentBackendId.codex}),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final id = uri.port == 11001 ? 'mac' : 'vps';
          return streams[id] = FakeSseClient(uri);
        }),
        staleLaneTimerFactoryProvider.overrideWithValue(
          (_, _) => _DormantTimer(),
        ),
        opencodeIdleArchiveTimerProvider.overrideWithValue(
          (_, _) => _DormantTimer(),
        ),
        staleLaneClockProvider.overrideWithValue(() => now),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(a, secret: testPasswordSecret);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(b, secret: testPasswordSecret);
    await pumpTestApp(tester, container, location: location, size: size);
  }

  Future<void> openActions(WidgetTester tester, String id) async {
    final row = find.byKey(ValueKey('session-row-$id'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.longPress(row);
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoActionSheet), findsOneWidget);
  }

  Future<void> revealNewSessionControl(
    WidgetTester tester,
    Finder control,
  ) async {
    await tester.scrollUntilVisible(
      control,
      200,
      scrollable: find
          .descendant(
            of: find.byKey(const ValueKey('new-session-scroll')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(control.hitTestable(), findsOneWidget);
  }

  double contrastRatio(Color foreground, Color background) {
    final foregroundLuminance = foreground.computeLuminance();
    final backgroundLuminance = background.computeLuminance();
    final lighter = foregroundLuminance > backgroundLuminance
        ? foregroundLuminance
        : backgroundLuminance;
    final darker = foregroundLuminance > backgroundLuminance
        ? backgroundLuminance
        : foregroundLuminance;
    return (lighter + .05) / (darker + .05);
  }

  for (final filter in ['', '?serverId=mac']) {
    testWidgets(
      'Chat groups page actions in overflow and keeps pull refresh $filter',
      (tester) async {
        await show(tester, location: '/chat$filter', bridgeScans: true);
        expect(find.byKey(const ValueKey('session-options')), findsOneWidget);
        expect(find.byIcon(Icons.more_vert), findsOneWidget);
        expect(find.byKey(const ValueKey('global-resync')), findsNothing);
        expect(find.byKey(const ValueKey('new-session-primary')), findsNothing);
        expect(find.byKey(const ValueKey('new-session')), findsNothing);
        expect(find.text('Dọn dẹp'), findsNothing);
        expect(find.text('Sửa'), findsNothing);
        await openSessionOptions(tester);
        expect(find.byType(PopupMenuItem<String>), findsNWidgets(3));
        expect(find.text('Dọn dẹp'), findsOneWidget);
        expect(find.text('Sửa'), findsOneWidget);
        expect(find.text('Session mới'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('edit-sessions')));
        await tester.pumpAndSettle();
        await openSessionOptions(tester);
        expect(find.text('Xong'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('edit-sessions')));
        await tester.pumpAndSettle();
        await tester.drag(
          find.byKey(const PageStorageKey('global-lanes-scroll')),
          const Offset(0, 600),
        );
        await tester.pumpAndSettle();
        expect(bridges['mac']!.scans, 1);
        expect(bridges['vps']!.scans, filter.isEmpty ? 1 : 0);
        expect(manager.disconnectCalls, isEmpty);
      },
    );

    testWidgets('Chat cleanup menu preserves server scope $filter', (
      tester,
    ) async {
      await show(tester, location: '/chat$filter', size: const Size(600, 1000));
      await selectSessionOption(tester, 'cleanup-sessions');
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CleanupScreen>(find.byType(CleanupScreen))
            .initialServerId,
        filter.isEmpty ? null : 'mac',
      );
    });

    testWidgets(
      'response order survives status, project and pin changes with server filter $filter',
      (tester) async {
        await show(
          tester,
          location: '/chat$filter',
          emptyMacSessions: true,
          size: const Size(1024, 1500),
        );
        final controller = container.read(
          lanesControllerProvider('mac').notifier,
        );
        OpencodeSession row(String id, String directory, int response) =>
            OpencodeSession.fromJson({
              'id': id,
              'directory': directory,
              'title': id,
              'time': {
                'created': now.millisecondsSinceEpoch,
                'updated': now.millisecondsSinceEpoch,
              },
              'lastAssistantResponseId': '$id-$response',
              'lastAssistantResponseAt': now
                  .add(Duration(seconds: response))
                  .toIso8601String(),
            });
        controller.updateBridgeSession(row('older', '/fixture/a', 1));
        controller.updateBridgeSession(row('newer', '/fixture/b', 2));
        controller.updateBridgeSession(row('same-project', '/fixture/a', 3));
        await tester.pumpAndSettle();
        Finder lane(String id) => find.byKey(ValueKey('session-row-mac/$id'));
        void above(String a, String b) => expect(
          tester.getTopLeft(lane(a)).dy,
          lessThan(tester.getTopLeft(lane(b)).dy),
        );
        above('same-project', 'older');
        above('older', 'newer'); // Project A uses its latest response.
        streams['mac']!.emit(
          OpencodeEvent(
            type: 'permission.asked',
            properties: {'sessionID': 'older', 'id': 'request'},
            receivedAt: now.add(const Duration(hours: 1)),
          ),
        );
        streams['mac']!.emit(
          OpencodeEvent(
            type: 'session.status',
            properties: {
              'sessionID': 'older',
              'status': {'type': 'busy'},
            },
            receivedAt: now.add(const Duration(hours: 1)),
          ),
        );
        await tester.pumpAndSettle();
        above('same-project', 'older');
        above('older', 'newer');
        controller.updateBridgeSession(row('newer', '/fixture/b', 4));
        await tester.pumpAndSettle();
        above('newer', 'same-project');
        await container.read(sessionPreferencesProvider.notifier).setFlags((
          serverId: 'mac',
          sessionId: 'older',
        ), pinned: true);
        await tester.pumpAndSettle();
        above('older', 'newer');
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'sandbox sessions show the repository label and a small worktree badge',
    (tester) async {
      await show(
        tester,
        location: '/chat?serverId=mac',
        emptyMacSessions: true,
      );
      const root = '/workspace/remote-cli';
      const sandbox = '$root/.worktrees/081';
      mac
        ..projectList = [
          OpencodeProject(
            id: 'repo',
            worktree: '$root/.worktrees/001',
            sandboxes: [sandbox],
          ),
        ]
        ..sessionLists = {
          sandbox: const [
            OpencodeSession(
              id: 'task-081',
              projectId: 'repo',
              directory: sandbox,
              title: 'task 081: Workflow',
            ),
          ],
        }
        ..statuses = {'task-081': const OpencodeSessionStatus(type: 'busy')};
      await container.read(lanesControllerProvider('mac').notifier).refresh();
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('session-row-mac/task-081'));
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.textContaining('remote-cli')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: row, matching: find.text('Worktree · 081')),
        findsNothing,
      );
      expect(find.text('001'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final size in [const Size(390, 1000), const Size(1024, 1000)]) {
    testWidgets(
      'project groups merge every CLI and worktree at width ${size.width}',
      (tester) async {
        await show(tester, emptyMacSessions: true, size: size);
        const root = '/workspace/shop';
        const external = '/outside/feature';
        await container
            .read(serverRepositoryProvider.notifier)
            .save(
              testServer(
                id: 'mac',
                name: 'Mac mini',
              ).withBackends(AgentBackendId.values.toSet()),
            );
        mac.projectList = [
          OpencodeProject(
            id: 'repo',
            worktree: '$root/.worktrees/old',
            sandboxes: ['$root/.worktrees/one', external],
          ),
          OpencodeProject(id: 'other', worktree: '/other/shop'),
        ];
        mac.sessionLists = {
          root: const [
            OpencodeSession(
              id: 'root',
              projectId: 'repo',
              directory: root,
              title: 'Root session',
            ),
          ],
          '$root/.worktrees/one': const [
            OpencodeSession(
              id: 'worktree',
              projectId: 'repo',
              directory: '$root/.worktrees/one',
              title: 'Worktree session',
            ),
          ],
          '/other/shop': const [
            OpencodeSession(
              id: 'other',
              projectId: 'other',
              directory: '/other/shop',
              title: 'Other shop',
            ),
          ],
        };
        final controller = container.read(
          lanesControllerProvider('mac').notifier,
        );
        await controller.refresh();
        controller.updateBridgeSession(
          const OpencodeSession(
            id: 'claude:branch',
            backend: AgentBackendId.claude,
            directory: '$root/.claude/worktrees/two',
            title: 'Claude branch',
          ),
        );
        controller.updateBridgeSession(
          const OpencodeSession(
            id: 'antigravity:branch',
            backend: AgentBackendId.antigravity,
            directory: external,
            title: 'Antigravity branch',
          ),
        );
        container
            .read(lanesControllerProvider('vps').notifier)
            .updateBridgeSession(
              const OpencodeSession(
                id: 'same-path',
                directory: root,
                title: 'Remote shop',
              ),
            );
        await tester.pumpAndSettle();
        final id = projectGroupStorageKey((serverId: 'mac', directory: root));
        final group = find.byKey(ValueKey('project-group-active-$id'));
        expect(group, findsOneWidget);
        for (final key in [
          'mac/root',
          'mac/worktree',
          'mac/claude:branch',
          'mac/antigravity:branch',
        ]) {
          expect(
            find.descendant(
              of: group,
              matching: find.byKey(ValueKey('session-row-$key')),
            ),
            findsOneWidget,
          );
        }
        expect(
          find.byKey(
            ValueKey(
              'project-group-active-${projectGroupStorageKey((serverId: 'mac', directory: '/other/shop'))}',
            ),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(
            ValueKey(
              'project-group-active-${projectGroupStorageKey((serverId: 'vps', directory: root))}',
            ),
          ),
          findsOneWidget,
        );
        expect(find.text(root), findsWidgets);
        expect(find.text('/other/shop'), findsOneWidget);

        await container.read(sessionPreferencesProvider.notifier).setFlags((
          serverId: 'mac',
          sessionId: 'claude:branch',
        ), pinned: true);
        final toggle = find.byKey(ValueKey('project-toggle-active-$id'));
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('session-row-mac/worktree')),
          findsNothing,
        );
        final pin = find.byKey(const ValueKey('session-row-mac/claude:branch'));
        expect(pin, findsOneWidget);
        expect(find.descendant(of: group, matching: pin), findsNothing);
        expect(
          tester.getTopLeft(pin).dy,
          lessThan(tester.getTopLeft(group).dy),
        );
        final search = find.byKey(const ValueKey('session-search'));
        await tester.ensureVisible(search);
        await tester.enterText(search, 'Worktree session');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('session-row-mac/worktree')),
          findsOneWidget,
        );
        await tester.enterText(search, '');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('session-row-mac/worktree')),
          findsNothing,
        );
        expect(
          container.read(projectGroupPreferencesProvider).requireValue,
          contains(id),
        );
        expect(
          container
              .read(visibleLanesProvider('mac'))
              .lanes['antigravity:branch']!
              .directory,
          external,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('retry options without creating or losing the project', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    (mac as _ServerChatClient).failOptions = true;
    await selectSessionOption(tester, 'new-session');
    await tester.pumpAndSettle();
    final retry = find.text('Tải lại cấu hình');
    await revealNewSessionControl(tester, retry);
    expect(find.textContaining('hết thời gian chờ'), findsOneWidget);
    expect(mac.creations, isEmpty);
    (mac as _ServerChatClient).failOptions = false;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(retry, findsNothing);
    expect(
      tester
          .widget<CupertinoButton>(find.byKey(const ValueKey('create-session')))
          .onPressed,
      isNotNull,
    );
    expect(mac.creations, isEmpty);
  });

  testWidgets(
    'Codex waits for bridge and reconnects only the selected Mac without losing draft',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac', codexReady: true);
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      final message = find.byKey(const ValueKey('first-session-message'));
      await revealNewSessionControl(tester, message);
      await tester.enterText(message, 'Giữ bản nháp');
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      final reconnect = find.text('Kết nối lại Mac mini');
      await revealNewSessionControl(tester, reconnect);
      expect(find.textContaining('Bridge chưa sẵn sàng'), findsOneWidget);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('create-session')),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(reconnect);
      await tester.pumpAndSettle();
      expect(manager.disconnectCalls, ['mac']);
      expect(manager.connectCalls, ['mac']);
      expect(find.text('Giữ bản nháp'), findsOneWidget);
      expect(mac.creations, isEmpty);
    },
  );

  testWidgets(
    'project header preselects its root instead of the recent project',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      await container
          .read(recentProjectProvider.notifier)
          .remember('mac', '/workspace/backend');
      final id = projectGroupStorageKey((
        serverId: 'mac',
        directory: '/workspace/web',
      ));
      final create = find.byKey(ValueKey('project-create-active-$id'));
      await tester.ensureVisible(create);
      await tester.tap(create);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('create-session')));
      await tester.pumpAndSettle();
      expect(mac.creations.single.directory, '/workspace/web');
    },
  );

  for (final worktree in [
    '.worktrees/new',
    '.claude/worktrees/new',
    'external',
  ]) {
    testWidgets(
      'new session deduplicates projects and normalizes manually entered $worktree',
      (tester) async {
        await show(
          tester,
          location: '/chat?serverId=mac',
          emptyMacSessions: true,
        );
        const root = '/workspace/shop';
        mac.projectList = [
          OpencodeProject(
            id: 'one',
            worktree: '$root/.worktrees/old',
            sandboxes: ['/outside/feature'],
          ),
          OpencodeProject(id: 'two', worktree: '$root/.claude/worktrees/other'),
        ];
        await selectSessionOption(tester, 'new-session');
        await tester.pumpAndSettle();
        expect(find.text(root), findsOneWidget);
        expect(find.text('$root/.worktrees/old'), findsNothing);
        expect(find.text('$root/.claude/worktrees/other'), findsNothing);
        final choose = find.text('Chọn thư mục khác…');
        await tester.ensureVisible(choose);
        await tester.tap(choose);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('project-directory')),
          worktree == 'external' ? '/outside/feature' : '$root/$worktree',
        );
        await tester.tap(find.text('Chọn'));
        await tester.pumpAndSettle();
        final notice = find.byKey(const ValueKey('project-directory-notice'));
        expect(notice, findsOneWidget);
        expect(
          find.descendant(
            of: notice,
            matching: find.textContaining('thư mục dự án gốc: $root'),
          ),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('create-session')));
        await tester.pumpAndSettle();
        expect(mac.creations.single.directory, root);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'opening, prompting and archiving a grouped worktree retains its cwd',
    (tester) async {
      await show(
        tester,
        location: '/chat?serverId=mac',
        emptyMacSessions: true,
      );
      const root = '/workspace/shop';
      const worktree = '$root/.claude/worktrees/task';
      mac.projectList = [
        OpencodeProject(id: 'repo', worktree: root, sandboxes: [worktree]),
      ];
      mac.sessionLists = {
        worktree: const [
          OpencodeSession(
            id: 'branch',
            projectId: 'repo',
            directory: worktree,
            title: 'Branch chat',
          ),
        ],
      };
      await container.read(lanesControllerProvider('mac').notifier).refresh();
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('session-row-mac/branch'));
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(mac.historyDirectories.last, worktree);
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Continue here',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      expect(mac.prompts.single['directory'], worktree);
      final controller = container.read(
        lanesControllerProvider('mac').notifier,
      );
      await controller.archiveLane(
        container.read(visibleLanesProvider('mac')).lanes['branch']!,
      );
      expect(mac.updates.single.directory, worktree);
      expect(
        container.read(visibleLanesProvider('mac')).lanes['branch']!.directory,
        worktree,
      );
    },
  );

  testWidgets(
    'Chat pulls show one loader, keep rows and recover after slow or failed scans',
    (tester) async {
      await show(tester, bridgeScans: true);
      final before = mac.snapshots;
      final beforeVps = vps.snapshots;
      final scroll = find.byKey(const PageStorageKey('global-lanes-scroll'));
      final loaders = find.byWidgetPredicate(
        (widget) =>
            widget is ProgressIndicator || widget is CupertinoActivityIndicator,
      );
      Future<void> pull() async {
        await tester.drag(scroll, const Offset(0, 600));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      mac.sessionLists['/workspace/web']!.add(
        const OpencodeSession(
          id: 'external',
          projectId: 'web',
          directory: '/workspace/web',
          title: 'Phiên mới ở terminal',
        ),
      );
      await tester.pump(const Duration(seconds: 15));
      await tester.pump();
      expect(mac.snapshots, before);
      await pull();
      await tester.pumpAndSettle();
      expect(bridges.values.map((bridge) => bridge.scans), [1, 1]);
      expect(
        find.byKey(const ValueKey('session-row-mac/external')),
        findsOneWidget,
      );
      final macScan = Completer<void>();
      final vpsScan = Completer<void>();
      bridges['mac']!.nextScan = macScan;
      bridges['vps']!.nextScan = vpsScan;
      final pending = Completer<List<OpencodeProject>>();
      mac.nextProjects = pending;
      await pull();
      expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      expect(loaders, findsOneWidget);
      expect(find.text('Đang quét…'), findsNothing);
      expect(
        find.byKey(const ValueKey('session-row-mac/external')),
        findsOneWidget,
      );
      await pull();
      await tester
          .widget<RefreshIndicator>(
            find.byKey(const ValueKey('refresh-sessions')),
          )
          .onRefresh();
      await tester.pump(const Duration(seconds: 45));
      expect(bridges.values.map((bridge) => bridge.scans), [2, 2]);
      expect(mac.snapshots, before + 1);
      vpsScan.complete();
      await tester.pump();
      expect(loaders, findsOneWidget);
      macScan.complete();
      await tester.pump();
      expect(mac.snapshots, before + 2);
      expect(vps.snapshots, beforeVps + 2);
      expect(container.read(lanesControllerProvider('mac')).isLoading, isTrue);
      expect(loaders, findsOneWidget);
      expect(
        find.byKey(const ValueKey('session-row-mac/external')),
        findsOneWidget,
      );
      pending.complete(mac.projectList);
      await tester.pumpAndSettle();
      expect(loaders, findsNothing);
      final failed = Completer<void>();
      bridges['mac']!.nextScan = failed;
      await pull();
      expect(loaders, findsOneWidget);
      failed.completeError(StateError('Fixture scan failed'));
      await tester.pumpAndSettle();
      expect(loaders, findsNothing);
      expect(manager.disconnectCalls, ['mac']);
      expect(manager.connectCalls, ['mac']);
      expect(
        find.byKey(const ValueKey('session-row-mac/external')),
        findsOneWidget,
      );
      manager.emit(
        'mac',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await tester.pumpAndSettle();
      await pull();
      await tester.pumpAndSettle();
      expect(bridges.values.map((bridge) => bridge.scans), [4, 4]);
      expect(container.read(lanesControllerProvider('mac')).error, isNull);
      expect(loaders, findsNothing);
      container.read(routerProvider).go('/usage');
      await tester.pumpAndSettle();
      final stopped = mac.snapshots;
      await tester.pump(const Duration(seconds: 30));
      expect(mac.snapshots, stopped);
      container.read(routerProvider).go('/chat');
      await tester.pumpAndSettle();
      expect(mac.snapshots, stopped + 1);
    },
  );

  testWidgets('pull scans the selected server and skips unrelated idle', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac', bridgeScans: true);
    final pending = Completer<void>();
    bridges['mac']!.nextScan = pending;
    final scroll = find.byKey(const PageStorageKey('global-lanes-scroll'));
    await tester.drag(scroll, const Offset(0, 600));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(bridges['mac']!.scans, 1);
    expect(bridges['vps']!.scans, 0);
    expect(find.byType(RefreshProgressIndicator), findsOneWidget);
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
    expect(find.text('Cần trả lời'), findsOneWidget);
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.byType(RefreshProgressIndicator), findsNothing);

    manager.emit('vps', const ServerConnection());
    await tester.tap(find.byKey(const ValueKey('filter-all')));
    await tester.pumpAndSettle();
    await tester.drag(scroll, const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(bridges['mac']!.scans, 2);
    expect(bridges['vps']!.scans, 0);
  });

  testWidgets(
    'workflow source, count and parent label survive the session event',
    (tester) async {
      await show(
        tester,
        location: '/chat?serverId=mac',
        emptyMacSessions: true,
      );
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(
              id: 'mac',
              name: 'Mac mini',
            ).withBackends({AgentBackendId.opencode, AgentBackendId.claude}),
          );
      final controller = container.read(
        lanesControllerProvider('mac').notifier,
      );
      for (final id in ['parent', 'child']) {
        controller.updateBridgeSession(_WorkflowFixtureSession(id));
      }
      await tester.pumpAndSettle();
      expect(
        find.text('● Đã kết nối · 2 session · 2 đang chạy · 0 chờ bạn'),
        findsOneWidget,
      );
      expect(find.text('Đang chạy (workflow)'), findsNWidgets(2));
      expect(
        find.byKey(const ValueKey('session-row-mac/claude:parent')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('session-row-mac/claude:child')),
        findsOneWidget,
      );
      expect(find.textContaining('con của'), findsNothing);
      expect(find.textContaining('Workflow'), findsWidgets);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('server filter colors are readable in $brightness mode', (
      tester,
    ) async {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await show(tester, location: '/chat?serverId=mac');

      final selectedFinder = find.byKey(const ValueKey('filter-mac'));
      final selectedButton = tester.widget<CupertinoButton>(selectedFinder);
      final selectedContext = tester.element(selectedFinder);
      final selectedText = tester.widget<Text>(
        find.descendant(of: selectedFinder, matching: find.text('Mac mini')),
      );
      expect(
        selectedButton.color,
        IosColors.resolve(IosColors.accent, selectedContext),
      );
      expect(selectedText.style!.color, CupertinoColors.white);
      expect(
        contrastRatio(selectedText.style!.color!, selectedButton.color!),
        greaterThanOrEqualTo(4.5),
      );

      final unselectedFinder = find.byKey(const ValueKey('filter-vps'));
      final unselectedButton = tester.widget<CupertinoButton>(unselectedFinder);
      final unselectedContext = tester.element(unselectedFinder);
      final unselectedText = tester.widget<Text>(
        find.descendant(of: unselectedFinder, matching: find.text('vps-prod')),
      );
      expect(
        unselectedButton.color,
        IosColors.resolve(CupertinoColors.systemGrey5, unselectedContext),
      );
      expect(
        unselectedText.style!.color,
        IosColors.resolve(IosColors.label, unselectedContext),
      );
    });
  }

  testWidgets('running lane restores real todo activity from snapshot', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    mac.todoLists['running'] = const [
      OpencodeTodo(content: 'Viết model', status: TodoStatus.completed),
      OpencodeTodo(content: 'Viết test', status: TodoStatus.inProgress),
    ];
    final refreshing = container
        .read(lanesControllerProvider('mac').notifier)
        .refresh();
    await tester.pump();
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.text('2/2 · Viết test'), findsOneWidget);
  });

  testWidgets('warning updates by minute in the list and chat title', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    now = now.add(const Duration(minutes: 14));
    streams['mac']!.emit(
      OpencodeEvent(
        type: 'message.part.delta',
        properties: {'sessionID': 'running', 'delta': 'Working'},
        receivedAt: now.subtract(const Duration(minutes: 14)),
      ),
    );
    await tester.pump();
    expect(find.textContaining('Không phản hồi'), findsNothing);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    expect(
      staleLaneLabel(
        container.read(lanesControllerProvider('mac')).lanes['running']!,
        now,
      ),
      'Không phản hồi 15 phút',
    );
    expect(find.text('Không phản hồi 15 phút'), findsOneWidget);
    expect(find.text('Dừng các lane không phản hồi (1)'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('session-row-mac/running')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ChatScreen),
        matching: find.text('Không phản hồi 15 phút'),
      ),
      findsOneWidget,
    );
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    expect(
      find.descendant(
        of: find.byType(ChatScreen),
        matching: find.text('Không phản hồi 16 phút'),
      ),
      findsOneWidget,
    );
    expect(mac.aborts, 0);
  });

  testWidgets(
    'bulk stop confirms once and aborts labelled lanes across servers',
    (tester) async {
      await show(tester);
      now = now.add(const Duration(minutes: 23));
      for (final entry in {'mac': 'running', 'vps': 'deploy'}.entries) {
        streams[entry.key]!.emit(
          OpencodeEvent(
            type: 'session.status',
            properties: {
              'sessionID': entry.value,
              'status': {'type': 'busy'},
            },
            receivedAt: now.subtract(const Duration(minutes: 23)),
          ),
        );
      }
      await tester.pump();
      final stop = find.byKey(const ValueKey('stop-unresponsive-lanes'));
      expect(find.text('Dừng các lane không phản hồi (2)'), findsOneWidget);
      await tester.tap(stop);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoAlertDialog), findsOneWidget);
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
      expect(mac.aborts + vps.aborts, 0);
      await tester.tap(stop);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dừng các lane'));
      await tester.pumpAndSettle();
      expect(mac.aborts, 1);
      expect(vps.aborts, 1);
      expect(mac.deletions, isEmpty);
      expect(vps.deletions, isEmpty);
      expect(mac.updates, isEmpty);
      expect(vps.updates, isEmpty);
      expect(find.text('Đã gửi yêu cầu dừng 2 lane.'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'bulk stop rechecks lanes that resume while confirmation is open',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      now = now.add(const Duration(minutes: 23));
      streams['mac']!.emit(
        OpencodeEvent(
          type: 'message.part.delta',
          properties: {'sessionID': 'running', 'delta': 'Working'},
          receivedAt: now.subtract(const Duration(minutes: 23)),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('stop-unresponsive-lanes')));
      await tester.pumpAndSettle();
      streams['mac']!.emit(
        OpencodeEvent(
          type: 'message.part.delta',
          properties: {'sessionID': 'running', 'delta': 'Resumed'},
          receivedAt: now,
        ),
      );
      await tester.tap(find.text('Dừng các lane'));
      await tester.pumpAndSettle();
      expect(mac.aborts, 0);
      expect(
        find.byKey(const ValueKey('stop-unresponsive-lanes')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'groups sessions by machine, prioritizes questions, filters and searches',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      expect(find.text('Mac mini'), findsWidgets);
      expect(find.text('Cần trả lời'), findsOneWidget);
      expect(find.text('Đang chỉnh middleware'), findsOneWidget);
      expect(find.text('Deploy staging'), findsNothing);
      expect(
        tester
            .getTopLeft(find.byKey(const ValueKey('session-row-mac/question')))
            .dy,
        lessThan(
          tester
              .getTopLeft(find.byKey(const ValueKey('session-row-mac/running')))
              .dy,
        ),
      );

      await tester.tap(find.byKey(const ValueKey('filter-vps')));
      await tester.pumpAndSettle();
      expect(find.text('Deploy staging'), findsOneWidget);
      expect(find.text('Cần trả lời'), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('session-search')),
        'api',
      );
      await tester.pumpAndSettle();
      expect(find.text('Deploy staging'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('session-search')),
        'không có',
      );
      await tester.pumpAndSettle();
      expect(find.text('Không tìm thấy session.'), findsOneWidget);
    },
  );

  testWidgets(
    'empty server waits for explicit Session mới and focuses created chat',
    (tester) async {
      await show(
        tester,
        location: '/chat?serverId=mac',
        emptyMacSessions: true,
      );
      await tester.pumpAndSettle();

      expect(mac.sessionPostRequests, isEmpty);
      expect(find.text('Chưa có session nào'), findsOneWidget);
      expect(find.byType(ChatScreen), findsNothing);
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      await tester.tap(find.text('Tạo'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(mac.sessionPostRequests, [
        (
          method: 'POST',
          path: '/session',
          directory: '/workspace/backend',
          title: null,
        ),
      ]);
      expect(mac.prompts, isEmpty);
      expect(
        container.read(visibleLanesProvider('mac')).lanes,
        contains('ses_created'),
      );
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/chat/session/mac/ses_created',
      );
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .focusNode!
            .hasFocus,
        isTrue,
      );
    },
  );

  testWidgets('a single waiting session stays in the filtered list', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac', singleWaitingMac: true);
    await tester.pumpAndSettle();

    expect(find.byType(ChatScreen), findsNothing);
    expect(find.text('Cần trả lời'), findsOneWidget);
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/chat',
    );
    expect(mac.creations, isEmpty);
  });

  testWidgets(
    'summary counts snapshot and SSE, excluding archived, child and temporary sessions',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      expect(
        find.text('● Đã kết nối · 3 session · 1 đang chạy · 1 chờ bạn'),
        findsOneWidget,
      );
      expect(find.text('Mac mini · 3'), findsOneWidget);
      final stream = streams['mac']!;
      void event(String type, Map<String, dynamic> properties) => stream.emit(
        OpencodeEvent(
          type: type,
          directory: '/workspace/backend',
          properties: properties,
        ),
      );
      event('session.status', {
        'sessionID': 'idle',
        'status': {'type': 'busy'},
      });
      event('permission.asked', {'id': 'per_idle', 'sessionID': 'idle'});
      await tester.pump();
      expect(
        find.text('● Đã kết nối · 3 session · 2 đang chạy · 2 chờ bạn'),
        findsOneWidget,
      );
      for (final info in [
        {'id': 'child', 'parentID': 'question'},
        {
          'id': 'archived',
          'time': {'archived': 10},
        },
        {'id': 'temporary'},
      ]) {
        event('session.created', {
          'info': {
            'directory': '/workspace/backend',
            'projectID': 'backend',
            'title': 'Hidden',
            ...info,
          },
        });
      }
      container
          .read(ephemeralSessionRegistryProvider('mac'))
          .register('temporary');
      await container.read(sessionPreferencesProvider.notifier).setFlags((
        serverId: 'mac',
        sessionId: 'running',
      ), archived: true);
      await tester.pump();
      expect(
        find.text('● Đã kết nối · 2 session · 1 đang chạy · 2 chờ bạn'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('session-search')),
        'không có',
      );
      await tester.pump();
      expect(
        find.text('● Đã kết nối · 2 session · 1 đang chạy · 2 chờ bạn'),
        findsOneWidget,
      );
      manager.emit('mac', const ServerConnection());
      await tester.pump();
      expect(find.text('○ Chưa kết nối — Kết nối'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('session-summary-mac')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('step-connecting')), findsOneWidget);
      expect(manager.connectCalls, ['mac']);
    },
  );

  testWidgets('new session defaults to the most recently used project', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    await container
        .read(recentProjectProvider.notifier)
        .remember('mac', '/workspace/web');
    await selectSessionOption(tester, 'new-session');
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    await tester.tap(find.text('Tạo'));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(mac.creations.single.directory, '/workspace/web');
    expect(mac.prompts, isEmpty);
    expect(find.byType(ChatScreen), findsOneWidget);
  });

  testWidgets(
    'rename and archive use PATCH; unsupported archive is hidden locally',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      await openActions(tester, 'mac/idle');
      await tester.tap(find.text('Đổi tên'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('session-title')),
        '  Tên mới  ',
      );
      await tester.tap(find.text('Lưu'));
      await tester.pumpAndSettle();
      expect(mac.updates.single.title, 'Tên mới');
      expect(find.text('Tên mới'), findsOneWidget);

      mac.archiveSupported = false;
      await openActions(tester, 'mac/idle');
      await tester.tap(find.text('Lưu trữ'));
      await tester.pumpAndSettle();
      expect(mac.updates, hasLength(1));
      expect(
        container.read(sessionPreferencesProvider).requireValue.flags((
          serverId: 'mac',
          sessionId: 'idle',
        )).archived,
        isTrue,
      );
      expect(find.text('Tên mới'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('archived-sessions')));
      await tester.pumpAndSettle();
      expect(find.text('Tên mới'), findsOneWidget);
    },
  );

  testWidgets('global context summary is available only for OpenCode', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    final wire = AccountHandoffWire();
    addTearDown(() async {
      await wire.bus.close();
      await wire.close();
    });
    manager.clients['mac'] = MultiAgentClient(
      opencode: mac,
      bridge: wire,
      backends: accountHandoffClient(
        wire,
        AccountHandoffNativeClient(wire),
      ).backends,
    );
    container.invalidate(laneClientProvider('mac'));
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: 'mac',
            name: 'Mac mini',
          ).withBackends(AgentBackendId.values.toSet()),
        );
    final controller = container.read(lanesControllerProvider('mac').notifier);
    for (final backend in [AgentBackendId.claude, AgentBackendId.antigravity]) {
      final id = 'actions-${backend.name}';
      wire.rows[id] = AccountHandoffWire.sessionRow(id, backend.name);
    }
    await controller.refresh();
    await tester.pumpAndSettle();
    const label = 'Tóm tắt & tiếp tục ở session mới';
    await openActions(tester, 'mac/idle');
    expect(find.text(label), findsOneWidget);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    for (final backend in [AgentBackendId.claude, AgentBackendId.antigravity]) {
      expect(
        capabilitiesFor(
          manager.clients['mac'],
          '${backend.name}:actions-${backend.name}',
        ).handoff,
        isTrue,
      );
      await openActions(tester, 'mac/${backend.name}:actions-${backend.name}');
      expect(find.text(label), findsNothing);
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
    }
    expect(wire.creates, 0);
    expect(wire.promptPosts, 0);
  });

  testWidgets('new session falls back to SSH home when no project exists', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac', emptyMacSessions: true);
    mac.projectList = [];
    manager.sshConnections['mac'] = FakeSshConnection()
      ..execHandler = (command) {
        expect(command, r'printf %s "$HOME"');
        return execOutput('/home/ssh-user');
      };
    await selectSessionOption(tester, 'new-session');
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('/home/ssh-user'), findsOneWidget);
    await tester.tap(find.text('Tạo'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(mac.creations.single.directory, '/home/ssh-user');
    expect(mac.prompts, isEmpty);
    expect(find.byType(ChatScreen), findsOneWidget);
  });

  testWidgets(
    'supported archive uses PATCH and exposes pinned and bulk actions',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      await openActions(tester, 'mac/question');
      await tester.tap(find.text('Ghim lên đầu'));
      await tester.pumpAndSettle();
      expect(
        container.read(sessionPreferencesProvider).requireValue.flags((
          serverId: 'mac',
          sessionId: 'question',
        )).pinned,
        isTrue,
      );
      expect(find.textContaining('Đã ghim'), findsOneWidget);

      await openActions(tester, 'mac/running');
      await tester.tap(find.text('Lưu trữ'));
      await tester.pumpAndSettle();
      expect(mac.updates, isEmpty);
      expect(find.text('Đóng phiên?'), findsOneWidget);
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();

      await selectSessionOption(tester, 'edit-sessions');
      await tester.pumpAndSettle();
      for (final id in ['mac/question', 'mac/idle']) {
        final row = find.byKey(ValueKey('session-row-$id'));
        await tester.ensureVisible(row);
        await tester.tap(row);
        await tester.pumpAndSettle();
      }
      expect(find.text('Lưu trữ (2)'), findsOneWidget);
      await tester.tap(find.text('Lưu trữ (2)'));
      await tester.pumpAndSettle();
      expect(
        container
            .read(visibleLanesProvider('mac'))
            .lanes['question']!
            .archivedAt,
        isNull,
      );
      expect(
        container.read(visibleLanesProvider('mac')).lanes['idle']!.archivedAt,
        isNotNull,
      );
      await tester.tap(find.byTooltip('Đóng thông báo'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('force close reports children that could not be closed', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    final wire = AccountHandoffWire();
    addTearDown(() async {
      await wire.bus.close();
      await wire.close();
    });
    manager.clients['mac'] = accountHandoffClient(
      wire,
      AccountHandoffNativeClient(wire),
    );
    container.invalidate(laneClientProvider('mac'));
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: 'mac',
            name: 'Mac mini',
          ).withBackends(AgentBackendId.values.toSet()),
        );
    wire.rows['stuck'] = {
      ...AccountHandoffWire.sessionRow('stuck', 'claude'),
      'status': 'error',
      'state': 'stopped',
    };
    wire.archiveErrors.add({
      'backend': 'claude',
      'id': 'child',
      'code': 'child_close_failed',
    });
    await container.read(lanesControllerProvider('mac').notifier).refresh();
    await tester.pumpAndSettle();
    await openActions(tester, 'mac/claude:stuck');
    await tester.tap(find.text('Đóng phiên'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Đóng phiên').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('phiên con chưa đóng'), findsOneWidget);
    await tester.tap(find.byTooltip('Đóng thông báo'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'delete asks for confirmation and calls DELETE on the matching server',
    (tester) async {
      await show(tester, location: '/chat?serverId=vps');
      await openActions(tester, 'vps/deploy');
      await tester.tap(find.text('Xoá session'));
      await tester.pumpAndSettle();
      expect(find.text('Xoá session này?'), findsOneWidget);
      await tester.tap(find.text('Xoá session'));
      await tester.pumpAndSettle();
      expect(vps.deletions, [(id: 'deploy', directory: '/srv/api')]);
      expect(mac.deletions, isEmpty);
      expect(find.text('Deploy staging'), findsNothing);
    },
  );

  testWidgets(
    'new session selects machine and project, sends first prompt, then opens chat',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      expect(find.text('Session mới'), findsOneWidget);
      expect(
        tester
            .widget<CupertinoButton>(
              find.byKey(const ValueKey('session-cli-codex')),
            )
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.text('vps-prod').last);
      await tester.pumpAndSettle();
      expect(find.text('/srv/api'), findsOneWidget);
      await revealNewSessionControl(tester, find.text('Model'));
      await tester.tap(find.text('Model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('gpt-6.1-sol').last);
      await tester.pumpAndSettle();
      await revealNewSessionControl(tester, find.text('Agent'));
      await tester.tap(find.text('Agent'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('plan'));
      await tester.pumpAndSettle();
      await revealNewSessionControl(
        tester,
        find.byKey(const ValueKey('first-session-message')),
      );
      await tester.tap(find.byKey(const ValueKey('first-session-message')));
      await tester.enterText(
        find.byKey(const ValueKey('first-session-message')),
        'Sửa lỗi API',
      );
      await tester.tap(find.text('Tạo'));
      await tester.pumpAndSettle();
      expect(vps.creations.single.directory, '/srv/api');
      expect(vps.prompts.single['text'], 'Sửa lỗi API');
      expect(vps.prompts.single['agent'], 'plan');
      expect(vps.prompts.single['model'], chatModel.toJson());
      final createdKey = (serverId: 'vps', sessionId: 'ses_created');
      expect(
        container.read(chatControllerProvider(createdKey)).messages.single.text,
        'Sửa lỗi API',
      );
      expect(
        container
            .read(chatControllerProvider(createdKey))
            .messages
            .single
            .delivery,
        MessageDelivery.accepted,
      );
      await container
          .read(chatControllerProvider(createdKey).notifier)
          .refresh();
      await tester.pumpAndSettle();
      expect(
        container.read(chatControllerProvider(createdKey)).messages.single.text,
        'Sửa lỗi API',
      );
      expect(find.text('Default title'), findsOneWidget);
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/chat/session/vps/ses_created',
      );
    },
  );

  testWidgets(
    'failure of the first prompt retains the created session and its retryable message',
    (tester) async {
      await show(tester, location: '/chat?serverId=vps');
      vps.failPrompt = true;
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      await revealNewSessionControl(
        tester,
        find.byKey(const ValueKey('first-session-message')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('first-session-message')),
        'Câu hỏi cần thử lại',
      );
      await tester.tap(find.text('Tạo'));
      await tester.pumpAndSettle();
      expect(vps.creations, hasLength(1));
      expect(vps.prompts, hasLength(1));
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/chat/session/vps/ses_created',
      );
      final key = (serverId: 'vps', sessionId: 'ses_created');
      final message = container
          .read(chatControllerProvider(key))
          .messages
          .single;
      expect(message.text, 'Câu hỏi cần thử lại');
      expect(message.delivery, MessageDelivery.failed);
      vps.failPrompt = false;
      expect(
        await container
            .read(chatControllerProvider(key).notifier)
            .retry(message.info.id),
        isTrue,
      );
      expect(vps.creations, hasLength(1));
      expect(vps.prompts.map((prompt) => prompt['messageID']), [
        message.info.id,
        message.info.id,
      ]);
    },
  );

  testWidgets(
    'first prompt continues after leaving chat and shows its outbox label',
    (tester) async {
      await show(tester, location: '/chat?serverId=vps');
      vps.promptGate = Completer<void>();
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      await revealNewSessionControl(
        tester,
        find.byKey(const ValueKey('first-session-message')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('first-session-message')),
        'Tiếp tục khi rời chat',
      );
      await tester.tap(find.text('Tạo'));
      await tester.pumpAndSettle();
      expect(find.byType(ChatScreen), findsOneWidget);
      final pending = container
          .read(outboxControllerProvider('vps'))
          .items
          .single;
      expect(pending.status, OutboxStatus.sending);
      expect(vps.prompts.single['messageID'], pending.messageId);
      container.read(routerProvider).go('/chat?serverId=vps');
      await tester.pumpAndSettle();
      expect(find.text('Đang gửi'), findsOneWidget);
      vps.promptGate!.complete();
      await tester.pumpAndSettle();
      expect(
        container.read(outboxControllerProvider('vps')).items.single.status,
        OutboxStatus.accepted,
      );
      expect(vps.prompts, hasLength(1));
    },
  );

  testWidgets(
    'custom model selected for an empty new session is used by its first chat prompt',
    (tester) async {
      await show(tester, location: '/chat?serverId=vps');
      const custom = ChatModel(
        providerId: 'custom-lab',
        modelId: 'family/model',
        name: 'Custom model',
      );
      vps.options = ChatOptions(
        models: [chatModel, custom],
        agents: vps.options.agents,
        defaultModel: chatModel,
        defaultAgent: 'build',
      );
      await selectSessionOption(tester, 'new-session');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Custom model').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tạo'));
      await tester.pumpAndSettle();
      expect(vps.creations.single.directory, '/srv/api');
      expect(vps.prompts, isEmpty);
      expect(
        container
            .read(
              chatPreferencesProvider((
                serverId: 'vps',
                sessionId: 'ses_created',
              )),
            )
            .model!
            .id,
        custom.id,
      );
      await tester.enterText(
        find.byKey(const ValueKey('chat-input')),
        'Câu hỏi đầu',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      expect(vps.prompts.single['model'], custom.toJson());
      expect(vps.prompts.single['sessionID'], 'ses_created');
      expect(vps.prompts.single['directory'], '/srv/api');
      expect(mac.prompts, isEmpty);
    },
  );
}
