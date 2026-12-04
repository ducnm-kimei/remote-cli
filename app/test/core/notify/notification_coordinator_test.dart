import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/background/background_keeper.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/local_notifier.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/core/notify/notification_coordinator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/pending_action_queue.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';
import 'package:remote_cli/router.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class TestGateway implements NotificationGateway {
  @override
  bool get supported => true;
  NotificationPayload? launch;
  final shown = <NotificationIntent>[];
  final cancelled = <PendingNotificationAction>[];
  final failed = <PendingNotificationAction>[];
  int permissionRequests = 0;

  @override
  Future<NotificationPayload?> initialize({
    required void Function(NotificationPayload) onOpen,
    required void Function(PendingNotificationAction) onAction,
  }) async => launch;
  @override
  Future<bool> requestPermission() async {
    permissionRequests++;
    return true;
  }

  @override
  Future<void> show(NotificationIntent intent) async => shown.add(intent);
  @override
  Future<void> cancelAction(PendingNotificationAction action) async =>
      cancelled.add(action);
  @override
  Future<void> actionFailed(PendingNotificationAction action) async =>
      failed.add(action);
}

class TestKeeper extends BackgroundKeeper {
  final updates = <({bool enabled, int servers, bool request})>[];
  @override
  Future<void> update({
    required bool enabled,
    required int readyServers,
    bool requestPermission = false,
  }) async => updates.add((
    enabled: enabled,
    servers: readyServers,
    request: requestPermission,
  ));
  @override
  Future<void> dispose() async {}
}

class TestNotifyClient extends FakeLaneClient {
  TestNotifyClient(int port) : url = Uri.parse('http://127.0.0.1:$port') {
    projectList = [OpencodeProject(id: 'p', worktree: '/project')];
    sessionLists = {
      '/project': const [
        OpencodeSession(
          id: 'lane',
          title: 'Lane',
          projectId: 'p',
          directory: '/project',
        ),
      ],
    };
  }
  final Uri url;
  @override
  Uri get baseUrl => url;
  final replies = <String>[];
  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async => [
    ChatMessage(
      info: MessageInfo(id: 'msg', sessionId: sessionId, role: 'assistant'),
      parts: [
        ChatPart({'type': 'text', 'text': 'Đã làm xong'}),
      ],
    ),
  ];
  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async => replies.add('$requestId:${reply.name}:$directory');
}

Future<void> flush() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late FakeConnectionManager manager;
  late TestGateway gateway;
  late TestKeeper keeper;
  late FakeSecureStore store;
  late Map<int, FakeSseClient> streams;
  late NotificationCoordinator coordinator;

  setUp(() {
    manager = FakeConnectionManager()
      ..clients.addAll({
        'a': TestNotifyClient(11001),
        'b': TestNotifyClient(11002),
      });
    gateway = TestGateway();
    keeper = TestKeeper();
    store = FakeSecureStore();
    streams = {};
    container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        secureStoreProvider.overrideWithValue(store),
        notificationGatewayProvider.overrideWithValue(gateway),
        backgroundKeeperProvider.overrideWithValue(keeper),
        sseClientFactoryProvider.overrideWithValue(
          (uri) => streams[uri.port] = FakeSseClient(uri),
        ),
      ],
    );
    coordinator = container.read(notificationCoordinatorProvider);
    addTearDown(container.dispose);
  });

  void ready(String id) =>
      manager.emit(id, const ServerConnection(status: ConnectionStatus.ready));
  OpencodeEvent permission() => const OpencodeEvent(
    type: 'permission.asked',
    directory: '/project',
    properties: {
      'sessionID': 'lane',
      'id': 'per_1',
      'permission': 'bash',
      'patterns': ['pwd'],
    },
  );

  test('all ready servers start SSE without visiting lanes and notification permission waits for first connection', () async {
    await coordinator.start();
    coordinator.setForeground(true);
    await flush();
    expect(gateway.permissionRequests, 0);
    ready('a');
    ready('b');
    await flush();
    expect(streams.keys.toSet(), {11001, 11002});
    expect(gateway.permissionRequests, 1);
    coordinator.setForeground(false);
    for (final stream in streams.values) {
      stream.emit(permission());
    }
    await flush();
    expect(gateway.shown.map((intent) => intent.serverId).toSet(), {'a', 'b'});
    expect(
      gateway.shown.every(
        (intent) => intent.kind == NotificationKind.permission,
      ),
      isTrue,
    );
    await manager.disconnect('a');
    await manager.disconnect('b');
    await flush();
    expect(keeper.updates.last.servers, 0);
    expect(streams.values.every((stream) => stream.closed), isTrue);
  });

  test('foreground uses banner, suppresses open lane, background idle fetches assistant history', () async {
    await coordinator.start();
    ready('a');
    await flush();
    final stream = streams[11001]!;
    stream.emit(permission());
    await flush();
    expect(
      container.read(notificationBannerProvider)?.title,
      contains('Chạy lệnh'),
    );
    expect(gateway.shown, isEmpty);
    container.read(notificationBannerProvider.notifier).dismiss();
    container.read(routerProvider).go('/servers/a/lanes/lane');
    stream.emit(permission());
    await flush();
    expect(container.read(notificationBannerProvider), isNull);
    coordinator.setForeground(false);
    stream.emit(
      const OpencodeEvent(
        type: 'session.status',
        properties: {
          'sessionID': 'lane',
          'status': {'type': 'busy'},
        },
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'session.idle',
        properties: {'sessionID': 'lane'},
      ),
    );
    await flush();
    expect(gateway.shown.single.kind, NotificationKind.idle);
    expect(gateway.shown.single.body, 'Đã làm xong');
  });

  test('cold launch opens payload route, pending action connects then sends on ready', () async {
    gateway.launch = const NotificationPayload(
      serverId: 'b',
      sessionId: 'lane',
    );
    final pending = PendingNotificationAction(
      target: gateway.launch!,
      kind: NotificationKind.permission,
      requestId: 'p',
      directory: '/project',
      value: 'always',
    );
    await PendingActionQueue(store).enqueue(pending);
    await coordinator.start();
    expect(manager.connectCalls, contains('b'));
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/servers/b/lanes/lane',
    );
    expect((manager.clients['b']! as TestNotifyClient).replies, isEmpty);
    ready('b');
    await flush();
    expect((manager.clients['b']! as TestNotifyClient).replies, [
      'p:always:/project',
    ]);
    expect(await PendingActionQueue(store).read(), isEmpty);
    expect(gateway.cancelled.single.requestId, 'p');
  });

  test('background handoff notifies once, opens its successor and retains permission/idle notifications', () async {
    await coordinator.start();
    ready('a');
    await flush();
    coordinator.setForeground(false);
    final stream = streams[11001]!;
    stream.emit(
      const OpencodeEvent(
        type: 'session.updated',
        directory: '/project',
        properties: {
          'info': {
            'id': 'next',
            'title': 'Lane (tiếp 1)',
            'projectID': 'p',
            'directory': '/project',
          },
        },
      ),
    );
    await flush();
    expect(gateway.shown, isEmpty);
    const link = LaneLink(
      serverId: 'a',
      oldId: 'lane',
      newId: 'next',
      oldTitle: 'Lane',
      newTitle: 'Lane (tiếp 1)',
      directory: '/project',
      messageId: 'handoff',
      summary: 'summary',
      reason: 'budget',
    );
    final lanes = container.read(lanesControllerProvider('a').notifier);
    lanes.handoffCompleted(link);
    lanes.handoffCompleted(link);
    await flush();
    final handoff = gateway.shown.single;
    expect(handoff.kind, NotificationKind.handoff);
    expect(handoff.title, '🔁 Lane: đã tóm tắt và tiếp tục ở lane mới');
    expect(handoff.sessionId, 'next');
    coordinator.openLane(handoff.target);
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/servers/a/lanes/next',
    );

    stream.emit(
      const OpencodeEvent(
        type: 'permission.asked',
        directory: '/project',
        properties: {
          'sessionID': 'next',
          'id': 'per_next',
          'permission': 'bash',
          'patterns': ['dart analyze'],
        },
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'permission.replied',
        properties: {'sessionID': 'next', 'requestID': 'per_next'},
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'session.status',
        properties: {
          'sessionID': 'next',
          'status': {'type': 'busy'},
        },
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'session.idle',
        properties: {'sessionID': 'next'},
      ),
    );
    await flush();
    expect(gateway.shown.map((intent) => intent.kind), [
      NotificationKind.handoff,
      NotificationKind.permission,
      NotificationKind.idle,
    ]);
    expect(gateway.shown.every((intent) => intent.sessionId == 'next'), true);
  });

  test('background isolate port dispatches through the existing connection without navigation', () async {
    await coordinator.start();
    ready('a');
    await flush();
    coordinator.setForeground(false);
    final action = PendingNotificationAction(
      target: const NotificationPayload(serverId: 'a', sessionId: 'lane'),
      kind: NotificationKind.permission,
      requestId: 'p',
      directory: '/project',
      value: 'once',
    );
    IsolateNameServer.lookupPortByName(notificationActionPortName)!
        .send(action.encode());
    await flush();
    expect((manager.clients['a']! as TestNotifyClient).replies, [
      'p:once:/project',
    ]);
    expect(gateway.cancelled.single.requestId, 'p');
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/',
    );
  });

  test('keeper follows setting and all-server ready count; enabling requests permission', () async {
    await coordinator.start();
    ready('a');
    await flush();
    expect(keeper.updates.last.enabled, isFalse);
    await container
        .read(settingsControllerProvider.notifier)
        .setKeepBackground(true);
    await flush();
    expect(keeper.updates.last, (enabled: true, servers: 1, request: true));
    ready('b');
    await flush();
    expect(keeper.updates.last.servers, 2);
    await container
        .read(settingsControllerProvider.notifier)
        .setKeepBackground(false);
    await flush();
    expect(keeper.updates.last.enabled, isFalse);
  });
}
