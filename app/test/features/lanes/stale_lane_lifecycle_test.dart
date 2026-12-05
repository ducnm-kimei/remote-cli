import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'stale_lane_monitor_test.dart' show ManualTimer;

Future<void> flushAsync() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  final started = DateTime.utc(2026, 12, 5);
  late DateTime now;
  late FakeChatClient client;
  late FakeConnectionManager manager;
  late ProviderContainer container;
  late List<ManualTimer> timers;
  late List<FakeSseClient> streams;

  Future<void> connect() async {
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    await flushAsync();
  }

  void event(String type, Map<String, dynamic> properties) {
    streams.last.emit(
      OpencodeEvent(
        type: type,
        directory: '/project',
        properties: {'sessionID': 'ses_chat', ...properties},
        receivedAt: now,
      ),
    );
  }

  setUp(() async {
    now = started;
    timers = [];
    streams = [];
    client = FakeChatClient()
      ..statuses = {'ses_chat': const OpencodeSessionStatus(type: 'busy')}
      ..history = [
        textMessage('msg', 'Working', created: started.millisecondsSinceEpoch),
      ];
    manager = FakeConnectionManager()..clients['server'] = client;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final stream = FakeSseClient(uri);
          streams.add(stream);
          return stream;
        }),
        staleLaneClockProvider.overrideWithValue(() => now),
        staleLaneTimerFactoryProvider.overrideWithValue((interval, callback) {
          expect(interval, const Duration(minutes: 1));
          final timer = ManualTimer(callback);
          timers.add(timer);
          return timer;
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(settingsControllerProvider.future);
    container.read(lanesControllerProvider('server'));
  });

  test(
    'real delta events every ten minutes keep a three-hour run alive',
    () async {
      await connect();
      for (var step = 1; step <= 18; step++) {
        now = started.add(Duration(minutes: step * 10));
        event('message.part.delta', {
          'messageID': 'msg',
          'partID': 'part',
          'field': 'text',
          'delta': 'Working',
        });
        timers.single.fire();
        await flushAsync();
      }
      expect(client.aborts, 0);
      expect(
        container
            .read(lanesControllerProvider('server'))
            .lanes['ses_chat']!
            .lastActivityAt,
        now,
      );
      expect(timers, hasLength(1));
    },
  );

  for (final requestType in ['question', 'permission']) {
    test('SSE pending $requestType protects the lane for five hours', () async {
      await connect();
      event('$requestType.asked', {'id': 'request'});
      now = started.add(const Duration(hours: 5));
      timers.single.fire();
      await flushAsync();
      final lane = container
          .read(lanesControllerProvider('server'))
          .lanes['ses_chat']!;
      expect(client.aborts, 0);
      expect(staleLaneLabel(lane, now), isNull);
    });
  }

  test('disconnect cancels timer; reconnect reads latest part time before monitoring', () async {
    await connect();
    now = started.add(const Duration(minutes: 59));
    manager.emit('server', const ServerConnection());
    await flushAsync();
    expect(timers.single.isActive, isFalse);

    now = started.add(const Duration(hours: 2));
    timers.single.fire();
    await flushAsync();
    expect(client.aborts, 0);
    final latest = now.subtract(const Duration(minutes: 3));
    final history = Completer<List<ChatMessage>>();
    client.historyGate = history;
    await connect();
    expect(timers, hasLength(1));
    history.complete([
      ChatMessage.fromJson({
        'info': {
          'id': 'msg',
          'sessionID': 'ses_chat',
          'role': 'assistant',
          'time': {'created': started.millisecondsSinceEpoch},
        },
        'parts': [
          {
            'id': 'part',
            'type': 'tool',
            'state': {
              'status': 'completed',
              'time': {
                'start': started.millisecondsSinceEpoch,
                'end': latest.millisecondsSinceEpoch,
              },
            },
          },
        ],
      }),
    ]);
    await flushAsync();
    expect(timers, hasLength(2));
    expect(timers.last.isActive, isTrue);
    expect(
      container
          .read(lanesControllerProvider('server'))
          .lanes['ses_chat']!
          .lastActivityAt,
      latest,
    );
    timers.last.fire();
    await flushAsync();
    expect(client.aborts, 0);

    final projects = Completer<List<OpencodeProject>>();
    client.nextProjects = projects;
    final refresh = container
        .read(lanesControllerProvider('server').notifier)
        .refresh();
    now = now.add(const Duration(hours: 2));
    timers.last.fire();
    await flushAsync();
    expect(client.aborts, 0);
    client.history = [
      textMessage('new', 'Still working', created: now.millisecondsSinceEpoch),
    ];
    projects.complete(client.projectList);
    await refresh;
    timers.last.fire();
    await flushAsync();
    expect(client.aborts, 0);
  });

  test(
    'one abort per run survives reconnect and resets for a new run',
    () async {
      await connect();
      now = started.add(const Duration(minutes: 61));
      timers.last.fire();
      await flushAsync();
      expect(client.aborts, 1);
      manager.emit('server', const ServerConnection());
      await flushAsync();
      await connect();
      timers.last.fire();
      await flushAsync();
      expect(client.aborts, 1);
      // Both transitions happen between watchdog ticks.
      event('session.idle', {});
      event('session.status', {
        'status': {'type': 'busy'},
      });
      now = now.add(const Duration(minutes: 61));
      timers.last.fire();
      await flushAsync();
      expect(client.aborts, 2);
      expect(
        container
            .read(lanesControllerProvider('server'))
            .lanes['ses_chat']!
            .staleNotices,
        hasLength(2),
      );
    },
  );

  test(
    'disabled auto-stop still labels the lane and can be enabled again',
    () async {
      await container
          .read(settingsControllerProvider.notifier)
          .setAutoStopStaleLanes(false);
      now = started.add(const Duration(minutes: 61));
      await connect();
      timers.last.fire();
      await flushAsync();
      expect(client.aborts, 0);
      expect(
        staleLaneLabel(
          container.read(lanesControllerProvider('server')).lanes['ses_chat']!,
          now,
        ),
        'Không phản hồi 61 phút',
      );
      await container
          .read(settingsControllerProvider.notifier)
          .setAutoStopStaleLanes(true);
      timers.last.fire();
      await flushAsync();
      expect(client.aborts, 1);
    },
  );

  test(
    'temporary, child, idle and archived sessions are never aborted',
    () async {
      client.sessionLists['/project'] = [
        const OpencodeSession(
          id: 'ses_chat',
          projectId: 'p',
          directory: '/project',
        ),
        const OpencodeSession(
          id: 'temp',
          projectId: 'p',
          directory: '/project',
        ),
        const OpencodeSession(
          id: 'child',
          parentId: 'ses_chat',
          projectId: 'p',
          directory: '/project',
        ),
        OpencodeSession(
          id: 'archived',
          projectId: 'p',
          directory: '/project',
          archivedAt: started,
        ),
      ];
      client.statuses = {
        for (final id in ['temp', 'child', 'archived'])
          id: const OpencodeSessionStatus(type: 'busy'),
      };
      container
          .read(ephemeralSessionRegistryProvider('server'))
          .register('temp');
      now = started.add(const Duration(hours: 5));
      await connect();
      timers.single.fire();
      await flushAsync();
      expect(client.aborts, 0);
      expect(
        container.read(lanesControllerProvider('server')).lanes,
        isNot(contains('child')),
      );
    },
  );
}
