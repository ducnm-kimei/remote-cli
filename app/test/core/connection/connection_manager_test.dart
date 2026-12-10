import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';

class FakeTunnel implements PortForwarder {
  bool closed = false;
  @override
  int get localPort => 12345;
  @override
  Future<int> start(int remotePort) async => localPort;
  @override
  Future<void> close() async => closed = true;
}

Future<void> flushAsync() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late ProviderContainer container;
  late FakeSecureStore store;
  late FakeSshConnection ssh;
  late FakeSshConnector connector;
  late FakeTunnel tunnel;
  late ConnectionManager manager;
  late ServerRepository repository;
  late Future<OpencodeConnection> Function() open;
  final id = testServer().id;

  setUp(() async {
    store = FakeSecureStore();
    ssh = FakeSshConnection();
    connector = FakeSshConnector(ssh);
    tunnel = FakeTunnel();
    open = () async => OpencodeConnection(
      tunnel: tunnel,
      client: OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:12345')),
      version: '1.19.6',
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        sshConnectorProvider.overrideWithValue(connector),
        openOpencodeProvider.overrideWithValue((ssh, {onStage, options}) async {
          onStage?.call(BootstrapStage.locatingOpencode);
          onStage?.call(BootstrapStage.openingTunnel);
          return open();
        }),
      ],
    );
    addTearDown(container.dispose);
    repository = container.read(serverRepositoryProvider.notifier);
    await repository.save(testServer(), secret: testPasswordSecret);
    manager = container.read(connectionManagerProvider.notifier);
  });

  test('TOFU waits for consent, saves pin, opens tunnel and keeps per-server ready state', () async {
    final stages = <ConnectionStatus>[];
    final subscription = container.listen(connectionManagerProvider, (_, next) {
      if (next[id] != null) stages.add(next[id]!.status);
    });
    final connecting = manager.connect(id);
    await flushAsync();
    final awaiting = container.read(connectionManagerProvider)[id]!;
    expect(awaiting.status, ConnectionStatus.verifyingHostKey);
    expect(awaiting.hostKey!.fingerprint, testFingerprint);
    expect((await repository.get(id))!.hostKeyFingerprint, isNull);
    manager.answerHostKey(id, awaiting.hostKey!, true);
    await connecting;
    expect((await repository.get(id))!.hostKeyFingerprint, testFingerprint);
    final ready = container.read(connectionManagerProvider)[id]!;
    expect(ready.status, ConnectionStatus.ready);
    expect(ready.version, '1.19.6');
    expect(ready.localPort, 12345);
    expect(manager.clientFor(id), isNotNull);
    subscription.close();
    await manager.connect(id);
    expect(connector.calls, 2);
    expect(ssh.closed, isFalse);
    expect(
      stages,
      containsAllInOrder([
        ConnectionStatus.connecting,
        ConnectionStatus.verifyingHostKey,
        ConnectionStatus.locatingOpencode,
        ConnectionStatus.openingTunnel,
        ConnectionStatus.ready,
      ]),
    );
    await manager.disconnect(id);
    expect(ssh.closed, isTrue);
    expect(tunnel.closed, isTrue);
    expect(manager.clientFor(id), isNull);
    expect(
      container.read(connectionManagerProvider)[id]!.status,
      ConnectionStatus.idle,
    );
  });

  test('known matching pin bypasses dialog', () async {
    await repository.save(testServer(hostKeyFingerprint: testFingerprint));
    await manager.connect(id);
    expect(
      container.read(connectionManagerProvider)[id]!.status,
      ConnectionStatus.ready,
    );
    expect(container.read(connectionManagerProvider)[id]!.hostKey, isNull);
  });

  test(
    'changed key is blocked with both fingerprints and is never overwritten',
    () async {
      await repository.save(testServer(hostKeyFingerprint: otherFingerprint));
      await manager.connect(id);
      final failure = container.read(connectionManagerProvider)[id]!;
      expect(failure.error!.code, ConnectionErrorCode.hostKeyChanged);
      expect(failure.error!.details, contains(testFingerprint));
      expect(failure.error!.details, contains(otherFingerprint));
      expect((await repository.get(id))!.hostKeyFingerprint, otherFingerprint);
      expect(manager.clientFor(id), isNull);
    },
  );

  test('rejecting TOFU never persists fingerprint', () async {
    final connecting = manager.connect(id);
    await flushAsync();
    manager.answerHostKey(
      id,
      container.read(connectionManagerProvider)[id]!.hostKey!,
      false,
    );
    await connecting;
    expect((await repository.get(id))!.hostKeyFingerprint, isNull);
    expect(
      container.read(connectionManagerProvider)[id]!.error!.code,
      ConnectionErrorCode.hostKeyRejected,
    );
  });

  test('a pin write failure blocks authentication and allows retry', () async {
    final connecting = manager.connect(id);
    await flushAsync();
    store.failNextWriteForKey = ServerRepository.profilesKey;
    manager.answerHostKey(
      id,
      container.read(connectionManagerProvider)[id]!.hostKey!,
      true,
    );
    await connecting;
    expect(
      container.read(connectionManagerProvider)[id]!.error!.code,
      ConnectionErrorCode.storageFailed,
    );
    expect((await repository.get(id))!.hostKeyFingerprint, isNull);
    final retry = manager.connect(id);
    await flushAsync();
    manager.answerHostKey(
      id,
      container.read(connectionManagerProvider)[id]!.hostKey!,
      true,
    );
    await retry;
    expect(
      container.read(connectionManagerProvider)[id]!.status,
      ConnectionStatus.ready,
    );
  });

  test('disconnect during TOFU cancels pending handshake and cannot save a late answer', () async {
    final connecting = manager.connect(id);
    await flushAsync();
    final key = container.read(connectionManagerProvider)[id]!.hostKey!;
    await manager.disconnect(id);
    manager.answerHostKey(id, key, true);
    await connecting;
    expect(
      container.read(connectionManagerProvider)[id]!.status,
      ConnectionStatus.idle,
    );
    expect((await repository.get(id))!.hostKeyFingerprint, isNull);
  });

  test('disconnect during tunnel setup closes a late result without returning to ready', () async {
    await repository.save(testServer(hostKeyFingerprint: testFingerprint));
    final pending = Completer<OpencodeConnection>();
    final original = open;
    open = () => pending.future;
    final connecting = manager.connect(id);
    await flushAsync();
    await manager.disconnect(id);
    pending.complete(await original());
    await connecting;
    expect(tunnel.closed, isTrue);
    expect(ssh.closed, isTrue);
    expect(
      container.read(connectionManagerProvider)[id]!.status,
      ConnectionStatus.idle,
    );
  });

  test('bootstrap error closes SSH, reports step, redacts stored secrets from log details', () async {
    await repository.save(testServer(hostKeyFingerprint: testFingerprint));
    open = () async => throw const ConnectionFailure(
      ConnectionErrorCode.serverStartFailed,
      'Server opencode không khởi động được.',
      details: 'test log test-password',
    );
    await manager.connect(id);
    final failure = container.read(connectionManagerProvider)[id]!;
    expect(failure.failedAt, ConnectionStatus.openingTunnel);
    expect(failure.error!.details, 'test log [đã ẩn]');
    expect(ssh.closed, isTrue);
  });

  test(
    'transport closure replaces SSH immediately and preserves ready tunnel',
    () async {
      await repository.save(testServer(hostKeyFingerprint: testFingerprint));
      await manager.connect(id);
      ssh.ended.complete();
      await flushAsync();
      expect(
        container.read(connectionManagerProvider)[id]!.status,
        ConnectionStatus.ready,
      );
      expect(container.read(connectionManagerProvider)[id]!.error, isNull);
      expect(connector.calls, 3);
      expect(tunnel.closed, isFalse);
    },
  );

  test('multiple servers have independent resources and statuses', () async {
    await repository.save(testServer(hostKeyFingerprint: testFingerprint));
    await repository.save(
      testServer(id: 'second', hostKeyFingerprint: testFingerprint),
      secret: testPasswordSecret,
    );
    await manager.connect(id);
    connector.error = const ConnectionFailure(
      ConnectionErrorCode.hostUnreachable,
      'Không tới được host SSH.',
    );
    await manager.connect('second');
    expect(
      container.read(connectionManagerProvider)[id]!.status,
      ConnectionStatus.ready,
    );
    expect(
      container.read(connectionManagerProvider)['second']!.status,
      ConnectionStatus.failed,
    );
    expect(tunnel.closed, isFalse);
    expect(ssh.closed, isFalse);
  });

  test(
    'bulk authentication failure leaves urgent ready without a second prompt',
    () async {
      await repository.save(testServer(hostKeyFingerprint: testFingerprint));
      final original = open;
      open = () async {
        connector.error = const ConnectionFailure(
          ConnectionErrorCode.authenticationFailed,
          'Fixture bulk unavailable',
        );
        return original();
      };
      await manager.connect(id);
      await flushAsync();
      final ready = container.read(connectionManagerProvider)[id]!;
      expect(ready.status, ConnectionStatus.ready);
      expect(ready.error, isNull);
      expect(ready.hostKey, isNull);
      expect(ready.lostPaths, isEmpty);
      expect(connector.calls, 2);
      expect(manager.clientFor(id), isNotNull);
      expect(ssh.closed, isFalse);
    },
  );
}
