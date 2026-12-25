import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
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

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Recovery did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  for (final (error, expectedOpens) in [
    (_transportError, 3),
    (const BridgeOpenException(BridgeOpenStage.register, 'unauthorized'), 1),
    (const BridgeOpenException(BridgeOpenStage.ssh, 'python_missing'), 1),
  ]) {
    testWidgets('${error.code}: bounded retry while SSH stays ready', (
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
      expect(opens, 1);
      await tester.pump(const Duration(seconds: 5));
      expect(opens, expectedOpens == 3 ? 2 : 1);
      await tester.pump(const Duration(seconds: 15));
      expect(opens, expectedOpens);
      await tester.pump(const Duration(minutes: 2));
      expect(opens, expectedOpens);
      expect(subscription.read().hasError, isTrue);
      container.dispose();
    });
  }
}

class _Offline implements Exception {
  const _Offline();
}
