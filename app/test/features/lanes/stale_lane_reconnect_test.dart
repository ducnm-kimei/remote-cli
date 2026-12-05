import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _ManualTimer implements Timer {
  _ManualTimer(this.callback);
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  void fire() {
    if (!_active) return;
    _tick++;
    callback();
  }

  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => _tick;
}

class _RecordingClient extends FakeChatClient {
  final stops = <({String id, String directory})>[];

  @override
  Future<void> abort(String sessionId, {required String directory}) async {
    stops.add((id: sessionId, directory: directory));
    await super.abort(sessionId, directory: directory);
  }
}

Future<void> _flush() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  final started = DateTime.utc(2026, 12, 5);
  late DateTime now;
  late _RecordingClient client;
  late FakeConnectionManager manager;
  late ProviderContainer container;
  late List<_ManualTimer> timers;
  late List<FakeSseClient> streams;

  Lane lane() =>
      container.read(lanesControllerProvider('server')).lanes['ses_chat']!;
  void ready() => manager.emit(
    'server',
    const ServerConnection(status: ConnectionStatus.ready),
  );
  void emit(String type, Map<String, dynamic> properties) => streams.last.emit(
    OpencodeEvent(
      type: type,
      properties: {'sessionID': 'ses_chat', ...properties},
      receivedAt: now,
    ),
  );

  setUp(() async {
    now = started;
    client = _RecordingClient()
      ..statuses = {'ses_chat': const OpencodeSessionStatus(type: 'busy')}
      ..history = [
        textMessage(
          'message',
          'Working',
          created: started.millisecondsSinceEpoch,
        ),
      ];
    manager = FakeConnectionManager()..clients['server'] = client;
    timers = [];
    streams = [];
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        staleLaneClockProvider.overrideWithValue(() => now),
        staleLaneTimerFactoryProvider.overrideWithValue((interval, callback) {
          expect(interval, const Duration(minutes: 1));
          final timer = _ManualTimer(callback);
          timers.add(timer);
          return timer;
        }),
        sseClientFactoryProvider.overrideWithValue((uri) {
          final stream = FakeSseClient(uri);
          streams.add(stream);
          return stream;
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(settingsControllerProvider.future);
    container.read(lanesControllerProvider('server'));
  });

  test('disconnect cancels the timer; reconnect waits for the latest tool snapshot', () async {
    ready();
    await _flush();
    expect(timers, hasLength(1));
    expect(timers.single.isActive, isTrue);
    await manager.disconnect('server');
    await _flush();
    expect(timers.single.isActive, isFalse);
    now = started.add(const Duration(hours: 5));
    timers.single.fire();
    await _flush();
    expect(client.stops, isEmpty);

    final activeAt = now.subtract(const Duration(minutes: 2));
    client.history = [
      textMessage(
        'message',
        '',
        created: started.millisecondsSinceEpoch,
      ).copyWith(
        parts: [
          ChatPart({
            'id': 'tool',
            'type': 'tool',
            'state': {
              'status': 'running',
              'time': {'start': activeAt.millisecondsSinceEpoch},
            },
          }),
        ],
      ),
    ];
    final pending = Completer<List<OpencodeProject>>();
    client.nextProjects = pending;
    ready();
    await _flush();
    expect(timers, hasLength(1));
    expect(container.read(lanesControllerProvider('server')).isLoading, isTrue);
    expect(client.stops, isEmpty);
    pending.complete(client.projectList);
    await _flush();
    expect(timers, hasLength(2));
    expect(timers.where((timer) => timer.isActive), hasLength(1));
    expect(lane().lastActivityAt, activeAt);
    timers.last.fire();
    await _flush();
    expect(client.stops, isEmpty);
    streams.last.emit(const OpencodeEvent(type: 'server.connected'));
    await _flush();
    expect(timers, hasLength(2));
    expect(client.stops, isEmpty);
  });

  test('a failed reconnect snapshot never reaps a cached busy lane', () async {
    ready();
    await _flush();
    await manager.disconnect('server');
    await _flush();
    now = started.add(const Duration(hours: 5));
    client.failSnapshot = true;
    ready();
    await _flush();
    expect(container.read(lanesControllerProvider('server')).error, isNotNull);
    expect(
      container.read(lanesControllerProvider('server')).hasSnapshot,
      isFalse,
    );
    timers.last.fire();
    await _flush();
    expect(client.stops, isEmpty);
  });

  test('deltas every ten minutes protect a three-hour run through the SSE controller', () async {
    ready();
    await _flush();
    for (var step = 1; step <= 18; step++) {
      now = started.add(Duration(minutes: step * 10));
      emit('message.part.delta', {
        'messageID': 'message',
        'partID': 'part',
        'field': 'text',
        'delta': 'Working',
      });
      timers.single.fire();
      await _flush();
    }
    expect(lane().lastActivityAt, now);
    expect(client.stops, isEmpty);
  });

  for (final permission in [false, true]) {
    test(
      'retry waiting for ${permission ? 'permission' : 'question'} for five hours stays safe',
      () async {
        client.statuses = {
          'ses_chat': const OpencodeSessionStatus(type: 'retry'),
        };
        if (permission) {
          client.permissions = [
            const PendingRequest(id: 'request', sessionId: 'ses_chat'),
          ];
        } else {
          client.questions = [
            const PendingRequest(id: 'request', sessionId: 'ses_chat'),
          ];
        }
        ready();
        await _flush();
        now = started.add(const Duration(hours: 5));
        timers.single.fire();
        await _flush();
        expect(lane().status, LaneStatus.busy);
        expect(staleLaneLabel(lane(), now), isNull);
        expect(client.stops, isEmpty);
      },
    );
  }

  test(
    'disabled reaper keeps the warning; a fresh run can be stopped again',
    () async {
      final settings = container.read(settingsControllerProvider.notifier);
      await settings.setAutoStopStaleLanes(false);
      ready();
      await _flush();
      now = started.add(const Duration(minutes: 61));
      timers.single.fire();
      await _flush();
      expect(staleLaneLabel(lane(), now), 'Không phản hồi 61 phút');
      expect(client.stops, isEmpty);
      await settings.setAutoStopStaleLanes(true);
      timers.single.fire();
      await _flush();
      expect(client.stops, [(id: 'ses_chat', directory: '/project')]);
      emit('message.part.delta', {'delta': 'Late output'});
      now = now.add(const Duration(minutes: 61));
      timers.single.fire();
      await _flush();
      expect(client.stops, hasLength(1));
      emit('session.idle', {});
      emit('session.status', {
        'status': {'type': 'busy'},
      });
      now = now.add(const Duration(minutes: 61));
      timers.single.fire();
      await _flush();
      expect(client.stops, hasLength(2));
      expect(lane().staleNotices, hasLength(2));
    },
  );

  test(
    'temporary, child and idle sessions are excluded from automatic stop',
    () async {
      client.sessionLists['/project'] = [
        const OpencodeSession(
          id: 'ses_chat',
          projectId: 'p',
          directory: '/project',
        ),
        const OpencodeSession(
          id: 'child',
          parentId: 'ses_chat',
          projectId: 'p',
          directory: '/project',
        ),
        const OpencodeSession(
          id: 'temporary',
          projectId: 'p',
          directory: '/project',
        ),
        const OpencodeSession(
          id: 'idle',
          projectId: 'p',
          directory: '/project',
        ),
      ];
      client.statuses = {
        'ses_chat': const OpencodeSessionStatus(type: 'busy'),
        'child': const OpencodeSessionStatus(type: 'busy'),
        'temporary': const OpencodeSessionStatus(type: 'busy'),
      };
      container
          .read(ephemeralSessionRegistryProvider('server'))
          .register('temporary');
      ready();
      await _flush();
      now = started.add(const Duration(minutes: 61));
      timers.single.fire();
      await _flush();
      expect(client.stops, [(id: 'ses_chat', directory: '/project')]);
    },
  );

  test('missing history timestamps get an observation window and a stable run identity', () async {
    client.history = [];
    ready();
    await _flush();
    expect(lane().lastActivityAt, started);
    expect(lane().busySince, started);
    now = started.add(const Duration(minutes: 59));
    timers.single.fire();
    await _flush();
    expect(client.stops, isEmpty);
    now = started.add(const Duration(minutes: 61));
    timers.single.fire();
    await _flush();
    emit('message.part.delta', {'delta': 'Late output'});
    now = now.add(const Duration(minutes: 61));
    timers.single.fire();
    await _flush();
    expect(client.stops, hasLength(1));
  });
}
