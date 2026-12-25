// Simulator fixture: flutter run -t test/features/lanes/ios_lanes_preview.dart.
// GET http://127.0.0.1:18910/{chat,actions,new-session} to select a shot.
import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show MaterialApp, PopupMenuButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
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
  await container
      .read(serverRepositoryProvider.notifier)
      .save(mac, secret: testPasswordSecret);
  await container
      .read(serverRepositoryProvider.notifier)
      .save(vps, secret: testPasswordSecret);

  final navigator = GlobalKey<NavigatorState>();
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: IosTheme.material(Brightness.light),
        navigatorKey: navigator,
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
              currentIndex: 1,
            ),
          ],
        ),
      ),
    ),
  );

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 18910);
  unawaited(() async {
    await for (final request in server) {
      final segments = request.uri.pathSegments;
      final mode = segments.isEmpty ? 'chat' : segments.last;
      final state = navigator.currentState;
      if (mode == 'chat') {
        state?.popUntil((route) => route.isFirst);
      } else if (mode == 'actions') {
        _triggerLongPress(const ValueKey('session-row-mac/running'));
      } else if (mode == 'new-session') {
        _triggerNewSession();
      }
      request.response.write(mode);
      await request.response.close();
    }
  }());
}

void _triggerLongPress(Key key) {
  final root = WidgetsBinding.instance.rootElement;
  if (root == null) return;
  Element? target;
  void visit(Element element) {
    if (element.widget.key == key) target = element;
    element.visitChildren(visit);
  }

  root.visitChildren(visit);
  target?.visitAncestorElements((element) {
    final widget = element.widget;
    if (widget is GestureDetector && widget.onLongPress != null) {
      widget.onLongPress!();
      return false;
    }
    return true;
  });
}

void _triggerNewSession() {
  final root = WidgetsBinding.instance.rootElement;
  if (root == null) return;
  void visit(Element element) {
    final widget = element.widget;
    if (widget.key == const ValueKey('session-options') &&
        widget is PopupMenuButton<String>) {
      widget.onSelected?.call('new');
    }
    element.visitChildren(visit);
  }

  root.visitChildren(visit);
}
