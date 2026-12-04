import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/todo.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/router.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';

void main() {
  late ProviderContainer container;
  late FakeChatClient mac;
  late FakeChatClient vps;

  Future<void> show(
    WidgetTester tester, {
    String location = '/chat',
    bool emptyMacSessions = false,
    bool singleWaitingMac = false,
  }) async {
    mac = FakeChatClient()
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
    vps = FakeChatClient()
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
    final manager =
        FakeConnectionManager({
            a.id: const ServerConnection(status: ConnectionStatus.ready),
            b.id: const ServerConnection(status: ConnectionStatus.ready),
          })
          ..clients[a.id] = mac
          ..clients[b.id] = vps;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(a, secret: testPasswordSecret);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(b, secret: testPasswordSecret);
    await pumpTestApp(tester, container, location: location);
  }

  Future<void> openActions(WidgetTester tester, String id) async {
    final row = find.byKey(ValueKey('session-row-$id'));
    await tester.ensureVisible(row);
    await tester.longPress(row);
    await tester.pumpAndSettle();
    expect(find.byType(CupertinoActionSheet), findsOneWidget);
  }

  testWidgets('running lane restores real todo activity from snapshot', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac');
    mac.todoLists['running'] = const [
      OpencodeTodo(content: 'Viết model', status: TodoStatus.completed),
      OpencodeTodo(content: 'Viết test', status: TodoStatus.inProgress),
    ];
    await container.read(lanesControllerProvider('mac').notifier).refresh();
    await tester.pumpAndSettle();
    expect(find.text('2/2 · Viết test'), findsOneWidget);
  });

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

  testWidgets('empty server creates a blank default session and focuses chat', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac', emptyMacSessions: true);
    await tester.pumpAndSettle();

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
      '/servers/mac/lanes/ses_created',
    );
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('chat-input')))
          .focusNode!
          .hasFocus,
      isTrue,
    );
  });

  testWidgets('one session waiting for the user opens directly', (
    tester,
  ) async {
    await show(tester, location: '/chat?serverId=mac', singleWaitingMac: true);
    await tester.pumpAndSettle();

    expect(find.byType(ChatScreen), findsOneWidget);
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/servers/mac/lanes/question',
    );
    expect(mac.creations, isEmpty);
  });

  testWidgets(
    'rename and archive use PATCH; unsupported archive is hidden locally',
    (tester) async {
      await show(tester, location: '/chat?serverId=mac');
      await openActions(tester, 'mac/question');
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
      await openActions(tester, 'mac/question');
      await tester.tap(find.text('Lưu trữ'));
      await tester.pumpAndSettle();
      expect(mac.updates, hasLength(1));
      expect(
        container.read(sessionPreferencesProvider).requireValue.flags((
          serverId: 'mac',
          sessionId: 'question',
        )).archived,
        isTrue,
      );
      expect(find.text('Tên mới'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('archived-sessions')));
      await tester.pumpAndSettle();
      expect(find.text('Tên mới'), findsOneWidget);
    },
  );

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
      expect(mac.updates.single.archivedAt, isNotNull);

      await tester.tap(find.byKey(const ValueKey('edit-sessions')));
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
        isNotNull,
      );
      expect(
        container.read(visibleLanesProvider('mac')).lanes['idle']!.archivedAt,
        isNotNull,
      );
    },
  );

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
      await tester.tap(find.byKey(const ValueKey('new-session')));
      await tester.pumpAndSettle();
      expect(find.text('Session mới'), findsOneWidget);
      await tester.tap(find.text('vps-prod').last);
      await tester.pumpAndSettle();
      expect(find.text('/srv/api'), findsOneWidget);
      await tester.tap(find.text('Model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('gpt-6.1-sol').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Agent'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('plan'));
      await tester.pumpAndSettle();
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
      expect(find.text('Default title'), findsOneWidget);
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/servers/vps/lanes/ses_created',
      );
    },
  );
}
