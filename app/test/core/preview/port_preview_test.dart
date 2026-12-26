import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/ios_browser.dart';
import 'package:remote_cli/core/connection/connection_forwarder.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/preview/port_parser.dart';
import 'package:remote_cli/core/preview/port_preview_manager.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/preview/ports_screen.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_connection_manager.dart';

class _FakeSsh implements SshConnection {
  _FakeSsh({
    this.execReply = const ExecResult(stdout: '', stderr: '', exitCode: 0),
  });

  ExecResult execReply;
  final forwarded = <(String, int)>[];
  final _closed = Completer<void>();

  @override
  Future<void> get done => _closed.future;

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async => execReply;

  @override
  Future<SshForwardChannel> forwardLocal(
    String remoteHost,
    int remotePort,
  ) async {
    forwarded.add((remoteHost, remotePort));
    throw UnimplementedError();
  }

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) _closed.complete();
  }
}

void main() {
  group('port_parser', () {
    test('parses Linux ss -ltnpH output with IPv4, IPv6, wildcard, spaces, and missing PID', () {
      const fixture = '''
LISTEN 0 511 127.0.0.1:5173 0.0.0.0:* users:(("node",pid=1234,fd=22))
LISTEN 0 128 [::1]:8080 [::]:* users:(("python 3",pid=4567,fd=5))
LISTEN 0 128 *:3000 *:*
LISTEN 0 128 192.168.1.50:9000 0.0.0.0:* users:(("lan-only",pid=999,fd=3))
LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=100,fd=3))
LISTEN 0 512 127.0.0.1:4096 0.0.0.0:* users:(("opencode",pid=200,fd=7))
LISTEN 0 4096 127.0.0.1:45363 0.0.0.0:* users:(("agy",pid=325547,fd=14))
LISTEN 0 511 127.0.0.1:39683 0.0.0.0:* users:(("claude",pid=11053,fd=32))
LISTEN 0 4096 127.0.0.1:5432 0.0.0.0:* users:(("postgres",pid=300,fd=5))
''';
      final parsed = parseSsOutput(fixture);
      expect(parsed.length, 9);
      final filtered = filterListeningPorts(
        parsed,
        excludedPorts: const {22, 4096, 4097},
      );
      expect(filtered.map((p) => p.port).toList(), [3000, 5173, 8080]);
      expect(filtered[0].pid, isNull);
      expect(filtered[1].process, 'node');
      expect(filtered[1].pid, 1234);
      expect(filtered[2].process, 'python 3');
      expect(remoteTargetHostForBind(filtered[2].bindAddress), '::1');
      expect(remoteTargetHostForBind(filtered[1].bindAddress), '127.0.0.1');
    });

    test('parses macOS lsof -nP -iTCP -sTCP:LISTEN -F pcn output', () {
      const fixture = '''
p501
cNext Server
n127.0.0.1:3000
p502
cvite
n[::1]:5173
p503
csshd
n*:22
''';
      final parsed = parseLsofOutput(fixture);
      final filtered = filterListeningPorts(parsed, excludedPorts: const {22});
      expect(filtered.map((p) => p.port).toList(), [3000, 5173]);
      expect(filtered[0].process, 'Next Server');
      expect(filtered[0].pid, 501);
      expect(filtered[1].bindAddress, '::1');
    });

    test('extractLocalhostPortsFromText matches valid localhost URLs and ignores invalid ones', () {
      const text = '''
Local:   http://localhost:5173/
Network: http://192.168.1.2:5173/
IPv6:    http://[::1]:8080/dashboard
Bad1:    http://localhost:abc
Bad2:    http://localhost:99999
Bad3:    http://localhost:0
Also:    https://127.0.0.1:3001?foo=bar
''';
      expect(extractLocalhostPortsFromText(text), equals({5173, 8080, 3001}));
    });

    test('portMatchesProject matches exact or nested project directories', () {
      const port = ListeningPort(
        port: 5173,
        bindAddress: '127.0.0.1',
        cwd: '/home/user/proj/web',
      );
      expect(portMatchesProject(port, '/home/user/proj'), isTrue);
      expect(portMatchesProject(port, '/home/user/proj/web/'), isTrue);
      expect(portMatchesProject(port, '/home/user/other'), isFalse);
      expect(portMatchesProject(port, '/home/user/proj2'), isFalse);
    });

    test(
      'formatPreviewErrorsForAgent includes URL, logs, and caps at 4000 chars',
      () {
        final short = formatPreviewErrorsForAgent(
          url: 'http://127.0.0.1:5173/',
          logs: const ['[error] TypeError: x is undefined'],
        );
        expect(short, contains('http://127.0.0.1:5173/'));
        expect(short, contains('TypeError: x is undefined'));

        final huge = formatPreviewErrorsForAgent(
          url: 'http://127.0.0.1:5173/',
          logs: List.filled(200, 'A' * 50),
        );
        expect(huge.length, lessThanOrEqualTo(4000));
      },
    );

    test('IosBrowser.isSupportedUri allows https and loopback http only', () {
      expect(
        IosBrowser.isSupportedUri(Uri.parse('https://example.com')),
        isTrue,
      );
      expect(
        IosBrowser.isSupportedUri(Uri.parse('http://127.0.0.1:5173')),
        isTrue,
      );
      expect(
        IosBrowser.isSupportedUri(Uri.parse('http://localhost:3000')),
        isTrue,
      );
      expect(
        IosBrowser.isSupportedUri(Uri.parse('http://example.com')),
        isFalse,
      );
    });
  });

  group('PortPreviewManager', () {
    test('binds loopback same-port, falls back if busy, caps at 5, rebuilds on reconnect, and closes on disconnect', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final ssh = _FakeSsh();
      final fakeManager = FakeConnectionManager({
        'srv1': const ServerConnection(status: ConnectionStatus.ready),
      })..sshConnections['srv1'] = ssh;

      final boundAddresses = <InternetAddress>[];
      final busyPorts = <int>{};
      final container = ProviderContainer(
        overrides: [
          connectionManagerProvider.overrideWith(() => fakeManager),
          previewForwarderFactoryProvider.overrideWithValue(
            (conn) => ConnectionForwarder(
              conn,
              bind: (address, port) async {
                boundAddresses.add(address);
                if (port != 0 && busyPorts.contains(port)) {
                  throw const SocketException('Address already in use');
                }
                return ServerSocket.bind(address, port);
              },
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final notifier = container.read(portPreviewProvider('srv1').notifier);

      // Same-port bind on an available high port
      final probeSock = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final freePort = probeSock.port;
      await probeSock.close();

      final t1 = await notifier.openTunnel(freePort);
      expect(t1.localPort, freePort);
      expect(t1.samePort, isTrue);

      // Busy preferred port falls back to random loopback port
      busyPorts.add(45123);
      final t2 = await notifier.openTunnel(45123);
      expect(t2.remotePort, 45123);
      expect(t2.localPort, isNot(45123));
      expect(t2.localPort, greaterThan(0));

      // Open 3 more tunnels to reach limit of 5
      busyPorts.addAll({45124, 45125, 45126});
      await notifier.openTunnel(45124);
      await notifier.openTunnel(45125);
      await notifier.openTunnel(45126);
      expect(container.read(portPreviewProvider('srv1')).tunnels.length, 5);

      // 6th tunnel is rejected with clear message
      await expectLater(
        () => notifier.openTunnel(45127),
        throwsA(isA<StateError>()),
      );

      // All bound sockets used loopbackIPv4 only (never 0.0.0.0)
      expect(
        boundAddresses.every((addr) => addr == InternetAddress.loopbackIPv4),
        isTrue,
      );

      // Reconnecting marks tunnels disconnected; ready rebuilds & bumps reloadToken
      final oldToken = container
          .read(portPreviewProvider('srv1'))
          .tunnels[freePort]!
          .reloadToken;
      fakeManager.emit(
        'srv1',
        const ServerConnection(status: ConnectionStatus.reconnecting),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        container.read(portPreviewProvider('srv1')).tunnels[freePort]?.status,
        PreviewTunnelStatus.disconnected,
      );

      fakeManager.emit(
        'srv1',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final rebuilt = container
          .read(portPreviewProvider('srv1'))
          .tunnels[freePort];
      expect(rebuilt?.status, PreviewTunnelStatus.active);
      expect(rebuilt?.localPort, freePort);
      expect(rebuilt!.reloadToken, greaterThan(oldToken));

      // Manual disconnect closes all tunnels
      fakeManager.emit(
        'srv1',
        const ServerConnection(status: ConnectionStatus.idle),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(portPreviewProvider('srv1')).tunnels, isEmpty);
    });
  });

  group('PortsScreen widget', () {
    testWidgets('shows discovered ports and manual port field', (tester) async {
      final ssh = _FakeSsh(
        execReply: const ExecResult(
          stdout: '__SS__\nLISTEN 0 511 127.0.0.1:5173 0.0.0.0:* users:(("vite",pid=101,fd=9))\n',
          stderr: '',
          exitCode: 0,
        ),
      );
      final fakeManager = FakeConnectionManager({
        'srv1': const ServerConnection(status: ConnectionStatus.ready),
      })..sshConnections['srv1'] = ssh;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionManagerProvider.overrideWith(() => fakeManager),
            serverRepositoryProvider.overrideWith(
              () => _FakeServerRepository([
                ServerProfile(
                  id: 'srv1',
                  name: 'ThanhGarden',
                  host: '127.0.0.1',
                  username: 'thanh',
                  authType: ServerAuthType.privateKey,
                  createdAt: DateTime(2026),
                ),
              ]),
            ),
          ],
          child: const MaterialApp(home: PortsScreen(serverId: 'srv1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Cổng · ThanhGarden'), findsOneWidget);
      expect(find.byKey(const ValueKey('manual-port-input')), findsOneWidget);
      expect(find.text(':5173'), findsOneWidget);
    });

    test('parseDockerPsOutput discovers Compose working dir and merges over docker-proxy', () {
      const dockerOut =
          'web-app\t0.0.0.0:3000->3000/tcp, [::]:3000->3000/tcp, 53/udp\t/home/thanh/my-web\n'
          'api-only\t127.0.0.1:8080->80/tcp, 8000/tcp\t\n';
      final dockerPorts = parseDockerPsOutput(dockerOut);
      final ssPorts = parseSsOutput(
        'LISTEN 0 128 0.0.0.0:3000 0.0.0.0:* users:(("docker-proxy",pid=999,fd=4))\n'
        'LISTEN 0 128 127.0.0.1:8080 0.0.0.0:*\n',
      );
      final merged = filterListeningPorts([...ssPorts, ...dockerPorts]);

      expect(merged.map((p) => p.port).toList(), [3000, 8080]);
      expect(merged[0].process, 'docker:web-app');
      expect(merged[0].cwd, '/home/thanh/my-web');
      expect(portMatchesProject(merged[0], '/home/thanh/my-web'), isTrue);
      expect(merged[1].process, 'docker:api-only');
      expect(
        extractLocalhostPortsFromText('0.0.0.0:3000->3000/tcp'),
        contains(3000),
      );
    });
  });
}

class _FakeServerRepository extends ServerRepository {
  _FakeServerRepository(this._profiles);
  final List<ServerProfile> _profiles;

  @override
  Future<List<ServerProfile>> build() async => _profiles;
}
