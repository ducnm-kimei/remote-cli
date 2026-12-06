import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/ui/shell/session_selection.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';

void main() {
  final now = DateTime.utc(2026, 12, 6, 12);
  final wireRow = <String, dynamic>{
    'id': 'account:fixture',
    'backend': 'claude',
    'directory': '/fixture',
    'title': 'Fixture',
    'createdAt': now.toIso8601String(),
    'updatedAt': now.toIso8601String(),
    'status': 'idle',
  };
  Lane lane({
    SessionOrigin? origin = SessionOrigin.background,
    AgentSessionState? state = AgentSessionState.finished,
    int days = 0,
    AgentBackendId backend = AgentBackendId.claude,
  }) => Lane(
    id: 'fixture',
    backend: backend,
    title: 'Fixture',
    directory: '/fixture',
    projectId: 'p',
    updatedAt: now.subtract(Duration(days: days)),
    origin: origin,
    sessionState: state,
  );

  test('completed background and old sessions fold; live, pinned and recently opened stay', () {
    for (final state in [
      AgentSessionState.finished,
      AgentSessionState.stopped,
    ]) {
      expect(
        isCompletedSession(
          lane(state: state, days: 2),
          const SessionFlags(),
          now,
        ),
        isTrue,
      );
    }
    for (final state in [
      AgentSessionState.running,
      AgentSessionState.waiting,
    ]) {
      expect(
        isCompletedSession(
          lane(state: state, days: 30),
          const SessionFlags(),
          now,
        ),
        isFalse,
      );
    }
    expect(
      isCompletedSession(
        lane(state: AgentSessionState.idle),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    for (final origin in SessionOrigin.values) {
      expect(
        isCompletedSession(
          lane(origin: origin, days: 8),
          const SessionFlags(),
          now,
        ),
        isTrue,
      );
      expect(
        isCompletedSession(
          lane(origin: origin, days: 30),
          const SessionFlags(pinned: true),
          now,
        ),
        isFalse,
      );
      expect(
        isCompletedSession(
          lane(origin: origin, days: 30),
          SessionFlags(lastInteractedAt: now),
          now,
        ),
        isFalse,
      );
    }
    for (final origin in [
      SessionOrigin.terminal,
      SessionOrigin.desktop,
      SessionOrigin.app,
    ]) {
      expect(
        isCompletedSession(lane(origin: origin), const SessionFlags(), now),
        isFalse,
      );
    }
    expect(
      isCompletedSession(
        lane(days: 30).copyWith(pendingPermission: 1),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    expect(
      isCompletedSession(
        lane(days: 30).copyWith(status: LaneStatus.busy),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
  });

  test('opencode and old daemons retain their list behavior', () {
    expect(
      lane(
        origin: null,
        state: null,
      ).copyWith(terminalActive: true).countsAsRunning,
      isFalse,
    );
    expect(
      lane(
        origin: null,
        state: null,
      ).copyWith(status: LaneStatus.busy, pendingPermission: 1).countsAsRunning,
      isTrue,
    );
    expect(
      isCompletedSession(
        lane(days: 30, backend: AgentBackendId.opencode),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    expect(
      isCompletedSession(
        lane(days: 30, origin: null, state: null),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    expect(
      isCompletedSession(
        lane(days: 30, origin: null),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    expect(
      isCompletedSession(
        lane(days: 30, state: null),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    for (final value in [
      wireRow,
      {...wireRow, 'origin': 'future', 'state': 'future'},
    ]) {
      final session = BridgeSession.fromJson(value);
      expect(session.origin, isNull);
      expect(session.state, isNull);
    }
  });

  test('metadata survives normalization, snapshot, SSE and pagination events', () async {
    final wire = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:1'),
      password: 'fixture',
    );
    addTearDown(wire.close);
    final client = BridgeSessionClient(
      wire,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
    );
    final session = client.normalizeSession(
      BridgeSession.fromJson({
        ...wireRow,
        'origin': 'background',
        'state': 'stopped',
        'account': 'account',
      }),
    );
    var snapshot = laneSnapshot(
      projects: const [],
      sessions: [session],
      statuses: const {},
      permissions: const [],
      questions: const [],
      previous: LaneState(),
    );
    expect(snapshot.lanes[session.id]!.origin, SessionOrigin.background);
    expect(snapshot.lanes[session.id]!.sessionState, AgentSessionState.stopped);
    var sequence = 0;
    void event(String type, Map<String, dynamic> data) {
      for (final item in client.normalizeEvent(
        BridgeEvent.fromJson({
          'id': 'event-${sequence++}',
          'backend': 'claude',
          'sessionId': wireRow['id'],
          'type': type,
          'at': now.toIso8601String(),
          'data': data,
        }),
      )) {
        snapshot = apply(snapshot, item);
      }
    }

    event('session.status', {'status': 'busy', 'state': 'running'});
    expect(snapshot.lanes[session.id]!.countsAsRunning, isTrue);
    event('permission.requested', {
      'id': 'request',
      'backend': 'claude',
      'sessionId': wireRow['id'],
      'tool': 'Read',
      'input': <String, dynamic>{},
      'createdAt': now.toIso8601String(),
    });
    expect(snapshot.lanes[session.id]!.isWaiting, isTrue);
    expect(snapshot.lanes[session.id]!.countsAsRunning, isFalse);
    event('permission.resolved', {'id': 'request', 'decision': 'once'});
    event('session.status', {'status': 'idle', 'state': 'finished'});
    expect(
      snapshot.lanes[session.id]!.sessionState,
      AgentSessionState.finished,
    );
    expect(snapshot.lanes[session.id]!.countsAsRunning, isFalse);
    event('session.updated', {
      ...wireRow,
      'status': 'active',
      'origin': 'terminal',
      'state': 'running',
    });
    expect(snapshot.lanes[session.id]!.origin, SessionOrigin.terminal);
    expect(snapshot.lanes[session.id]!.terminalActive, isTrue);
    expect(snapshot.lanes[session.id]!.countsAsRunning, isTrue);
    // loadMoreClaude inserts normalized sessions through the same update event.
    event('session.updated', {
      ...wireRow,
      'origin': 'background',
      'state': 'finished',
    });
    expect(
      isCompletedSession(
        snapshot.lanes[session.id]!,
        const SessionFlags(),
        now.add(const Duration(days: 2)),
      ),
      isTrue,
    );
  });

  test('recent interactions persist with existing pin/archive flags across restart', () async {
    final store = FakeSecureStore();
    const key = (serverId: 'server', sessionId: 'claude:fixture');
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    await container.read(sessionPreferencesProvider.future);
    await container
        .read(sessionPreferencesProvider.notifier)
        .setFlags(key, lastInteractedAt: now);
    await container
        .read(sessionPreferencesProvider.notifier)
        .setFlags(key, pinned: true, archived: true);
    container.dispose();
    final restored = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(restored.dispose);
    final flags = (await restored.read(sessionPreferencesProvider.future))
        .flags(key);
    expect(flags.lastInteractedAt, now);
    expect(flags.pinned, isTrue);
    expect(flags.archived, isTrue);
    expect(
      isCompletedSession(
        lane(days: 30),
        flags,
        now.add(const Duration(days: 6)),
      ),
      isFalse,
    );
    expect(
      isCompletedSession(
        lane(days: 30),
        SessionFlags(lastInteractedAt: now),
        now.add(const Duration(days: 8)),
      ),
      isTrue,
    );
  });

  test('selection from a deep link and accepted user messages record metadata only', () async {
    const key = (serverId: 'server', sessionId: 'claude:fixture');
    final store = FakeSecureStore();
    final client = FakeLaneClient();
    FakeSseClient? stream;
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        staleLaneClockProvider.overrideWithValue(() => now),
        connectionManagerProvider.overrideWith(
          () => FakeConnectionManager({
            'server': const ServerConnection(status: ConnectionStatus.ready),
          }),
        ),
        laneClientProvider('server').overrideWithValue(client),
        sseClientFactoryProvider.overrideWithValue(
          (uri) => stream = FakeSseClient(uri),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(sessionPreferencesProvider.future);
    container.read(selectedSessionProvider.notifier).select(key);
    await Future<void>.delayed(Duration.zero);
    expect(
      container
          .read(sessionPreferencesProvider)
          .requireValue
          .flags(key)
          .lastInteractedAt,
      now,
    );
    container.read(lanesControllerProvider('server'));
    for (var i = 0; i < 20 && stream == null; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    final sentAt = now.add(const Duration(hours: 1));
    stream!.emit(
      OpencodeEvent(
        type: 'message.updated',
        properties: {
          'sessionID': key.sessionId,
          'info': {
            'role': 'user',
            'time': {'created': sentAt.millisecondsSinceEpoch},
          },
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      container
          .read(sessionPreferencesProvider)
          .requireValue
          .flags(key)
          .lastInteractedAt,
      sentAt,
    );
    final preferences = container.read(sessionPreferencesProvider.notifier);
    await Future.wait([
      preferences.recordInteraction(key, sentAt.add(const Duration(hours: 1))),
      preferences.recordInteraction(key, now),
    ]);
    expect(
      container
          .read(sessionPreferencesProvider)
          .requireValue
          .flags(key)
          .lastInteractedAt,
      sentAt.add(const Duration(hours: 1)),
    );
  });
}
