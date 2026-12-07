import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_diagnostics.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../core/connection/connection_manager_test.dart' show FakeTunnel;
import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

class _NativeClient extends FakeChatClient {
  int healthChecks = 0;
  @override
  Future<OpencodeHealth> health() async {
    healthChecks++;
    return const OpencodeHealth(healthy: true, version: '1.19.6');
  }
}

void main() {
  test('bridge outage preserves native snapshot, SSE and chat; records sync step times', () async {
    final logs = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final info = {
      'version': '1.0.0',
      'pid': 1,
      'backends': [
        {'id': 'claude', 'installed': true, 'loggedIn': true},
      ],
    };
    server.listen((request) async {
      final healthy = request.uri.path == '/info';
      if (healthy) await Future<void>.delayed(const Duration(milliseconds: 15));
      request.response.statusCode = healthy ? 200 : 500;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(
          healthy
              ? info
              : {
                  'error': {
                    'code': 'backend_failed',
                    'message': 'CLI unavailable',
                  },
                },
        ),
      );
      await request.response.close();
    });
    final bridge = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'fixture',
      retryDelay: (_) => const Duration(hours: 1),
      diagnostics: logs.add,
    );
    final backend = BridgeSessionClient(
      bridge,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson(
        (info['backends'] as List).single as Map<String, dynamic>,
      ),
    );
    final native = _NativeClient()
      ..history = [textMessage('msg_live', 'native')]
      ..statuses = {
        chatKey.sessionId: const OpencodeSessionStatus(type: 'busy'),
      };
    final multi = MultiAgentClient(
      opencode: native,
      backends: {AgentBackendId.claude: backend},
      bridge: bridge,
    );
    final ssh = FakeSshConnection();
    final connector = FakeSshConnector(ssh);
    final streams = <FakeSseClient>[];
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionDiagnosticsProvider.overrideWithValue(logs.add),
        sshConnectorProvider.overrideWithValue(connector),
        openOpencodeProvider.overrideWithValue(
          (ssh, {onStage, options}) async => OpencodeConnection(
            tunnel: FakeTunnel(),
            client: native,
            version: '1.19.6',
          ),
        ),
        laneClientProvider('server').overrideWithValue(multi),
        bridgeTransportProvider('server').overrideWith((ref) async {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return RcBridgeConnection(bridge, FakeTunnel(), await bridge.info());
        }),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final sse = FakeSseClient(uri);
          streams.add(sse);
          return sse;
        }),
      ],
    );
    final manager = container.read(connectionManagerProvider.notifier);
    addTearDown(() async {
      await manager.disconnect('server');
      container.dispose();
      await bridge.close();
      await server.close(force: true);
    });
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(id: 'server', hostKeyFingerprint: testFingerprint),
          secret: testPasswordSecret,
        );
    await manager.connect('server');
    container.read(lanesControllerProvider('server'));
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while ((!container.read(lanesControllerProvider('server')).hasSnapshot ||
            !logs.any((line) => line.contains('step=bridge.check'))) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
      container.read(lanesControllerProvider('server')).lanes,
      contains(chatKey.sessionId),
    );
    expect(
      container.read(lanesControllerProvider('server')).error,
      contains('rc-bridge'),
    );
    container.listen(chatControllerProvider(chatKey), (_, _) {});
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    final before = container.read(chatControllerProvider(chatKey));
    expect(before.messages.single.text, 'native');
    final historyReads = native.historyDirectories.length;
    for (var i = 0; i < 5; i++) {
      await expectLater(
        bridge.permissions(),
        throwsA(isA<RcBridgeException>()),
      );
    }
    await manager.checkHealth('server', backend: 'rc-bridge');
    expect(
      native.healthChecks,
      0,
      reason: 'Probe the bridge whose SSE failed.',
    );
    expect(connector.calls, 1);
    expect(ssh.closed, isFalse);
    expect(streams.single.closed, isFalse);
    final chat = container.read(chatControllerProvider(chatKey));
    expect(chat.connected, isTrue);
    expect(chat.loading, isFalse);
    expect(chat.error, isNull);
    expect(native.historyDirectories.length, historyReads);
    streams.single.emit(
      chatEvent('message.part.delta', {
        'messageID': 'msg_live',
        'partID': 'prt_msg_live',
        'field': 'text',
        'delta': ' SSE',
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      container.read(chatControllerProvider(chatKey)).messages.single.text,
      'native SSE',
    );
    for (final step in ['ssh', 'bridge.check', 'bridge.info', 'sessions']) {
      final timing = logs.firstWhere((line) => line.startsWith('step=$step '));
      expect(timing, contains('result=ok elapsedMs='));
      // ignore: avoid_print
      print('fake sync $timing');
    }
  });
}
