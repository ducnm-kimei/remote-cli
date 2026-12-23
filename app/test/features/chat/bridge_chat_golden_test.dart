import 'dart:async';
import 'dart:io';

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
import 'package:remote_cli/features/handoff/account_handoff_widgets.dart';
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

  final evaluations = <Map<String, dynamic>>[];
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    expect(method, 'POST');
    expect(path, '/automation/evaluate');
    evaluations.add(body!);
    return {
      'handled': false,
      'reason': 'Auto access và Auto merge đang tắt cho session này',
    };
  }
}

class _FixtureClient extends BridgeSessionClient {
  _FixtureClient(
    this.history, {
    this.busy = true,
    bool compactSupported = false,
  }) : super(
         _GoldenBridgeWire(),
         AgentBackendId.claude,
         BridgeBackendInfo.fromJson({
           'id': 'claude',
           'installed': true,
           if (compactSupported)
             'capabilities': {
               'sessions': true,
               'history': true,
               'prompt': true,
               'interrupt': true,
               'permissions': true,
               'models': true,
               'compact': true,
             },
         }),
       );
  final List<Map<String, dynamic>> history;
  final bool busy;
  int compactions = 0;
  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => [];
  @override
  Future<ContextCompactionOutcome> compactSession(
    String sessionId, {
    required String directory,
    ChatModel? model,
  }) async {
    compactions++;
    return ContextCompactionOutcome.completed;
  }

  @override
  Future<BridgeSession> refreshSession(String id) async =>
      BridgeSession.fromJson({
        'id': FakeBridge.sessionId,
        'backend': 'claude',
        'title': 'Rà soát đăng nhập',
        'directory': FakeBridge.directory,
        'status': busy ? 'busy' : 'idle',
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
  }) async => {_id: OpencodeSessionStatus(type: busy ? 'busy' : 'idle')};
  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => [
    if (busy)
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
    'Claude measured context shows its budget warning and opens the handoff chooser',
    (tester) async {
      usePhoneViewport(tester);
      final history = await tester.runAsync(claudeBridgeFixture);
      history!.last['tokens'] = {
        'input': 2,
        'output': 8,
        'reasoning': 0,
        'cache': {'read': 150000, 'write': 222},
      };
      final client = _FixtureClient(
        history,
        busy: false,
        compactSupported: true,
      );
      final lane = Lane(
        id: _id,
        backend: AgentBackendId.claude,
        title: 'Rà soát đăng nhập',
        directory: FakeBridge.directory,
        projectId: 'bridge:${FakeBridge.directory}',
        updatedAt: DateTime.utc(2026, 12, 5, 10, 2),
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
            home: ChatScreen(
              serverId: 'server',
              lane: lane,
              now: DateTime.utc(2026, 12, 6),
              timeZoneOffset: Duration.zero,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('context-meter')), findsOneWidget);
      expect(client.compactions, 0);
      expect(
        find.byKey(const ValueKey('context-warning-badge')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('context-budget-warning')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('context-meter')));
      await tester.pumpAndSettle();
      expect(find.text('Context của lane'), findsOneWidget);
      expect(find.byKey(const ValueKey('compact-context')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('compact-context')));
      await tester.pumpAndSettle();
      expect(client.compactions, 1);
      await tester.tap(find.byKey(const ValueKey('context-meter')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chuyển tài khoản/CLI…'));
      await tester.pumpAndSettle();
      expect(find.byType(AccountHandoffChoices), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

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
            home: ChatScreen(
              serverId: 'server',
              lane: lane,
              now: DateTime.utc(2026, 12, 6),
              timeZoneOffset: Duration.zero,
            ),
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
      expect(find.byKey(const ValueKey('chat-reload')), findsNothing);
      expect(find.textContaining('GET /question:'), findsNothing);
      expect((client.bridge as _GoldenBridgeWire).evaluations, [
        {
          'session': {'backend': 'claude', 'id': FakeBridge.sessionId},
          'tool': 'Read',
          'input': <String, dynamic>{},
        },
      ]);
      expect(
        find.text(
          'Chưa tự duyệt: Auto access và Auto merge đang tắt cho session này',
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('Chọn agent'), findsNothing);
      expect(find.byTooltip('Chọn model'), findsOneWidget);
      expect(find.byKey(const ValueKey('context-meter')), findsNothing);
      expect(find.text('Claude · claude1'), findsOneWidget);
      await expectLater(
        find.byKey(const ValueKey('sheet-test-capture')),
        matchesGoldenFile('goldens/claude_bridge_permission.png'),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
