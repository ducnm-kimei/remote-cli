import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/background/background_keeper.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/local_notifier.dart';
import 'package:remote_cli/core/notify/notification_coordinator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/pending_action_queue.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/router.dart';

import '../../support/fake_bridge.dart';
import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import 'notification_coordinator_test.dart' show TestGateway, TestKeeper;

class _Tunnel implements PortForwarder {
  @override
  int get localPort => 1;
  @override
  Future<int> start(int remotePort) async => localPort;
  @override
  Future<void> close() async {}
}

Future<void> _until(FutureOr<bool> Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!await done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for bridge notification.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  const ready = ServerConnection(
    status: ConnectionStatus.ready,
    enabledBackends: {AgentBackendId.opencode, AgentBackendId.claude},
  );
  const target = NotificationPayload(
    serverId: 'server',
    sessionId: 'claude:${FakeBridge.sessionId}',
    backend: AgentBackendId.claude,
  );
  late FakeBridge fake;
  late FakeChatClient opencode;
  late FakeConnectionManager manager;
  late FakeSecureStore store;
  late TestGateway gateway;
  late ProviderContainer container;
  late NotificationCoordinator coordinator;
  late Completer<RcBridgeConnection> bootstrap;

  setUp(() async {
    fake = FakeBridge();
    await fake.start();
    bootstrap = Completer<RcBridgeConnection>();
    opencode = FakeChatClient();
    manager = FakeConnectionManager()
      ..clients['server'] = opencode
      ..sshConnections['server'] = FakeSshConnection();
    store = FakeSecureStore();
    gateway = TestGateway();
    container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        secureStoreProvider.overrideWithValue(store),
        notificationSettleDelayProvider.overrideWithValue(Duration.zero),
        notificationGatewayProvider.overrideWithValue(gateway),
        backgroundKeeperProvider.overrideWithValue(TestKeeper()),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
        openBridgeProvider.overrideWithValue((_, _) => bootstrap.future),
      ],
    );
    coordinator = container.read(notificationCoordinatorProvider);
  });
  tearDown(() async {
    container.dispose();
    await fake.close();
  });

  void finishBootstrap() => bootstrap.complete(
    RcBridgeConnection(fake.client, _Tunnel(), BridgeInfo.fromJson(fake.info)),
  );

  test('bridge discovery after snapshot keeps 100 old lanes silent; fresh lane notifies once', () async {
    await coordinator.start();
    coordinator.setForeground(false);
    manager.emit('server', ready);
    finishBootstrap();
    await fake.connected.future.timeout(const Duration(seconds: 5));
    await _until(
      () => container.read(lanesControllerProvider('server')).hasSnapshot,
    );
    final initialCount = container
        .read(lanesControllerProvider('server'))
        .lanes
        .length;
    final now = DateTime.now().toUtc();
    for (var i = 0; i < 100; i++) {
      await fake.emit('session.created', {
        ...fake.session,
        'id': 'old-$i',
        'createdAt': now.subtract(Duration(days: i + 2)).toIso8601String(),
        'createdAtTrusted': true,
        'status': i.isEven ? 'idle' : 'error',
        'archived': true,
        if (i.isOdd) 'error': {'message': 'Historical error'},
      }, sessionId: 'old-$i');
    }
    await _until(
      () =>
          container.read(lanesControllerProvider('server')).lanes.length ==
          initialCount + 100,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(gateway.shown, isEmpty);

    final fresh = {
      ...fake.session,
      'id': 'fresh',
      'createdAt': now.toIso8601String(),
      'createdAtTrusted': true,
    };
    await fake.emit('session.created', fresh, sessionId: 'fresh');
    await fake.emit('session.created', fresh, sessionId: 'fresh');
    await _until(() => gateway.shown.isNotEmpty);
    await fake.emit('session.created', {
      ...fresh,
      'id': 'untrusted',
      'createdAtTrusted': false,
    }, sessionId: 'untrusted');
    await _until(
      () => container
          .read(lanesControllerProvider('server'))
          .lanes
          .containsKey('claude:untrusted'),
    );
    expect(gateway.shown, hasLength(1));
    expect(gateway.shown.single.kind, NotificationKind.created);
    expect(gateway.shown.single.body, startsWith('Lane mới:'));
    expect(
      container
          .read(lanesControllerProvider('server'))
          .lanes['claude:fresh']!
          .createdAt!
          .millisecondsSinceEpoch,
      now.millisecondsSinceEpoch,
    );
  });

  test('cold launch scopes bridge route and drains saved permission after bootstrap', () async {
    // Older payloads may carry a local session ID plus the explicit backend.
    gateway.launch = const NotificationPayload(
      serverId: 'server',
      sessionId: FakeBridge.sessionId,
      backend: AgentBackendId.claude,
    );
    final pending = PendingNotificationAction(
      target: gateway.launch!,
      kind: NotificationKind.permission,
      requestId: 'claude:permission-1',
      directory: FakeBridge.directory,
      value: 'once',
    );
    final queue = PendingActionQueue(store);
    await queue.enqueue(pending);
    await coordinator.start();
    expect(manager.connectCalls, contains('server'));
    expect(
      container
          .read(routerProvider)
          .routeInformationProvider
          .value
          .uri
          .pathSegments
          .last,
      target.sessionId,
    );
    manager.emit('server', ready);
    container.read(bridgeBackendsProvider('server'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fake.decisions, isEmpty);
    expect(opencode.replies, isEmpty);
    expect(await queue.read(), hasLength(1));
    finishBootstrap();
    // The permission event may dismiss the alert before the reply returns.
    await _until(
      () async => gateway.cancelled.isNotEmpty && (await queue.read()).isEmpty,
    );
    expect(fake.decisions, ['once']);
    expect(fake.requests, contains('POST /permissions/permission-1/reply'));
    expect(opencode.replies, isEmpty);
    expect(await queue.read(), isEmpty);
    gateway.action(pending);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fake.decisions, ['once']);
  });

  test('bridge notification actions approve/reject, open its lane and preview its own history', () async {
    await coordinator.start();
    coordinator.setForeground(false);
    manager.emit('server', ready);
    finishBootstrap();
    await fake.connected.future.timeout(const Duration(seconds: 5));
    await _until(
      () => container.read(lanesControllerProvider('server')).hasSnapshot,
    );
    // Native lanes have their own bounded response-history lookup at bootstrap.
    final nativeHistoryReads = List.of(opencode.historyDirectories);
    List<String> cancelledRequestIds() {
      final ids = <String>[];
      for (final cancelled in gateway.cancelled) {
        if (!ids.contains(cancelled.requestId)) ids.add(cancelled.requestId);
      }
      return ids;
    }

    for (final (index, reply) in ['once', 'always', 'reject'].indexed) {
      await fake.emit('permission.requested', {
        'id': 'permission-$index',
        'backend': 'claude',
        'sessionId': FakeBridge.sessionId,
        'tool': 'Read',
        'input': {'file_path': '${FakeBridge.directory}/sample.txt'},
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      });
      await _until(
        () =>
            gateway.shown
                .where((intent) => intent.kind == NotificationKind.permission)
                .length ==
            index + 1,
      );
      final intent = gateway.shown.last;
      expect(intent.target.backend, AgentBackendId.claude);
      final action = intent.actions
          .singleWhere((action) => action.response.value == reply)
          .response;
      gateway.action(action);
      // The action dispatcher and the bridge's permission.resolved both clear
      // the same request, so match removed request IDs in answer order instead
      // of counting cancellation calls.
      final answered = [
        for (var i = 0; i <= index; i++) 'claude:permission-$i',
      ];
      await _until(() => cancelledRequestIds().length == answered.length);
      expect(cancelledRequestIds(), answered);
      gateway.action(action);
    }
    expect(fake.decisions, ['once', 'always', 'reject']);
    expect(opencode.replies, isEmpty);
    gateway.open(gateway.shown.last.target);
    expect(
      container
          .read(routerProvider)
          .routeInformationProvider
          .value
          .uri
          .pathSegments
          .last,
      target.sessionId,
    );
    expect(manager.connectCalls, isEmpty);

    fake.history = [
      {
        'id': 'answer',
        'role': 'assistant',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'parts': [
          {'id': 'text', 'type': 'text', 'text': 'Kết quả từ Claude'},
        ],
      },
    ];
    await fake.emit('session.status', {'status': 'busy'});
    await _until(
      () =>
          container
              .read(lanesControllerProvider('server'))
              .lanes[target.sessionId]!
              .busySince !=
          null,
    );
    await fake.emit('session.status', {'status': 'idle'});
    await _until(
      () => gateway.shown.any((intent) => intent.kind == NotificationKind.idle),
    );
    expect(gateway.shown.last.body, 'Kết quả từ Claude');
    expect(opencode.historyDirectories, nativeHistoryReads);
    await fake.emit('session.status', {'status': 'idle'});
    await fake.emit('session.error', {
      'code': 'runner_error',
      'message': 'CLI gặp lỗi',
    }, eventId: 'error-once');
    await fake.emit('session.error', {
      'code': 'runner_error',
      'message': 'CLI gặp lỗi',
    }, eventId: 'error-once');
    await _until(
      () =>
          gateway.shown.any((intent) => intent.kind == NotificationKind.error),
    );
    expect(
      gateway.shown.where((intent) => intent.kind == NotificationKind.idle),
      hasLength(1),
    );
    expect(
      gateway.shown.where((intent) => intent.kind == NotificationKind.error),
      hasLength(1),
    );
  });
}
