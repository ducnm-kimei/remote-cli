import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_ssh.dart';
import 'bootstrap_test.dart' show FakeBridgeForwarder, MemorySecrets;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('bootstrap HTTP and account provider tolerate pending auth and another unavailable backend', () async {
    final metadata = {
      'version': '1.3.0',
      'pid': 42,
      'scriptSha256': 'a' * 64,
      'session': 'fixture',
      'keychain': true,
      'backends': [
        {
          'id': 'claude',
          'installed': true,
          'capabilities': {'sessions': true},
        },
        {
          'id': 'antigravity',
          'installed': true,
          'authState': 'unknown',
          'authReason': 'probe_failed',
          'capabilities': {},
        },
      ],
    };
    final rows = [
      {
        'id': 'a',
        'label': 'Cá nhân',
        'configDir': '/fixture/a',
        'loggedIn': true,
      },
      {
        'id': 'b',
        'label': 'Công việc',
        'configDir': '/fixture/b',
        'loggedIn': null,
        'authState': 'unknown',
        'authReason': 'checking',
      },
    ];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final store = MemorySecrets();
    final requests = <Uri>[];
    server.listen((request) async {
      requests.add(request.uri);
      expect(
        request.headers.value(HttpHeaders.authorizationHeader),
        'Basic ${base64Encode(utf8.encode('rc:${store.values.values.single}'))}',
      );
      Object result;
      if (request.uri.path == '/info') {
        expect(request.uri.queryParameters['auth'], 'false');
        result = metadata;
      } else {
        expect(request.uri.path, '/accounts');
        expect(request.uri.queryParameters['refresh'], '1');
        expect(request.uri.queryParameters['includeHidden'], '1');
        result = rows;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(result));
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final executor = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('Python 3.12.1');
      }
      if (command == RcBridgeBootstrap.uploadCommand) {
        return execOutput('unchanged ${'a' * 64}');
      }
      if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
        return execOutput('');
      }
      expect(command, RcBridgeBootstrap.healthCommand);
      expect(command, contains('/info?auth=false'));
      return execOutput('${jsonEncode(metadata)}\n200');
    });
    final manager = FakeConnectionManager({
      's': const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.claude, AgentBackendId.antigravity},
      ),
    })..sshConnections['s'] = FakeSshConnection();
    final tunnel = FakeBridgeForwarder(server.port);
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        openBridgeProvider.overrideWithValue(
          (_, _) => RcBridgeBootstrap(
            executor,
            secureStore: store,
            serverId: 's',
            loadScript: () async => '# fixture',
          ).connect(forwarder: tunnel),
        ),
      ],
    );
    addTearDown(container.dispose);
    final accounts = await container
        .read(claudeAccountInfoProvider('s').future)
        .timeout(const Duration(seconds: 2));
    expect(accounts.map((a) => a.id), ['a', 'b']);
    expect(accounts[1].loggedIn, isNull);
    expect(accounts[1].authReason, 'checking');
    final connection = await container.read(
      bridgeTransportProvider('s').future,
    );
    expect(connection!.info.backends[1].authReason, 'probe_failed');
    await connection.client.probeHealth();
    expect(requests.map((r) => r.path), ['/info', '/accounts', '/info']);
    expect(
      executor.commands,
      isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
    );
    expect(manager.disconnectCalls, isEmpty);
    expect(tunnel.closed, isFalse);
  });
}
