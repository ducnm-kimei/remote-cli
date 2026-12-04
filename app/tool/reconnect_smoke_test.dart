import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

class MemoryStore implements SecureStore {
  final _values = <String, String>{};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
  @override
  Future<void> delete(String key) async => _values.remove(key);
}

Future<void> until(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Smoke condition', timeout);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<Map<String, dynamic>> directCurl(
  String method,
  String path,
  String directory, {
  String? title,
}) async {
  final result = await Process.run('curl', [
    '--silent',
    '--show-error',
    '--fail',
    '--max-time',
    '5',
    '-X',
    method,
    '-H',
    'Content-Type: application/json',
    if (title != null) ...[
      '--data',
      jsonEncode({'title': title}),
    ],
    Uri.parse('http://127.0.0.1:4096$path')
        .replace(queryParameters: {'directory': directory})
        .toString(),
  ]);
  if (result.exitCode != 0) {
    throw StateError('Direct curl failed (${result.exitCode})');
  }
  final value = jsonDecode(result.stdout as String);
  return value is Map<String, dynamic> ? value : {};
}

void main() {
  test('real reconnect recovers missed sessions 3/3 with a new tunnel port', () async {
    final env = Platform.environment;
    final host = env['RC_SSH_HOST'];
    final username = env['RC_SSH_USER'];
    final keyPath = env['RC_SSH_KEY'];
    if (host == null || username == null || keyPath == null) {
      fail('Cần RC_SSH_HOST, RC_SSH_PORT, RC_SSH_USER và RC_SSH_KEY.');
    }
    expect({'localhost', '127.0.0.1', '::1'}, contains(host));
    const serverId = 'smoke-reconnect';
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(MemoryStore())],
    );
    final manager = container.read(connectionManagerProvider.notifier);
    final repository = container.read(serverRepositoryProvider.notifier);
    final secret = ServerSecret(privateKey: await File(keyPath).readAsString());
    await repository.save(
      ServerProfile(
        id: serverId,
        name: 'Reconnect smoke',
        host: host,
        port: int.parse(env['RC_SSH_PORT'] ?? '22'),
        username: username,
        authType: ServerAuthType.privateKey,
        createdAt: DateTime.now().toUtc(),
      ),
      secret: secret,
    );
    final hostKeys = container.listen(connectionManagerProvider, (_, next) {
      final key = next[serverId]?.hostKey;
      if (key != null) {
        manager.answerHostKey(serverId, key, true);
      }
    });
    final lanes = container.read(lanesControllerProvider(serverId).notifier);
    final connections = <Uri>{};
    final eventSubscription = lanes.events.listen((event) {
      if (event.type == 'server.connected') {
        final uri = manager.clientFor(serverId)?.baseUrl;
        if (uri != null) connections.add(uri);
      }
    });
    final intents = <NotificationIntent>[];
    final seen = NotificationDeduplicator();
    final transitions = lanes.transitions.listen((transition) {
      final intent = const NotificationPolicy().evaluate(
        event: transition.event,
        before: transition.before,
        after: transition.after,
        context: NotificationContext(
          serverId: serverId,
          foreground: false,
          now: transition.event.receivedAt ?? DateTime.now().toUtc(),
        ),
      );
      if (intent != null && seen.accept(intent, transition)) {
        intents.add(intent);
      }
    });
    String? createdId;
    final directory =
        env['RC_SMOKE_DIRECTORY'] ??
        File.fromUri(Platform.script).parent.parent.parent.path;
    try {
      await manager.connect(serverId);
      expect(
        container.read(connectionManagerProvider)[serverId]!.status,
        ConnectionStatus.ready,
      );
      await until(
        () =>
            connections.isNotEmpty &&
            !container.read(lanesControllerProvider(serverId)).isLoading,
      );
      stdout.writeln(
        'SSH + health + SSE ready: opencode ${container.read(connectionManagerProvider)[serverId]!.version}',
      );
      if (env['RC_OBSERVE_HEARTBEAT'] == '1') {
        final watch = Stopwatch()..start();
        final heartbeats = <int>[];
        final heartbeatSubscription = lanes.events.listen((event) {
          if (event.type == 'server.heartbeat') {
            heartbeats.add(watch.elapsedMilliseconds);
          }
        });
        await Future<void>.delayed(const Duration(seconds: 65));
        await heartbeatSubscription.cancel();
        expect(heartbeats.length, greaterThanOrEqualTo(5));
        stdout.writeln(
          'Heartbeat: observed ${watch.elapsedMilliseconds}ms, offsets=$heartbeats ms',
        );
        stdout.writeln(
          'Heartbeat intervals: ${[for (var i = 1; i < heartbeats.length; i++) heartbeats[i] - heartbeats[i - 1]]} ms',
        );
      }
      for (var round = 1; round <= 3; round++) {
        final old = manager.clientFor(serverId)!;
        final oldPort = old.baseUrl.port;
        final disconnectedAt = Stopwatch()..start();
        if (round == 2) {
          // Kill only client tunnel sockets; SSE EOF must trigger SSH recovery.
          await manager.tunnelFor(serverId)!.close();
        } else {
          await manager.sshFor(serverId)!.close();
        }
        await until(
          () =>
              container.read(connectionManagerProvider)[serverId]?.status ==
              ConnectionStatus.reconnecting,
        );
        final title =
            'smoke-reconnect-${DateTime.now().microsecondsSinceEpoch}';
        final created = await directCurl(
          'POST',
          '/session',
          directory,
          title: title,
        );
        createdId = created['id'] as String;
        expect(
          container.read(connectionManagerProvider)[serverId]!.status,
          ConnectionStatus.reconnecting,
        );
        final id = createdId;
        stdout.writeln(
          'Round $round: client ${round == 2 ? 'tunnel' : 'SSH'} closed; curl created $title ($id) while disconnected',
        );
        await until(() {
          final client = manager.clientFor(serverId);
          return container.read(connectionManagerProvider)[serverId]?.status ==
                  ConnectionStatus.ready &&
              client != null &&
              client.baseUrl.port != oldPort &&
              connections.contains(client.baseUrl) &&
              container
                  .read(lanesControllerProvider(serverId))
                  .lanes
                  .containsKey(id) &&
              intents.any(
                (intent) =>
                    intent.kind == NotificationKind.created &&
                    intent.sessionId == id,
              );
        });
        final elapsed = disconnectedAt.elapsedMilliseconds;
        expect(elapsed, lessThanOrEqualTo(10000));
        final newPort = manager.clientFor(serverId)!.baseUrl.port;
        expect(
          intents.where(
            (intent) =>
                intent.kind == NotificationKind.created &&
                intent.sessionId == id,
          ),
          hasLength(1),
        );
        await lanes.refresh();
        expect(
          intents.where(
            (intent) =>
                intent.kind == NotificationKind.created &&
                intent.sessionId == id,
          ),
          hasLength(1),
        );
        stdout.writeln(
          'Round $round: OK ${elapsed}ms; port $oldPort → $newPort; snapshot contains $id; intent=created (once)',
        );
        await directCurl(
          'DELETE',
          '/session/${Uri.encodeComponent(id)}',
          directory,
        );
        createdId = null;
        await lanes.refresh();
        stdout.writeln('Round $round: smoke session deleted');
      }
      stdout.writeln('RECONNECT SMOKE: OK 3/3');
    } finally {
      if (createdId != null) {
        await directCurl(
          'DELETE',
          '/session/${Uri.encodeComponent(createdId)}',
          directory,
        );
      }
      await transitions.cancel();
      await eventSubscription.cancel();
      hostKeys.close();
      await manager.disconnect(serverId);
      container.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
