import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';
import '../../support/tunnel_fixture.dart';

class RecoveryConnector implements SshConnector {
  RecoveryConnector(this.fixture);
  final TunnelFixture fixture;
  int restarts = 0;
  int calls = 0;
  bool recoverAfterRestart = true;
  bool remoteTimeout = false;
  bool occupied = false;
  int failChannelsAfterRestart = 0;

  @override
  Future<SshConnection> connect({
    required ServerProfile profile,
    required ServerSecret secret,
    required HostKeyVerifier onVerifyHostKey,
    required ConnectionCancellation cancellation,
  }) async {
    calls++;
    cancellation.check();
    return FakeSshConnection()
      ..forward = (host, port) {
        if (restarts > 0 && failChannelsAfterRestart > 0) {
          failChannelsAfterRestart--;
          return Future.error(const SocketException('Transport interrupted'));
        }
        return fixture.forward(host, port);
      }
      ..execHandler = (command) {
        if (command == OpencodeBootstrap.restartCommand) {
          expect(
            fixture.openChannels,
            0,
            reason: 'Close old health/tunnel before restarting.',
          );
          restarts++;
          if (occupied) {
            return execOutput(
              'PID=42 command=python --port 4096',
              exitCode: 73,
              stderr: 'Không dừng tiến trình lạ. token=redact-this-token',
            );
          }
          if (recoverAfterRestart) fixture.healthResponds = true;
          return execOutput('PID=42 command=/bin/opencode serve --port 4096');
        }
        if (command == OpencodeBootstrap.loginLookup) {
          return execOutput('/bin/opencode');
        }
        if (command == OpencodeBootstrap.healthCommand) {
          return remoteTimeout && restarts == 0
              ? execOutput(
                  '',
                  exitCode: 28,
                  stderr: 'Operation timed out after 2000 milliseconds',
                )
              : execOutput('{"healthy":true,"version":"1.19.6"}\n200');
        }
        return execOutput('');
      };
  }
}

OpencodeConnectionOptions fastOptions(OpencodeConnectionOptions source) =>
    OpencodeConnectionOptions(
      cancellation: source.cancellation,
      recovery: source.recovery,
      forceRestart: source.forceRestart,
      onRestart: source.onRestart,
      healthTimeout: const Duration(milliseconds: 80),
      recoveryTimeout: const Duration(milliseconds: 120),
      pollInterval: const Duration(milliseconds: 5),
    );

void main() {
  late TunnelFixture fixture;
  late RecoveryConnector connector;
  late ProviderContainer container;
  late ConnectionManager manager;
  const id = 'server';
  ServerConnection state() => container.read(connectionManagerProvider)[id]!;

  setUp(() async {
    fixture = TunnelFixture();
    await fixture.start();
    connector = RecoveryConnector(fixture);
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        sshConnectorProvider.overrideWithValue(connector),
        reconnectDelayProvider.overrideWithValue(
          (_) => const Duration(hours: 1),
        ),
        openOpencodeProvider.overrideWithValue(
          (ssh, {onStage, options}) => OpencodeConnection.open(
            ssh,
            onStage: onStage,
            options: fastOptions(options!),
          ),
        ),
        reopenOpencodeProvider.overrideWithValue(
          (ssh, {knownBinary, onStage, options}) => OpencodeConnection.reopen(
            ssh,
            knownBinary: knownBinary,
            onStage: onStage,
            options: fastOptions(options!),
          ),
        ),
      ],
    );
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(id: id, hostKeyFingerprint: testFingerprint),
          secret: testPasswordSecret,
        );
    manager = container.read(connectionManagerProvider.notifier);
  });
  tearDown(() async {
    await manager.disconnect(id);
    container.dispose();
    await fixture.close();
  });

  test(
    'tunnel health timeout restarts once, replaces tunnel and reaches ready',
    () async {
      final statuses = <OpencodeRestartStatus>[];
      final subscription = container.listen(connectionManagerProvider, (
        _,
        next,
      ) {
        if (next[id] != null) statuses.add(next[id]!.restartStatus);
      });
      await manager.connect(id);
      expect(state().status, ConnectionStatus.ready);
      expect(connector.restarts, 1);
      expect(
        statuses,
        containsAllInOrder([
          OpencodeRestartStatus.running,
          OpencodeRestartStatus.succeeded,
        ]),
      );
      expect(fixture.maxHealth, 1);
      expect(fixture.maxChannels, 1);
      subscription.close();
    },
  );

  test(
    'a remote curl timeout uses the same restart budget as tunnel health',
    () async {
      connector.remoteTimeout = true;
      await manager.connect(id);
      expect(state().status, ConnectionStatus.ready);
      expect(connector.restarts, 1);
    },
  );

  test(
    'second timeout is terminal with diagnostics; manual restart can recover',
    () async {
      connector.recoverAfterRestart = false;
      await manager.connect(id);
      expect(state().status, ConnectionStatus.failed);
      expect(state().failedAt, ConnectionStatus.openingTunnel);
      expect(state().restartStatus, OpencodeRestartStatus.failed);
      expect(state().error!.code, ConnectionErrorCode.opencodeUnresponsive);
      expect(state().error!.message, 'opencode trên server không phản hồi');
      expect(state().error!.detail, contains('120ms'));
      expect(state().error!.detail, contains('PID=42'));
      expect(connector.restarts, 1);
      manager.retryNow(id);
      expect(connector.restarts, 1);
      connector.recoverAfterRestart = true;
      await manager.restartOpencode(id);
      expect(connector.restarts, 2);
      expect(state().status, ConnectionStatus.ready);
      expect(fixture.maxChannels, 1);
    },
  );

  test(
    'a foreign listener is never restarted and reports masked stderr',
    () async {
      connector.occupied = true;
      await manager.connect(id);
      expect(state().status, ConnectionStatus.failed);
      expect(state().error!.code, ConnectionErrorCode.opencodePortOccupied);
      expect(state().error!.detail, contains('PID=42'));
      expect(state().error!.detail, contains('python --port 4096'));
      expect(state().error!.detail, contains('stderr:'));
      expect(state().error!.detail, isNot(contains('redact-this-token')));
      expect(fixture.healthResponds, isFalse);
    },
  );

  test(
    'SSH replacement does not restart an unresponsive HTTP backend',
    () async {
      fixture.healthResponds = true;
      await manager.connect(id);
      fixture.healthResponds = false;
      connector.recoverAfterRestart = false;
      final routes = manager.sshFor(id)! as DualSshConnection;
      final client = manager.clientFor(id);
      (routes.urgent.active! as FakeSshConnection).ended.complete();
      await fixture.waitFor(() => routes.urgent.revision == 1);
      expect(connector.restarts, 0);
      for (var i = 0; i < 5; i++) {
        manager.retryNow(id);
        manager.networkChanged([ConnectivityResult.wifi]);
        await manager.checkAllHealth();
      }
      expect(state().status, ConnectionStatus.ready);
      expect(manager.clientFor(id), same(client));
      expect(connector.restarts, 0);
    },
  );

  test('one timed-out health probe keeps a ready connection alive', () async {
    fixture.healthResponds = true;
    await manager.connect(id);
    expect(state().status, ConnectionStatus.ready);
    await fixture.waitFor(
      () => (manager.sshFor(id)! as DualSshConnection).bulk.active != null,
    );
    final calls = connector.calls;
    fixture.failHealthTimes = 1;
    await manager.checkHealth(id);
    expect(state().status, ConnectionStatus.ready);
    expect(state().reconnectAttempt, 0);
    expect(connector.calls, calls);
    expect(connector.restarts, 0);
  });

  test(
    'six SSH replacements retain URLs and close abandoned SSE channels',
    () async {
      fixture.healthResponds = true;
      fixture.sseResponds = true;
      await manager.connect(id);
      for (var i = 0; i < 6; i++) {
        final sse = SseClient(
          baseUrl: manager.clientFor(id)!.baseUrl,
          reconnectAutomatically: false,
        );
        final connected = Completer<void>();
        final subscription = sse.events.listen((event) {
          if (event.type == 'server.connected' && !connected.isCompleted) {
            connected.complete();
          }
        });
        await connected.future.timeout(const Duration(seconds: 1));
        fixture.healthResponds = false;
        final routes = manager.sshFor(id)! as DualSshConnection;
        final revision = routes.urgent.revision;
        (routes.urgent.active! as FakeSshConnection).ended.complete();
        await fixture.waitFor(() => routes.urgent.revision > revision);
        expect(state().status, ConnectionStatus.ready);
        fixture.healthResponds = true;
        manager.retryNow(id);
        await fixture.waitFor(() => state().status == ConnectionStatus.ready);
        await sse.close();
        await subscription.cancel();
      }
      expect(fixture.maxHealth, 1);
      expect(fixture.maxSse, 1);
      expect(fixture.maxChannels, lessThanOrEqualTo(2));
      expect(connector.restarts, 0);
      await manager.disconnect(id);
      await fixture.waitFor(
        () => fixture.openChannels == 0 && fixture.sockets.isEmpty,
      );
    },
  );

  test(
    'transport recovery preserves backend restart budget and client identity',
    () async {
      fixture.healthResponds = true;
      await manager.connect(id);
      fixture.healthResponds = false;
      connector.recoverAfterRestart = false;
      final client = manager.clientFor(id);
      final routes = manager.sshFor(id)! as DualSshConnection;
      (routes.urgent.active! as FakeSshConnection).ended.complete();
      await fixture.waitFor(() => routes.urgent.revision == 1);
      expect(state().status, ConnectionStatus.ready);
      expect(manager.clientFor(id), same(client));
      expect(connector.restarts, 0);
      expect(fixture.maxHealth, 1);
    },
  );

  test(
    'disconnect cancels in-flight health before a new connection starts',
    () async {
      final opening = manager.connect(id);
      await fixture.waitFor(() => fixture.count('/global/health') == 1);
      await manager.disconnect(id);
      await opening.timeout(const Duration(seconds: 1));
      fixture.healthResponds = true;
      await manager.connect(id);
      expect(state().status, ConnectionStatus.ready);
      expect(connector.restarts, 0);
      expect(fixture.maxChannels, 1);
    },
  );
}
