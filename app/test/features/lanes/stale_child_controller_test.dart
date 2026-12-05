import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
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

class _ChildActivityClient extends FakeChatClient {
  final historyBySession = <String, List<ChatMessage>>{};
  final historyRequests = <({String id, String directory})>[];
  final stops = <String>[];
  Completer<List<ChatMessage>>? nextChildHistory;

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    historyRequests.add((id: sessionId, directory: directory));
    final gate = sessionId == 'child' ? nextChildHistory : null;
    if (sessionId == 'child') nextChildHistory = null;
    return MessagePage(
      messages: gate == null
          ? historyBySession[sessionId] ?? []
          : await gate.future,
      limit: limit,
    );
  }

  @override
  Future<void> abort(String sessionId, {required String directory}) async {
    stops.add(sessionId);
    await super.abort(sessionId, directory: directory);
  }
}

ChatMessage _message(String sessionId, DateTime at) => ChatMessage(
  info: MessageInfo(
    id: 'msg_$sessionId',
    sessionId: sessionId,
    role: 'assistant',
    createdAt: at,
  ),
  parts: [],
);

Future<void> _flush() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  final started = DateTime.utc(2026, 12, 5);
  late DateTime now;
  late _ChildActivityClient client;
  late FakeConnectionManager manager;
  late ProviderContainer container;
  late List<ManualTimer> timers;
  late List<FakeSseClient> streams;

  Future<void> connect() async {
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    await _flush();
  }

  void delta(String sessionId) => streams.last.emit(
    OpencodeEvent(
      type: 'message.part.delta',
      receivedAt: now,
      properties: {
        'sessionID': sessionId,
        'messageID': 'message',
        'partID': 'part',
        'field': 'text',
        'delta': 'Working',
      },
    ),
  );

  setUp(() async {
    now = started;
    timers = [];
    streams = [];
    client = _ChildActivityClient()
      ..sessionLists = {
        '/project': [
          OpencodeSession(
            id: 'parent',
            title: 'Parent',
            directory: '/project',
            projectId: 'p',
            updatedAt: started,
          ),
          const OpencodeSession(
            id: 'child',
            parentId: 'parent',
            directory: '/project/sub',
            projectId: 'p',
          ),
        ],
      }
      ..statuses = {
        'parent': const OpencodeSessionStatus(type: 'busy'),
        'child': const OpencodeSessionStatus(type: 'busy'),
      };
    client.historyBySession.addAll({
      'parent': [_message('parent', started)],
      'child': [_message('child', started)],
    });
    manager = FakeConnectionManager()..clients['server'] = client;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        staleLaneClockProvider.overrideWithValue(() => now),
        staleLaneTimerFactoryProvider.overrideWithValue((_, callback) {
          final timer = ManualTimer(callback);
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

  for (final nested in [false, true]) {
    test(
      '${nested ? 'nested' : 'direct'} sub-agent protects parent until it falls silent for 61 minutes',
      () async {
        await connect();
        final activeId = nested ? 'grandchild' : 'child';
        if (nested) {
          streams.last.emit(
            const OpencodeEvent(
              type: 'session.created',
              properties: {
                'info': {'id': 'grandchild', 'parentID': 'child'},
              },
            ),
          );
        }
        final busySince = container
            .read(lanesControllerProvider('server'))
            .lanes['parent']!
            .busySince;
        for (var minute = 5; minute <= 60; minute += 5) {
          now = started.add(Duration(minutes: minute));
          delta(activeId);
          timers.single.fire();
          await _flush();
          expect(client.stops, isEmpty);
          expect(
            staleLaneLabel(
              container
                  .read(lanesControllerProvider('server'))
                  .lanes['parent']!,
              now,
            ),
            isNull,
          );
        }
        now = started.add(const Duration(minutes: 61));
        timers.single.fire();
        await _flush();
        final parent = container
            .read(lanesControllerProvider('server'))
            .lanes['parent']!;
        expect(parent.lastActivityAt, started.add(const Duration(minutes: 60)));
        expect(parent.busySince, busySince);
        expect(staleLaneLabel(parent, now), isNull);
        expect(client.stops, isEmpty);
        now = started.add(const Duration(minutes: 121));
        timers.single.fire();
        await _flush();
        timers.single.fire();
        await _flush();
        expect(client.stops, ['parent']);
        expect(
          container
              .read(lanesControllerProvider('server'))
              .lanes['parent']!
              .staleNotices,
          hasLength(1),
        );
      },
    );
  }

  test(
    'reconnect aggregates the latest busy descendant tool snapshot',
    () async {
      await connect();
      await manager.disconnect('server');
      await _flush();
      expect(timers.single.isActive, isFalse);
      now = started.add(const Duration(hours: 3));
      final latest = now.subtract(const Duration(minutes: 2));
      client.sessionLists['/project']!.addAll([
        const OpencodeSession(
          id: 'grandchild',
          parentId: 'child',
          directory: '/project/sub',
          projectId: 'p',
        ),
        const OpencodeSession(
          id: 'idle-child',
          parentId: 'parent',
          directory: '/project',
          projectId: 'p',
        ),
      ]);
      client.statuses['grandchild'] = const OpencodeSessionStatus(
        type: 'retry',
      );
      client.historyBySession['grandchild'] = [
        _message('grandchild', started).copyWith(
          parts: [
            ChatPart({
              'id': 'tool',
              'type': 'tool',
              'state': {
                'status': 'running',
                'time': {'start': latest.millisecondsSinceEpoch},
              },
            }),
          ],
        ),
      ];
      client.historyBySession['idle-child'] = [_message('idle-child', now)];
      await connect();
      final state = container.read(lanesControllerProvider('server'));
      expect(state.lanes.keys, ['parent']);
      expect(state.lanes['parent']!.lastActivityAt, latest);
      expect(state.sessionParents['grandchild'], 'child');
      expect(
        client.historyRequests,
        contains((id: 'grandchild', directory: '/project/sub')),
      );
      expect(
        client.historyRequests.where((request) => request.id == 'idle-child'),
        isEmpty,
      );
      expect(staleLaneLabel(state.lanes['parent']!, now), isNull);
      expect(client.stops, isEmpty);
      now = latest.add(const Duration(minutes: 61));
      timers.last.fire();
      await _flush();
      timers.last.fire();
      await _flush();
      expect(client.stops, ['parent']);
    },
  );

  test(
    'child deltas received during snapshot loading survive its replay',
    () async {
      await connect();
      now = started.add(const Duration(minutes: 61));
      final history = Completer<List<ChatMessage>>();
      client.nextChildHistory = history;
      final refreshing = container
          .read(lanesControllerProvider('server').notifier)
          .refresh();
      await _flush();
      delta('child');
      history.complete(client.historyBySession['child']);
      await refreshing;
      timers.single.fire();
      await _flush();
      final parent = container
          .read(lanesControllerProvider('server'))
          .lanes['parent']!;
      expect(parent.lastActivityAt, now);
      expect(staleLaneLabel(parent, now), isNull);
      expect(client.stops, isEmpty);
    },
  );
}
