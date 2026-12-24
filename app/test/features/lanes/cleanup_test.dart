import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/agents/project_label.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/cleanup_settings.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/cleanup_screen.dart';
import 'package:remote_cli/features/lanes/backend_lanes.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_cleanup.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

class _LoadedOutbox extends OutboxController {
  _LoadedOutbox(super.serverId);
  @override
  OutboxState build() => OutboxState(loaded: true);
}

class _CleanupLanes extends FakeLanesController {
  _CleanupLanes(super.serverId, super.initial);
  final archives = <bool>[];
  final bridgeUpdates = <OpencodeSession>[];
  @override
  void updateBridgeSession(OpencodeSession session, {bool? archived}) =>
      bridgeUpdates.add(session);
  @override
  Future<void> archiveLane(Lane lane, {bool restore = false}) async {
    archives.add(!restore);
    emit(
      state.copyWith(
        lanes: {
          ...state.lanes,
          lane.key: lane.copyWith(
            archivedAt: restore ? null : DateTime.now(),
            restore: restore,
          ),
        },
      ),
    );
  }
}

class _ArchiveWire extends RcBridgeClient {
  _ArchiveWire({this.backend = AgentBackendId.claude})
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final AgentBackendId backend;
  bool archived = false;
  bool? responseArchived;
  String? warning;
  final patches = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> errors = [];
  final queries = <Map<String, String>>[];
  Map<String, dynamic> get row => {
    'id': backend == AgentBackendId.opencode ? 'ses_fixture' : 'a:fixture',
    'backend': backend.name,
    'title': 'Fixture',
    'directory': '/fixture',
    'createdAt': '2026-01-01T00:00:00Z',
    'updatedAt': '2026-01-02T00:00:00Z',
    'status': 'idle',
    'state': 'finished',
    'origin': 'terminal',
    'archived': archived,
    'errors': errors,
    if (warning != null) 'warning': warning,
  };
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (method == 'PATCH') {
      patches.add(Map.of(body!));
      archived = responseArchived ?? body['archived'] as bool;
      return row;
    }
    if (path == '/sessions') {
      queries.add(query);
      return (query['archived'] == '1') == archived ? [row] : [];
    }
    return row;
  }
}

void main() {
  final now = DateTime.utc(2026, 12, 6, 12);
  Lane lane({AgentBackendId backend = AgentBackendId.claude, int hours = 25}) =>
      Lane(
        id: backend == AgentBackendId.opencode
            ? 'fixture'
            : '${backend.name}:fixture',
        backend: backend,
        title: 'Fixture',
        directory: '/fixture',
        projectId: 'p',
        updatedAt: now.subtract(Duration(hours: hours)),
        origin: SessionOrigin.terminal,
        sessionState: AgentSessionState.finished,
      );

  test('cleanup eligibility and completed grouping thresholds protect live and user data', () {
    final old = lane();
    expect(
      cleanupEligible(
        old,
        const SessionFlags(),
        now,
        const Duration(hours: 24),
      ),
      isTrue,
    );
    for (final value in [
      old.copyWith(status: LaneStatus.busy),
      old.copyWith(terminalActive: true),
      old.copyWith(liveOnTerminal: true),
      old.copyWith(liveOnTerminal: true, sessionState: AgentSessionState.idle),
      old.copyWith(sessionState: AgentSessionState.waiting),
      old.copyWith(pendingPermission: 1),
    ]) {
      expect(
        cleanupEligible(
          value,
          const SessionFlags(),
          now,
          const Duration(hours: 24),
        ),
        isFalse,
      );
    }
    expect(
      cleanupEligible(
        old,
        const SessionFlags(pinned: true),
        now,
        const Duration(hours: 24),
      ),
      isFalse,
    );
    expect(
      cleanupEligible(
        old,
        const SessionFlags(),
        now,
        const Duration(hours: 24),
        hasOutbox: true,
      ),
      isFalse,
    );
    expect(
      cleanupEligible(
        old,
        const SessionFlags(),
        now,
        const Duration(hours: 24),
        opened: true,
      ),
      isFalse,
    );
    expect(
      cleanupEligible(
        lane(hours: 23),
        const SessionFlags(),
        now,
        const Duration(hours: 24),
      ),
      isFalse,
    );
    expect(isCompletedSession(old, const SessionFlags(), now), isTrue);
    expect(
      isCompletedSession(
        old.copyWith(origin: SessionOrigin.app),
        const SessionFlags(),
        now,
      ),
      isFalse,
    );
    expect(
      isCompletedSession(old, const SessionFlags(), now, completedAfter: null),
      isFalse,
    );
    expect(
      isCompletedSession(
        lane(hours: 7),
        const SessionFlags(),
        now,
        completedAfter: const Duration(hours: 6),
      ),
      isTrue,
    );
    expect(
      sessionProjectLabel('/repo/remote-cli/.worktrees/001/app'),
      'remote-cli',
    );
    expect(sessionProjectLabel('/repo/plain/'), 'plain');
    expect(sessionProjectLabel('/'), '/');
  });

  test('bridge archive lists and restores server flags; old bridge capability stays local', () async {
    final wire = _ArchiveWire();
    addTearDown(wire.close);
    final client = BridgeSessionClient(
      wire,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({
        'id': 'claude',
        'installed': true,
        'capabilities': {'archive': true, 'sessions': true},
      }),
    );
    expect(await client.supportsSessionArchive(), isTrue);
    final archived = await client.updateSession(
      'claude:a:fixture',
      directory: '/fixture',
      archivedAt: now,
    );
    expect(archived.archivedAt, isNotNull);
    client.beginRefresh();
    expect((await client.sessions('')).single.archivedAt, isNotNull);
    expect(wire.queries.any((query) => query['archived'] == '1'), isTrue);
    final restored = await client.updateSession(
      'claude:a:fixture',
      directory: '/fixture',
      restore: true,
    );
    expect(restored.archivedAt, isNull);
    expect(
      isSessionArchived(
        lane().copyWith(remoteArchived: false),
        const SessionFlags(archived: true),
      ),
      isFalse,
    );
    final legacy = BridgeSessionClient(
      wire,
      AgentBackendId.antigravity,
      BridgeBackendInfo.fromJson({'id': 'antigravity', 'installed': true}),
    );
    expect(await legacy.supportsSessionArchive(), isFalse);
  });

  test(
    'archive errors are failures; empty errors keep the old result',
    () async {
      final wire = _ArchiveWire();
      addTearDown(wire.close);
      final client = BridgeSessionClient(
        wire,
        AgentBackendId.claude,
        BridgeBackendInfo.fromJson({
          'id': 'claude',
          'installed': true,
          'capabilities': {'archive': true, 'sessions': true},
        }),
      );
      expect((await client.sessions('')).single.archivedAt, isNull);
      wire.errors = [
        {
          'backend': 'codex',
          'id': 'child',
          'code': 'codex_protocol_unsupported',
          'message': 'Giao thức Codex chưa được hỗ trợ',
        },
      ];
      await expectLater(
        client.updateSession(
          'claude:a:fixture',
          directory: '/fixture',
          archivedAt: now,
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('child'),
              contains('Codex'),
              contains('chưa được hỗ trợ'),
            ),
          ),
        ),
      );
      expect((await client.sessions('')).single.archivedAt, isNotNull);
      wire.errors = [];
      final archived = await client.updateSession(
        'claude:a:fixture',
        directory: '/fixture',
        archivedAt: now,
      );
      expect(archived.archivedAt, isNotNull);
    },
  );

  for (final backend in AgentBackendId.values) {
    test(
      'manual tree archive uses shared bridge for ${backend.name}',
      () async {
        final wire = _ArchiveWire(backend: backend)..forceCloseTree = true;
        addTearDown(wire.close);
        final native = FakeLaneClient();
        final adapter = BridgeSessionClient(
          wire,
          backend,
          BridgeBackendInfo.fromJson({
            'id': backend.name,
            'installed': true,
            'capabilities': {
              'archive': true,
              'sessions': true,
              'forceArchive': true,
              if (backend == AgentBackendId.codex)
                'protocol': 'app-server-v2-0.174.0',
            },
          }),
        );
        final shared = MultiAgentClient(
          opencode: native,
          backends: {if (backend != AgentBackendId.opencode) backend: adapter},
          bridge: wire,
        );
        final current = Lane(
          id: backend == AgentBackendId.opencode
              ? 'ses_fixture'
              : '${backend.name}:a:fixture',
          backend: backend,
          title: 'Fixture',
          directory: '/fixture',
          projectId: 'p',
          updatedAt: now,
          sessionState: AgentSessionState.finished,
        );
        final controller = _CleanupLanes(
          'mac',
          LaneState(lanes: {current.key: current}),
        );
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            laneClientProvider('mac').overrideWithValue(shared),
            allBackendLanesProvider('mac')
                .overrideWithValue(LaneState(lanes: {current.key: current})),
            lanesControllerProvider('mac').overrideWith(() => controller),
          ],
        );
        addTearDown(container.dispose);
        await container.read(sessionPreferencesProvider.future);
        final service = container.read(sessionCleanupProvider);
        final key = (serverId: 'mac', sessionId: current.key);
        SessionFlags flags() =>
            container.read(sessionPreferencesProvider).requireValue.flags(key);
        expect(await service.setArchived(key, current, true), isNull);
        expect(wire.patches, [
          {'archived': true},
        ]);
        expect(controller.archives, isEmpty);
        wire.warning = 'process_not_identified';
        expect(
          await service.setArchived(key, current, true),
          contains('Đã lưu trữ'),
        );
        wire.errors = [
          {
            'backend': 'codex',
            'id': 'child',
            'code': 'codex_protocol_unsupported',
            'message': 'Giao thức Codex chưa được hỗ trợ',
          },
        ];
        await container
            .read(sessionPreferencesProvider.notifier)
            .setFlags(key, archived: true);
        controller.bridgeUpdates.clear();
        await expectLater(
          service.setArchived(key, current, true),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              allOf(contains('child'), contains('Codex')),
            ),
          ),
        );
        expect(controller.bridgeUpdates.single.archivedAt, isNotNull);
        expect(flags().archived, isFalse);
        for (final archived in [false, true]) {
          wire.responseArchived = archived;
          await container
              .read(sessionPreferencesProvider.notifier)
              .setFlags(key, archived: true);
          controller.bridgeUpdates.clear();
          await expectLater(
            service.forceArchive(key, current),
            throwsA(isA<StateError>()),
          );
          expect(wire.patches.last, {'archived': true, 'force': true});
          expect(controller.archives, isEmpty);
          expect(
            controller.bridgeUpdates.single.archivedAt,
            archived ? isNotNull : isNull,
          );
          expect(flags().archived, isFalse);
        }
      },
    );
  }

  test('grouping settings persist per server', () async {
    final store = FakeSecureStore();
    final first = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    await first.read(cleanupSettingsProvider.notifier).setHours('mac', 6);
    first.dispose();
    final restored = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(restored.dispose);
    expect((await restored.read(cleanupSettingsProvider.future))['mac'], 6);
  });

  testWidgets(
    'cleanup preview archives then undo restores and old opencode is skipped',
    (tester) async {
      final old = lane(
        backend: AgentBackendId.opencode,
      ).copyWith(updatedAt: DateTime.now().subtract(const Duration(days: 4)));
      final controller = _CleanupLanes('mac', LaneState(lanes: {old.key: old}));
      final client = FakeLaneClient();
      client.sessionLists[old.directory] = [
        OpencodeSession(
          id: old.id,
          directory: old.directory,
          updatedAt: old.updatedAt,
        ),
      ];
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(
            () => FakeConnectionManager({
              'mac': const ServerConnection(status: ConnectionStatus.ready),
            }),
          ),
          laneClientProvider('mac').overrideWithValue(client),
          lanesControllerProvider('mac').overrideWith(() => controller),
          outboxControllerProvider('mac')
              .overrideWith(() => _LoadedOutbox('mac')),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(serverRepositoryProvider.notifier)
          .save(testServer(id: 'mac'), secret: testPasswordSecret);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: CleanupScreen(initialServerId: 'mac')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('1 phiên có thể lưu trữ trong danh sách đã tải'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('cleanup-archive')));
      await tester.pumpAndSettle();
      expect(controller.archives, [true]);
      await tester.ensureVisible(find.text('Hoàn tác lưu trữ 1 phiên'));
      await tester.tap(find.text('Hoàn tác lưu trữ 1 phiên'));
      await tester.pumpAndSettle();
      expect(controller.archives, [true, false]);
      client.archiveSupported = false;
      await expectLater(
        container
            .read(sessionCleanupProvider)
            .setArchived(
              (serverId: 'mac', sessionId: old.key),
              old,
              true,
              bulk: true,
            ),
        throwsStateError,
      );
      expect(controller.archives.length, 2);
    },
  );

  testWidgets(
    'disk groups show bytes, protected items disabled, confirmation and actual result',
    (tester) async {
      List<DiskCleanupItem>? deleted;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: DiskCleanupPanel(
                items: const [
                  DiskCleanupItem(
                    id: 'job',
                    sessionId: 'fixture',
                    kind: 'jobsTmp',
                    bytes: 2048,
                  ),
                  DiskCleanupItem(
                    id: 'busy',
                    sessionId: 'busy',
                    kind: 'sessionChildren',
                    bytes: 1024,
                    protectedReason: 'Phiên đang chạy.',
                  ),
                  DiskCleanupItem(
                    id: 'transcript',
                    sessionId: 'fixture',
                    kind: 'transcript',
                    bytes: 100,
                  ),
                ],
                onDelete: (items) async {
                  deleted = items;
                  return {
                    'deletedCount': 1,
                    'freedBytes': 2048,
                    'freeBytesAfter': 4096,
                    'results': [
                      {
                        'id': 'job',
                        'deleted': true,
                        'freedBytes': 2048,
                        'error': null,
                      },
                    ],
                  };
                },
              ),
            ),
          ),
        ),
      );
      expect(find.text('Tạo phẩm job (jobs/*/tmp)'), findsOneWidget);
      final busy = tester.widget<CheckboxListTile>(
        find.byKey(const ValueKey('disk-item-busy')),
      );
      expect(busy.onChanged, isNull);
      await tester.ensureVisible(find.byKey(const ValueKey('disk-delete')));
      await tester.tap(find.byKey(const ValueKey('disk-delete')));
      await tester.pumpAndSettle();
      expect(find.text('Xoá vĩnh viễn 1 mục?'), findsOneWidget);
      expect(find.textContaining('2.0 KB. Xoá thật'), findsOneWidget);
      expect(find.textContaining('không thể hoàn tác'), findsOneWidget);
      await tester.tap(find.text('Xoá vĩnh viễn'));
      await tester.pumpAndSettle();
      expect(deleted!.map((item) => item.id), ['job']);
      expect(find.textContaining('đã giải phóng 2.0 KB'), findsOneWidget);
    },
  );
}
