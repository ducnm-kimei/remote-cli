import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/handoff/account_handoff_controller.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_bridge.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/sheet_test_support.dart';

const _id = 'claude:${FakeBridge.sessionId}';

class _GoldenAccountHandoff extends AccountHandoffController {
  _GoldenAccountHandoff() : super((serverId: 'server', sessionId: _id));
  @override
  AccountHandoffSnapshot build() => AccountHandoffSnapshot(
    source: BridgeSession.fromJson({
      'id': FakeBridge.sessionId,
      'backend': 'claude',
      'title': 'Rà soát đăng nhập',
      'directory': FakeBridge.directory,
      'status': 'busy',
      'createdAt': '2026-12-05T10:00:00Z',
      'updatedAt': '2026-12-05T10:02:00Z',
      'account': 'claude1',
      'accountLabel': 'claude1',
    }),
  );
}

class _GoldenBridgeWire extends RcBridgeClient {
  _GoldenBridgeWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  @override
  Stream<BridgeEvent> get events => const Stream.empty();
}

class _FixtureClient extends BridgeSessionClient {
  _FixtureClient(this.history)
    : super(
        _GoldenBridgeWire(),
        AgentBackendId.claude,
        BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
      );
  final List<Map<String, dynamic>> history;
  @override
  Future<BridgeSession> refreshSession(String id) async =>
      BridgeSession.fromJson({
        'id': FakeBridge.sessionId,
        'backend': 'claude',
        'title': 'Rà soát đăng nhập',
        'directory': FakeBridge.directory,
        'status': 'busy',
        'createdAt': '2026-12-05T10:00:00Z',
        'updatedAt': '2026-12-05T10:02:00Z',
      });
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async => MessagePage(
    messages: [
      for (final row in history)
        normalizeMessage(BridgeMessage.fromJson(row), sessionId, history: true),
    ],
    limit: null,
  );
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {_id: const OpencodeSessionStatus(type: 'busy')};
  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => [
    PermissionRequest(
      id: 'claude:permission-1',
      sessionId: _id,
      permission: 'Read',
      patterns: const ['/home/user/project/sample.txt'],
    ),
  ];
}

void main() {
  setUpAll(loadSheetTestFonts);
  testWidgets(
    'Claude history has collapsed activity, permission card and supported controls',
    (tester) async {
      usePhoneViewport(tester);
      tester.view.physicalSize = const Size(430, 1100);
      final history = await tester.runAsync(claudeBridgeFixture);
      // This scenario has a completed answer before the pending permission.
      // The adapter requires original completion evidence from the bridge.
      history!.last.addAll({
        'completedAt': history.last['createdAt'],
        'turnComplete': true,
        'finish': 'end_turn',
      });
      final client = _FixtureClient(history);
      final lane = Lane(
        id: _id,
        backend: AgentBackendId.claude,
        title: 'Rà soát đăng nhập',
        directory: FakeBridge.directory,
        projectId: 'bridge:${FakeBridge.directory}',
        updatedAt: DateTime.utc(2026, 12, 5, 10, 2),
        status: LaneStatus.busy,
        pendingPermission: 1,
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          accountHandoffProvider((serverId: 'server', sessionId: _id))
              .overrideWith(_GoldenAccountHandoff.new),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(
            () => FakeLanesController('server', LaneState(lanes: {_id: lane})),
          ),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(client.bridge.close);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: SheetTestApp(
            home: ChatScreen(serverId: 'server', lane: lane),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => precacheImage(
          AssetImage(AgentBackendId.claude.asset!),
          tester.element(find.byType(ChatScreen)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ActivityBlockView), findsAtLeastNWidgets(1));
      expect(find.byType(ActivityStep), findsNothing);
      expect(find.byType(PermissionCard), findsOneWidget);
      expect(
        find.text(
          'Chưa tự duyệt: Auto access và Auto merge đang tắt cho session này',
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('Chọn agent'), findsNothing);
      expect(find.byTooltip('Chọn model'), findsOneWidget);
      expect(find.text('Claude · claude1'), findsOneWidget);
      await expectLater(
        find.byKey(const ValueKey('sheet-test-capture')),
        matchesGoldenFile('goldens/claude_bridge_permission.png'),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
