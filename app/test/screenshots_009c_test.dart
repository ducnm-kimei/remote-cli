import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show MaterialApp;
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import 'support/fake_connection_manager.dart';
import 'support/fake_chat.dart';
import 'support/fake_lanes.dart';
import 'support/fake_secure_store.dart';
import 'support/server_fixtures.dart';

const _output =
    '/Users/nguyenduc/Workspace/remote-cli/.worktrees/009c/.runs/009c/shots';

void main() {
  testWidgets('capture 009c designs', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mac = testServer(id: 'mac', name: 'Mac mini');
    final vps = testServer(id: 'vps', name: 'vps-prod');
    final macClient = FakeChatClient();
    final vpsClient = FakeChatClient()
      ..projectList = [OpencodeProject(id: 'api', worktree: '/srv/api')];
    final manager =
        FakeConnectionManager({
            'mac': const ServerConnection(status: ConnectionStatus.ready),
            'vps': const ServerConnection(status: ConnectionStatus.ready),
          })
          ..clients['mac'] = macClient
          ..clients['vps'] = vpsClient;
    final macLanes = FakeLanesController(
      'mac',
      LaneState(
        projects: [
          OpencodeProject(id: 'backend', worktree: '/workspace/backend'),
          OpencodeProject(id: 'web', worktree: '/workspace/web'),
        ],
        lanes: {
          'question': Lane(
            id: 'question',
            title: 'Thêm rate limit cho /login',
            directory: '/workspace/backend',
            projectId: 'backend',
            updatedAt: DateTime.now().toUtc(),
            pendingQuestion: 1,
          ),
          'permission': Lane(
            id: 'permission',
            title: 'Kiểm tra cấu hình hosts',
            directory: '/workspace/backend',
            projectId: 'backend',
            updatedAt: DateTime.now().toUtc().subtract(
              const Duration(minutes: 1),
            ),
            pendingPermission: 1,
          ),
          'running': Lane(
            id: 'running',
            title: 'Refactor auth middleware',
            directory: '/workspace/backend',
            projectId: 'backend',
            updatedAt: DateTime.now().toUtc().subtract(
              const Duration(minutes: 3),
            ),
            status: LaneStatus.busy,
            activity: '3/7 · Viết test',
          ),
          'continued': Lane(
            id: 'continued',
            title: 'Màn hình chat (tiếp 2)',
            directory: '/workspace/web',
            projectId: 'web',
            updatedAt: DateTime.now().toUtc().subtract(
              const Duration(minutes: 32),
            ),
          ),
        },
      ),
    );
    final vpsLanes = FakeLanesController(
      'vps',
      LaneState(
        projects: [OpencodeProject(id: 'api', worktree: '/srv/api')],
        lanes: {
          'deploy': Lane(
            id: 'deploy',
            title: 'Deploy script cho staging',
            directory: '/srv/api',
            projectId: 'api',
            updatedAt: DateTime.now().toUtc().subtract(const Duration(days: 1)),
          ),
        },
      ),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('mac').overrideWith(() => macLanes),
        lanesControllerProvider('vps').overrideWith(() => vpsLanes),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(mac, secret: testPasswordSecret);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(vps, secret: testPasswordSecret);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: IosTheme.material(Brightness.light),
          builder: (context, child) => RepaintBoundary(
            key: const ValueKey('capture'),
            child: child ?? const SizedBox.shrink(),
          ),
          home: Column(
            children: [
              const Expanded(child: GlobalLanesScreen()),
              CupertinoTabBar(
                items: const [
                  BottomNavigationBarItem(
                    icon: Icon(CupertinoIcons.desktopcomputer),
                    label: 'Connect',
                  ),
                  BottomNavigationBarItem(
                    icon: Icon(CupertinoIcons.chat_bubble),
                    label: 'Chat',
                  ),
                  BottomNavigationBarItem(
                    icon: Icon(CupertinoIcons.chart_bar),
                    label: 'Usage',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await _capture(tester, '02-chat-tab.png');

    await tester.longPress(
      find.byKey(const ValueKey('session-row-mac/running')),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await _capture(tester, '11-session-actions.png');
    await tester.tap(find.text('Huỷ'));
    await tester.pump(const Duration(milliseconds: 500));

    await tester.tap(find.byKey(const ValueKey('new-session')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Session mới'), findsOneWidget);
    await _capture(
      tester,
      '12-new-session.png',
      key: const ValueKey('new-session-capture'),
    );
  });
}

Future<void> _capture(
  WidgetTester tester,
  String name, {
  Key key = const ValueKey('capture'),
}) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$_output/$name').writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}
