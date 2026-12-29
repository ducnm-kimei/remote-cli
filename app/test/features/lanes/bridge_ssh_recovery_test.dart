import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/backend_lanes.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../core/connection/connection_manager_test.dart' show FakeTunnel;
import '../../support/fake_bridge.dart';
import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

const _server = 'server';
const _lane = 'claude:${FakeBridge.sessionId}';
const _transportError = BridgeOpenException(BridgeOpenStage.tunnel, 'tunnel');

class _RepairManager extends FakeConnectionManager {
  _RepairManager(super.initial);
  final repairs = <String>[];
  @override
  void repairHttpPath(String serverId) => repairs.add(serverId);
}

class _BridgeClient extends RcBridgeClient {
  _BridgeClient()
    : super(baseUrl: Uri.parse('http://localhost'), password: 'fixture');

  final fixture = FakeBridge();
  late final stream = StreamController<BridgeEvent>.broadcast(
    onListen: () => eventStarts++,
  );
  int eventStarts = 0;
  int listReads = 0;
  Object? listError;
  Completer<void>? listGate;
  bool empty = false;
  Object? transportError;
  int transportProbes = 0;

  @override
  Future<void> checkTransport() async {
    transportProbes++;
    if (transportError case final error?) throw error;
  }

  @override
  Stream<BridgeEvent> get events => stream.stream;

  @override
  Future<BridgeInfo> info({bool checkAuth = false}) async =>
      BridgeInfo.fromJson(fixture.info);

  @override
  Future<List<BridgePermission>> permissions() async => [];

  @override
  Future<BridgeSessionPage> sessionPage({
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
    bool archived = false,
    bool refresh = false,
  }) async {
    listReads++;
    await listGate?.future;
    if (listError case final error?) throw error;
    return BridgeSessionPage([
      if (!empty) BridgeSession.fromJson(fixture.session),
    ], null);
  }

  @override
  Future<void> close() async {
    await stream.close();
    await super.close();
  }
}

Future<void> _until(
  bool Function() condition, {
  String description = 'Recovery',
  String Function()? diagnostics,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('$description did not settle ${diagnostics?.call() ?? ''}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dead bridge HTTP recovers automatically while SSH and native remain alive', () async {
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousHttp);
    final stale = FakeBridge();
    final fresh = FakeBridge();
    await stale.start();
    await fresh.start();
    fresh.history.add({
      'id': 'after-recovery',
      'role': 'assistant',
      'createdAt': '2026-12-05T12:00:00Z',
      'parts': [
        {
          'id': 'after-recovery:text',
          'type': 'text',
          'text': 'Bridge tự phục hồi',
        },
      ],
    });
    final ssh = FakeSshConnection()
      ..execHandler = (command) => execOutput(
        command.contains('command -v claude')
            ? '__RC_BINARY__/usr/local/bin/claude'
            : '2.1.337',
      );
    final connector = FakeSshConnector(ssh);
    final native = FakeChatClient()..history = [textMessage('native', 'Kept')];
    final streams = <FakeSseClient>[];
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        sshConnectorProvider.overrideWithValue(connector),
        openOpencodeProvider.overrideWithValue(
          (_, {onStage, options}) async => OpencodeConnection(
            tunnel: FakeTunnel(),
            client: native,
            version: '1.19.6',
          ),
        ),
        openBridgeProvider.overrideWithValue((_, _) async {
          final bridge = ++opens == 1 ? stale : fresh;
          return RcBridgeConnection(
            bridge.client,
            FakeTunnel(),
            await bridge.client.info(),
          );
        }),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final stream = FakeSseClient(uri);
          streams.add(stream);
          return stream;
        }),
        autoSessionArchiveEnabledProvider.overrideWithValue(false),
      ],
    );
    final manager = container.read(connectionManagerProvider.notifier);
    addTearDown(() async {
      await manager.disconnect(_server);
      container.dispose();
      await stale.close();
      await fresh.close();
    });
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: _server,
            hostKeyFingerprint: testFingerprint,
          ).withBackends({AgentBackendId.claude, AgentBackendId.opencode}),
          secret: testPasswordSecret,
        );
    await manager.connect(_server);
    final connection = manager.sshFor(_server);
    final lanes = container.listen(allBackendLanesProvider(_server), (_, _) {});
    await _until(
      () => lanes.read().lanes.containsKey(_lane),
      description: 'Initial bridge list',
      diagnostics: () =>
          'opens=$opens lanes=${lanes.read().error} transport=${container.read(bridgeTransportProvider(_server)).error}',
    );
    final key = (serverId: _server, sessionId: _lane);
    final chat = container.listen(chatControllerProvider(key), (_, _) {});
    final nativeChat = container.listen(
      chatControllerProvider((serverId: _server, sessionId: chatKey.sessionId)),
      (_, _) {},
    );
    await _until(
      () =>
          chat.read().messages.isNotEmpty &&
          nativeChat.read().messages.isNotEmpty,
      description: 'Initial chat transcripts',
    );
    final oldIds = chat
        .read()
        .messages
        .map((message) => message.info.id)
        .toSet();
    final nativeReads = native.historyDirectories.length;
    await stale.connected.future;
    var lostEvents = 0;
    final onLost = stale.client.onTransportFailure;
    stale.client.onTransportFailure = () {
      lostEvents++;
      onLost?.call();
    };
    // Keep the old SSE socket open: an ordinary chat read must be enough to
    // discover that new HTTP channels no longer work.
    await stale.server.close(force: false);
    await expectLater(
      stale.client.permissions(),
      throwsA(isA<SocketException>()),
    );
    expect(lostEvents, 0);
    // No reload, path replacement, or manual health check is requested here.
    await _until(
      () =>
          opens == 2 &&
          chat.read().messages.any(
            (message) => message.text == 'Bridge tự phục hồi',
          ),
      description: 'Automatic reopen',
      diagnostics: () =>
          'opens=$opens callback=${stale.client.onConnectionFailure != null} requests=${stale.requests} fresh=${fresh.requests} chat=${chat.read().error}',
    );
    expect(chat.read().error, isNull);
    expect(
      chat.read().messages.map((message) => message.info.id),
      containsAll(oldIds),
    );
    expect(lanes.read().lanes, contains(_lane));
    expect(manager.sshFor(_server), same(connection));
    expect(connector.calls, 2);
    expect(ssh.closed, isFalse);
    expect(streams, hasLength(1));
    expect(streams.single.closed, isFalse);
    expect(native.historyDirectories.length, nativeReads);
    expect(fresh.prompts, isEmpty);
  });

  testWidgets(
    'established recovery outlives bootstrap retries and repairs a broken read path',
    (tester) async {
      final old = _BridgeClient()
        ..transportError = const SocketException('fixture');
      final fresh = _BridgeClient();
      final manager = _RepairManager({
        _server: const ServerConnection(status: ConnectionStatus.ready),
      })..sshConnections[_server] = FakeSshConnection();
      var opens = 0;
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          openBridgeProvider.overrideWithValue((_, _) async {
            opens++;
            if (opens > 1 && opens < 5) throw _transportError;
            final client = opens == 1 ? old : fresh;
            return RcBridgeConnection(
              client,
              FakeTunnel(),
              await client.info(),
            );
          }),
        ],
      );
      final view = container.listen(
        bridgeTransportProvider(_server),
        (_, _) {},
      );
      await tester.pump();
      old.onConnectionFailure!();
      await tester.pump(bridgeRecoveryDelay);
      await tester.pump(const Duration(milliseconds: 250));
      expect(opens, 2);
      expect(manager.repairs, [_server]);
      await tester.pump(const Duration(seconds: 5));
      expect(opens, 3);
      await tester.pump(const Duration(seconds: 15));
      expect(opens, 4);
      await tester.pump(const Duration(seconds: 30));
      expect(opens, 5);
      expect(view.read().requireValue?.client, same(fresh));
      expect(manager.disconnectCalls, isEmpty);
      container.dispose();
      await tester.pump(const Duration(minutes: 1));
    },
  );

  for (final error in [
    null,
    const RcBridgeException('unauthorized', 'Fixture', status: 401),
    const SocketException('stale tunnel'),
  ]) {
    testWidgets(
      'live bridge confirms and coalesces recovery: ${error.runtimeType}',
      (tester) async {
        final bridge = _BridgeClient()..transportError = error;
        final fresh = _BridgeClient();
        var opens = 0;
        final manager = FakeConnectionManager({
          _server: const ServerConnection(status: ConnectionStatus.ready),
        })..sshConnections[_server] = FakeSshConnection();
        final container = ProviderContainer(
          overrides: [
            connectionManagerProvider.overrideWith(() => manager),
            openBridgeProvider.overrideWithValue((_, _) async {
              final client = ++opens == 1 ? bridge : fresh;
              return RcBridgeConnection(
                client,
                FakeTunnel(),
                await client.info(),
              );
            }),
          ],
        );
        final view = container.listen(
          bridgeTransportProvider(_server),
          (_, _) {},
        );
        await tester.pump();
        for (var i = 0; i < 5; i++) {
          bridge.onConnectionFailure!();
        }
        await tester.pump(bridgeRecoveryDelay);
        await tester.pump(const Duration(milliseconds: 250));
        expect(opens, error is SocketException ? 2 : 1);
        expect(bridge.transportProbes, error is SocketException ? 2 : 1);
        expect(view.read().hasError, isFalse);
        container.dispose();
        await tester.pump(const Duration(minutes: 1));
      },
    );
  }

  test('old SSH paths coalesce bridge recovery; bulk replacement preserves '
      'clients, SSE and the last session snapshot', () async {
    final urgent = FakeSshConnection()
      ..execHandler = (command) => execOutput(
        command.contains('command -v claude')
            ? '__RC_BINARY__/usr/local/bin/claude'
            : '2.1.337',
      );
    final connector = FakeSshConnector(urgent);
    final native = FakeChatClient();
    final bridge = _BridgeClient();
    final tunnel = FakeTunnel();
    final nativeStreams = <FakeSseClient>[];
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        sshConnectorProvider.overrideWithValue(connector),
        openOpencodeProvider.overrideWithValue(
          (ssh, {onStage, options}) async => OpencodeConnection(
            tunnel: FakeTunnel(),
            client: native,
            version: '1.19.6',
          ),
        ),
        openBridgeProvider.overrideWithValue((ssh, _) async {
          if (++opens == 1) throw _transportError;
          return RcBridgeConnection(bridge, tunnel, await bridge.info());
        }),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final stream = FakeSseClient(uri);
          nativeStreams.add(stream);
          return stream;
        }),
        autoSessionArchiveEnabledProvider.overrideWithValue(false),
      ],
    );
    final manager = container.read(connectionManagerProvider.notifier);
    addTearDown(() async {
      bridge.listGate?.complete();
      await manager.disconnect(_server);
      container.dispose();
    });
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(
            id: _server,
            hostKeyFingerprint: testFingerprint,
          ).withBackends({AgentBackendId.claude, AgentBackendId.opencode}),
          secret: testPasswordSecret,
        );
    await manager.connect(_server);
    final routes = manager.sshFor(_server)! as DualSshConnection;
    await _until(() => routes.bulk.active != null);
    final bulk = routes.bulk.active! as FakeSshConnection;
    final transport = bridgeTransportProvider(_server);
    final lanes = allBackendLanesProvider(_server);
    final view = container.listen(lanes, (_, _) {});
    await _until(
      () =>
          view.read().error?.contains('rc-bridge') == true &&
          nativeStreams.isNotEmpty,
    );
    expect(connector.calls, 2);
    expect(view.read().lanes, isNot(contains(_lane)));

    connector.error = const _Offline();
    routes.urgent.replace('silent_30s');
    routes.bulk.replace('silent_30s');
    urgent.receiveBytes();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    bulk.receiveBytes();
    await _until(() => view.read().lanes.containsKey(_lane));
    expect(opens, 2);
    expect(routes.urgent.active, same(urgent));
    expect(routes.bulk.active, same(bulk));
    expect(view.read().error, isNull);
    expect(nativeStreams.single.closed, isFalse);
    expect(bridge.eventStarts, 1);

    final opened = container.read(transport).requireValue;
    final controller = container.read(
      lanesControllerProvider(_server).notifier,
    );
    bridge.listError = TimeoutException('fixture');
    await controller.refresh();
    expect(view.read().error, contains('rc-bridge'));
    final retained = view.read().lanes[_lane];
    expect(retained, isNotNull);

    final reads = bridge.listReads;
    final gate = bridge.listGate = Completer<void>();
    bridge.listError = null;
    connector.error = null;
    routes.bulk.replace('silent_30s');
    await _until(() => bridge.listReads > reads);
    expect(routes.bulk.active, isNot(same(bulk)));
    expect(view.read().lanes[_lane]?.title, retained?.title);
    expect(view.read().error, contains('rc-bridge'));
    expect(container.read(transport).requireValue, same(opened));
    expect(opens, 2);
    expect(nativeStreams.single.closed, isFalse);
    expect(bridge.eventStarts, 1);
    bridge.listGate = null;
    gate.complete();
    await _until(() => view.read().error == null);
    expect(view.read().lanes, contains(_lane));
  });

  testWidgets('a first list failure is distinct from a confirmed empty list', (
    tester,
  ) async {
    final manager = FakeConnectionManager({
      _server: const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.claude},
      ),
    })..sshConnections[_server] = FakeSshConnection();
    final bridge = _BridgeClient()
      ..empty = true
      ..listError = TimeoutException('fixture');
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue(
          (_, _) async =>
              RcBridgeConnection(bridge, FakeTunnel(), await bridge.info()),
        ),
        autoSessionArchiveEnabledProvider.overrideWithValue(false),
      ],
    );
    final subscription = container.listen(
      lanesControllerProvider(_server),
      (_, _) {},
    );
    await tester.pump();
    // The transport owner serializes initial open with any previous cleanup.
    await tester.pumpAndSettle();
    expect(subscription.read().lanes, isEmpty);
    expect(subscription.read().hasSnapshot, isFalse);
    expect(subscription.read().error, contains('rc-bridge'));

    bridge.listError = null;
    await tester.pump(const Duration(seconds: 5));
    expect(subscription.read().lanes, isEmpty);
    expect(subscription.read().hasSnapshot, isTrue);
    expect(subscription.read().error, isNull);
    expect(bridge.listReads, 2);
    container.dispose();
    await tester.pump();
  });

  testWidgets('tunnel failure keeps retrying while SSH stays ready', (
    tester,
  ) async {
    final manager = FakeConnectionManager({
      _server: const ServerConnection(status: ConnectionStatus.ready),
    })..sshConnections[_server] = FakeSshConnection();
    final bridge = _BridgeClient();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue((_, _) async {
          if (++opens < 6) throw _transportError;
          return RcBridgeConnection(bridge, FakeTunnel(), await bridge.info());
        }),
      ],
    );
    final view = container.listen(bridgeTransportProvider(_server), (_, _) {});
    await tester.pump();
    expect(opens, 1);
    await tester.pump(const Duration(seconds: 5));
    expect(opens, 2);
    await tester.pump(const Duration(seconds: 15));
    expect(opens, 3);
    for (final expected in [4, 5, 6]) {
      await tester.pump(const Duration(seconds: 30));
      expect(opens, expected);
    }
    expect(view.read().requireValue?.client, same(bridge));
    container.dispose();
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('a transport retry signal reopens a failed bridge at once', (
    tester,
  ) async {
    final manager = _RetryManager({
      _server: const ServerConnection(status: ConnectionStatus.ready),
    })..sshConnections[_server] = FakeSshConnection();
    var opens = 0;
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue((_, _) async {
          opens++;
          throw _transportError;
        }),
      ],
    );
    container.listen(bridgeTransportProvider(_server), (_, _) {});
    await tester.pump();
    manager.retries.add(_server);
    await tester.pump();
    await tester.pump(bridgeRecoveryDelay);
    expect(opens, 2);
    container.dispose();
    await tester.pump(const Duration(minutes: 1));
  });

  for (final error in const [
    BridgeOpenException(BridgeOpenStage.register, 'unauthorized'),
    BridgeOpenException(BridgeOpenStage.ssh, 'python_missing'),
  ]) {
    testWidgets('${error.code}: no automatic retry, manual revive reopens', (
      tester,
    ) async {
      final manager = FakeConnectionManager({
        _server: const ServerConnection(status: ConnectionStatus.ready),
      })..sshConnections[_server] = FakeSshConnection();
      var opens = 0;
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => manager),
          openBridgeProvider.overrideWithValue((_, _) async {
            opens++;
            throw error;
          }),
        ],
      );
      final subscription = container.listen(
        bridgeTransportProvider(_server),
        (_, _) {},
      );
      await tester.pump();
      expect(subscription.read().hasError, isTrue);
      await tester.pump(const Duration(minutes: 2));
      expect(opens, 1);
      container.read(reviveBridgeProvider(_server))();
      await tester.pump(const Duration(milliseconds: 1));
      expect(opens, 2);
      container.dispose();
    });
  }
}

class _RetryManager extends FakeConnectionManager {
  _RetryManager(super.initial);
  final retries = StreamController<String>.broadcast();
  @override
  Stream<String> get transportRetries => retries.stream;
}

class _Offline implements Exception {
  const _Offline();
}
