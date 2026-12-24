// Simulator-only fixture. Run with flutter run -t test/ui/ios_preview.dart.
// Connect is shown first; Settings opens after 45 seconds for the second shot.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/local_notifier.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/settings/app_settings.dart';
import 'package:remote_cli/main.dart';
import 'package:remote_cli/router.dart';

import '../support/fake_connection_manager.dart';
import '../support/fake_lanes.dart';
import '../support/fake_secure_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final store = FakeSecureStore();
  store.values['settings.v1'] = const AppSettings(
    autoConnectOnLaunch: false,
    notificationPermissionRequested: true,
  ).encode();
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(store),
      notificationGatewayProvider.overrideWithValue(_PreviewNotifications()),
      connectionManagerProvider.overrideWith(
        () => FakeConnectionManager({
          'mac': const ServerConnection(
            status: ConnectionStatus.ready,
            version: '1.19.6',
          ),
          'vps': ServerConnection(
            status: ConnectionStatus.reconnecting,
            reconnectAttempt: 2,
            nextRetryAt: DateTime.now().add(const Duration(seconds: 60)),
          ),
        }),
      ),
      lanesControllerProvider('mac').overrideWith(
        () => FakeLanesController(
          'mac',
          LaneState(
            lanes: {
              for (final id in ['auth', 'api'])
                id: Lane(
                  id: id,
                  title: 'Kiểm tra $id',
                  directory: '/project',
                  projectId: 'p',
                  updatedAt: DateTime.now(),
                  pendingQuestion: 1,
                ),
            },
          ),
        ),
      ),
      lanesControllerProvider('vps')
          .overrideWith(() => FakeLanesController('vps', LaneState())),
    ],
  );
  final profiles = <ServerProfile>[];
  for (final entry in [
    (id: 'mac', name: 'Mac mini (máy này)', user: 'dev', host: '127.0.0.1'),
    (id: 'vps', name: 'vps-prod', user: 'deploy', host: '10.0.0.10'),
    (id: 'staging', name: 'staging', user: 'deploy', host: '10.0.0.12'),
  ]) {
    profiles.add(
      ServerProfile(
        id: entry.id,
        name: entry.name,
        host: entry.host,
        username: entry.user,
        authType: ServerAuthType.privateKey,
        createdAt: DateTime.utc(2026, 12, 4),
      ),
    );
  }
  store.values[ServerRepository.profilesKey] = jsonEncode(
    profiles.map((profile) => profile.toJson()).toList(),
  );
  await container
      .read(handoffRepositoryProvider.notifier)
      .limit('xingchi', 100);
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const RemoteCliApp(),
    ),
  );
  Timer(
    const Duration(seconds: 45),
    () => container.read(routerProvider).push('/settings'),
  );
}

class _PreviewNotifications implements NotificationGateway {
  @override
  bool get supported => false;
  @override
  Future<NotificationPayload?> initialize({
    required void Function(NotificationPayload) onOpen,
    required void Function(PendingNotificationAction) onAction,
  }) async => null;
  @override
  Future<NotificationPermissionState> checkPermissionState() async =>
      NotificationPermissionState.unsupported;
  @override
  Future<void> openNotificationSettings() async {}
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<void> show(NotificationIntent intent) async {}
  @override
  Future<void> cancelAction(PendingNotificationAction action) async {}
  @override
  Future<void> actionFailed(PendingNotificationAction action) async {}
}
