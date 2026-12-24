import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/lanes_screen.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../core/bridge/bootstrap_test.dart' show FakeBridgeForwarder;

class _DormantTimer implements Timer {
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
  @override
  void cancel() {}
}

class ArchiveWire extends RcBridgeClient {
  ArchiveWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');

  final patches = <String>[];
  final rows = <String, Map<String, dynamic>>{
    for (final id in ['auto', 'manual', 'legacy'])
      id: {
        'id': id,
        'backend': 'claude',
        'title': 'Phiên $id',
        'directory': '/fixture',
        'createdAt': '2026-12-06T10:00:00Z',
        'updatedAt': '2026-12-06T10:01:00Z',
        'archivedAt': '2026-12-06T10:06:00Z',
        'status': 'idle',
        'state': 'finished',
        'origin': 'terminal',
        'archived': true,
        if (id != 'legacy') 'archivedBy': id,
      },
  };
  final stream = StreamController<BridgeEvent>.broadcast();
  @override
  Stream<BridgeEvent> get events => stream.stream;

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (method == 'PATCH') {
      final id = path.split('/').last;
      patches.add(id);
      rows[id]!['archived'] = body!['archived'];
      if (body['archived'] == true) {
        rows[id]!['archivedBy'] = 'manual';
      } else {
        rows[id]!['restoredAt'] = '2026-12-06T10:08:00Z';
      }
      return rows[id];
    }
    if (path == '/sessions') {
      return rows.values
          .where((row) => row['archived'] == (query['archived'] == '1'))
          .toList();
    }
    return <Object>[];
  }

  @override
  Future<void> close() async {
    await stream.close();
    await super.close();
  }
}

BridgeSessionClient archiveClient(ArchiveWire wire) => BridgeSessionClient(
  wire,
  AgentBackendId.claude,
  BridgeBackendInfo.fromJson({
    'id': 'claude',
    'installed': true,
    'capabilities': {'archive': true, 'sessions': true},
  }),
);

void main() {
  for (final screen in ['global-filtered', 'global-all', 'lanes']) {
    testWidgets('$screen omits the archive note for 5, 0 and unknown minutes', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Rect? rowBounds;
      for (final minutes in <int?>[null, 0, 5]) {
        final wire = ArchiveWire();
        wire.rows['manual']!['archived'] = false;
        final client = archiveClient(wire);
        final connection = RcBridgeConnection(
          wire,
          FakeBridgeForwarder(1),
          BridgeInfo.fromJson({
            'version': '1',
            'pid': 1,
            'backends': [],
            'autoArchiveMinutes': ?minutes,
          }),
        );
        final manager = FakeConnectionManager({
          'mac': const ServerConnection(status: ConnectionStatus.ready),
        })..clients['mac'] = client;
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            staleLaneClockProvider.overrideWithValue(
              () => DateTime.utc(2026, 12, 6, 10, 5),
            ),
            connectionManagerProvider.overrideWith(() => manager),
            laneClientProvider('mac').overrideWithValue(client),
            bridgeBackendsProvider('mac').overrideWith(
              (ref) async =>
                  BridgeBackends(connection, {AgentBackendId.claude: client}),
            ),
            staleLaneTimerFactoryProvider.overrideWithValue(
              (_, _) => _DormantTimer(),
            ),
            sseClientFactoryProvider.overrideWithValue(
              (uri) => FakeSseClient(uri),
            ),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await connection.close();
        });
        await container
            .read(serverRepositoryProvider.notifier)
            .save(
              testServer(id: 'mac').withBackends({AgentBackendId.claude}),
              secret: testPasswordSecret,
            );
        await container.read(bridgeBackendsProvider('mac').future);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: screen == 'lanes'
                  ? const LanesScreen(serverId: 'mac')
                  : GlobalLanesScreen(
                      initialServerId: screen == 'global-filtered'
                          ? 'mac'
                          : null,
                    ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          container
              .read(bridgeBackendsProvider('mac'))
              .requireValue!
              .connection
              .info
              .autoArchiveMinutes,
          minutes,
        );
        expect(find.textContaining('Tự lưu trữ sau'), findsNothing);
        expect(find.text('Tự lưu trữ đang tắt'), findsNothing);
        final row = find.text('Phiên manual');
        expect(row, findsOneWidget);
        final bounds = tester.getRect(row);
        expect(bounds.top, greaterThan(0));
        expect(bounds.bottom, lessThan(852));
        rowBounds ??= bounds;
        expect(bounds, rowBounds);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }

  test(
    'archive metadata and legacy defaults survive normalization and restore',
    () async {
      final wire = ArchiveWire();
      addTearDown(wire.close);
      final client = archiveClient(wire);
      final sessions = await client.sessions('');
      final automatic = sessions.firstWhere((row) => row.id == 'claude:auto');
      expect(automatic.archivedAt, DateTime.utc(2026, 12, 6, 10, 6));
      expect(automatic.toJson()['archivedBy'], 'auto');
      final legacy = sessions.firstWhere((row) => row.id == 'claude:legacy');
      expect(legacy.toJson()['archivedBy'], isNull);
      final restored = await client.updateSession(
        'claude:auto',
        directory: '/fixture',
        restore: true,
      );
      expect(restored.archivedAt, isNull);
      expect(restored.toJson()['remoteArchived'], false);
      expect(restored.toJson()['restoredAt'], isNotNull);
      expect(
        BridgeInfo.fromJson({'version': '1', 'pid': 1, 'backends': []})
            .autoArchiveMinutes,
        isNull,
      );
      expect(
        BridgeInfo.fromJson({
          'version': '1',
          'pid': 1,
          'backends': [],
          'autoArchiveMinutes': 5,
        }).autoArchiveMinutes,
        5,
      );
    },
  );

  test('pinned automatic archive restores on snapshot and SSE, manual archive stays', () async {
    final wire = ArchiveWire();
    final client = archiveClient(wire);
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('mac').overrideWithValue(
          MultiAgentClient(
            opencode: null,
            backends: {AgentBackendId.claude: client},
            bridge: wire,
          ),
        ),
        staleLaneTimerFactoryProvider.overrideWithValue(
          (_, _) => _DormantTimer(),
        ),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await wire.close();
    });
    final preferences = container.read(sessionPreferencesProvider.notifier);
    for (final id in ['auto', 'manual', 'legacy']) {
      await preferences.setFlags((
        serverId: 'mac',
        sessionId: 'claude:$id',
      ), pinned: true);
    }
    final lanes = container.read(lanesControllerProvider('mac').notifier);
    await Future<void>.delayed(Duration.zero);
    await lanes.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(wire.patches, ['auto']);
    expect(
      container
          .read(lanesControllerProvider('mac'))
          .lanes['claude:auto']!
          .remoteArchived,
      false,
    );
    wire.rows['auto']!['archived'] = true;
    wire.stream.add(
      BridgeEvent.fromJson({
        'id': 'again',
        'type': 'session.updated',
        'backend': 'claude',
        'sessionId': 'auto',
        'at': '2026-12-06T10:09:00Z',
        'data': wire.rows['auto'],
      }),
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(wire.patches, ['auto', 'auto']);
  });

  test('manual archive stays pinned through PATCH, SSE and refresh', () async {
    final wire = ArchiveWire();
    wire.rows['manual']!['archived'] = false;
    wire.rows['manual']!['archivedBy'] = 'auto';
    final client = archiveClient(wire);
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('mac').overrideWithValue(
          MultiAgentClient(
            opencode: null,
            backends: {AgentBackendId.claude: client},
            bridge: wire,
          ),
        ),
        staleLaneTimerFactoryProvider.overrideWithValue(
          (_, _) => _DormantTimer(),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await wire.close();
    });
    await container.read(sessionPreferencesProvider.notifier).setFlags((
      serverId: 'mac',
      sessionId: 'claude:manual',
    ), pinned: true);
    final lanes = container.read(lanesControllerProvider('mac').notifier);
    await Future<void>.delayed(Duration.zero);
    await lanes.refresh();
    await lanes.archiveLane(
      container.read(lanesControllerProvider('mac')).lanes['claude:manual']!,
    );
    await Future<void>.delayed(Duration.zero);
    expect(wire.patches, ['manual']);
    expect(
      container
          .read(lanesControllerProvider('mac'))
          .lanes['claude:manual']!
          .archivedBy,
      'manual',
    );
    wire.stream.add(
      BridgeEvent.fromJson({
        'id': 'manual-update',
        'type': 'session.updated',
        'backend': 'claude',
        'sessionId': 'manual',
        'at': '2026-12-06T10:09:00Z',
        'data': {...wire.rows['manual']!, 'updatedAt': '2026-12-06T10:09:00Z'},
      }),
    );
    await Future<void>.delayed(Duration.zero);
    await lanes.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(wire.patches, ['manual']);
    expect(
      container
          .read(lanesControllerProvider('mac'))
          .lanes['claude:manual']!
          .remoteArchived,
      true,
    );
    await lanes.archiveLane(
      container.read(lanesControllerProvider('mac')).lanes['claude:manual']!,
      restore: true,
    );
    expect(wire.patches, ['manual', 'manual']);
    expect(
      container
          .read(lanesControllerProvider('mac'))
          .lanes['claude:manual']!
          .remoteArchived,
      false,
    );
  });

  testWidgets(
    'archived rows distinguish auto/manual/legacy and restore inline',
    (tester) async {
      final wire = ArchiveWire();
      final client = archiveClient(wire);
      final manager = FakeConnectionManager({
        'mac': const ServerConnection(status: ConnectionStatus.ready),
      })..clients['mac'] = client;
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          staleLaneClockProvider.overrideWithValue(
            () => DateTime.utc(2026, 12, 6, 10, 30),
          ),
          laneClientProvider('mac').overrideWithValue(client),
          staleLaneTimerFactoryProvider.overrideWithValue(
            (_, _) => _DormantTimer(),
          ),
          sseClientFactoryProvider.overrideWithValue(
            (uri) => FakeSseClient(uri),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await wire.close();
      });
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(id: 'mac').withBackends({AgentBackendId.claude}),
            secret: testPasswordSecret,
          );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: GlobalLanesScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('archived-sessions')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Tự lưu trữ lúc'), findsOneWidget);
      expect(find.text('Do bạn lưu trữ'), findsNWidgets(2));
      expect(find.text('Khôi phục'), findsNWidgets(3));
      await tester.ensureVisible(
        find.byKey(const ValueKey('restore-mac/claude:auto')),
      );
      await tester.tap(find.byKey(const ValueKey('restore-mac/claude:auto')));
      await tester.pumpAndSettle();
      expect(wire.patches, ['auto']);
      expect(find.textContaining('Tự lưu trữ lúc'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
