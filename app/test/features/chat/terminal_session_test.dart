import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _MetadataBridge extends RcBridgeClient {
  _MetadataBridge()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  bool? live = true;
  String state = 'running';
  String status = 'active';
  int reads = 0;
  int sessionLists = 0;
  final confirmed = <bool>[];
  final history = <BridgeMessage>[];
  BridgeSession get row => BridgeSession.fromJson({
    'id': 'native',
    'backend': 'claude',
    'directory': '/project',
    'title': 'Fixture',
    'createdAt': '2026-12-06T00:00:00Z',
    'updatedAt': '2026-12-06T00:00:00Z',
    'status': status,
    if (live != null) ...{
      'origin': 'terminal',
      'state': state,
      'liveOnTerminal': live,
      'liveKind': 'interactive',
      if (state == 'waiting') 'waitingFor': 'Duyệt tác vụ',
    },
  });
  @override
  Future<BridgeSession> session(String id) async => row;
  @override
  Future<BridgeSessionPage> sessionPage({
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
    bool archived = false,
  }) async {
    sessionLists++;
    return BridgeSessionPage([row], null);
  }

  @override
  Future<List<BridgeMessage>> messages(
    String sessionId, {
    int limit = 100,
    String? before,
  }) async {
    reads++;
    return List.of(history);
  }

  @override
  Future<List<BridgePermission>> permissions() async => [];
  @override
  Future<BridgePromptReceipt> prompt(
    String sessionId, {
    required String id,
    required String text,
    List<BridgeAttachment> attachments = const [],
    String? model,
    bool confirmActive = false,
  }) async {
    confirmed.add(confirmActive);
    return BridgePromptReceipt.fromJson({
      'id': id,
      'accepted': true,
      'duplicate': false,
    });
  }
}

BridgeSessionClient _client(_MetadataBridge bridge) => BridgeSessionClient(
  bridge,
  AgentBackendId.claude,
  BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
);

Lane _lane(BridgeSessionClient client, _MetadataBridge bridge) => laneSnapshot(
  projects: const [],
  sessions: [client.normalizeSession(bridge.row)],
  statuses: {'claude:native': OpencodeSessionStatus(type: bridge.status)},
  permissions: const [],
  questions: const [],
  previous: LaneState(),
).lanes['claude:native']!;

void main() {
  test('live idle does not count as running, waiting counts separately, old bridge keeps defaults', () async {
    final bridge = _MetadataBridge();
    final client = _client(bridge);
    expect(_lane(client, bridge).countsAsRunning, isTrue);
    bridge.state = 'waiting';
    final waiting = _lane(client, bridge);
    expect(waiting.isWaiting, isTrue);
    expect(waiting.waitingFor, 'Duyệt tác vụ');
    expect(waiting.countsAsRunning, isFalse);
    for (final state in ['idle', 'finished', 'stopped']) {
      bridge.state = state;
      bridge.status = 'idle';
      expect(_lane(client, bridge).countsAsRunning, isFalse);
    }
    bridge.live = null;
    bridge.status = 'active';
    final old = _lane(client, bridge);
    expect(old.liveOnTerminal, isNull);
    expect(old.sessionState, isNull);
    expect(old.terminalActive, isTrue);
    await bridge.close();
  });

  test('live idle still requires confirmation, finished session and old server retain send behavior', () async {
    final bridge = _MetadataBridge()
      ..state = 'idle'
      ..status = 'idle';
    final client = _client(bridge);
    client.normalizeSession(bridge.row);
    var confirmations = 0;
    client.confirmActiveSend = (_) async {
      confirmations++;
      return false;
    };
    await expectLater(
      client.promptAsync(
        'claude:native',
        directory: '/project',
        text: 'fixture',
      ),
      throwsA(isA<OpencodeHttpException>()),
    );
    expect(confirmations, 1);
    expect(bridge.confirmed, isEmpty);
    client.confirmActiveSend = (_) async => true;
    await client.promptAsync(
      'claude:native',
      directory: '/project',
      text: 'fixture',
    );
    expect(bridge.confirmed, [true]);
    bridge.live = false;
    bridge.state = 'finished';
    client.normalizeSession(bridge.row);
    await client.promptAsync(
      'claude:native',
      directory: '/project',
      text: 'fixture',
    );
    expect(bridge.confirmed, [true, false]);
    bridge.live = null;
    bridge.status = 'active';
    client.normalizeSession(bridge.row);
    await client.promptAsync(
      'claude:native',
      directory: '/project',
      text: 'fixture',
    );
    expect(bridge.confirmed.last, isTrue);
    await bridge.close();
  });

  testWidgets(
    'live chat banner polls history every 4s, updates text, stops after exit and navigation',
    (tester) async {
      final bridge = _MetadataBridge();
      final client = _client(bridge);
      final lane = _lane(client, bridge);
      final lanes = FakeLanesController(
        'server',
        LaneState(lanes: {lane.id: lane}),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(() => lanes),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(bridge.close);
      const key = (serverId: 'server', sessionId: 'claude:native');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: ChatScreen(serverId: 'server', lane: lane),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Phiên đang chạy ở terminal — chỉ xem'), findsOneWidget);
      final reads = bridge.reads;
      bridge.history.add(
        BridgeMessage.fromJson({
          'id': 'new',
          'role': 'assistant',
          'createdAt': '2026-12-06T00:00:01Z',
          'parts': [
            {'id': 'text', 'type': 'text', 'text': 'Tin mới từ terminal'},
          ],
        }),
      );
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(bridge.reads, reads + 1);
      expect(
        container.read(chatControllerProvider(key)).messages.last.text,
        'Tin mới từ terminal',
      );
      expect(container.read(chatControllerProvider(key)).loading, isFalse);
      bridge.live = false;
      bridge.status = 'idle';
      bridge.state = 'finished';
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(find.byKey(const ValueKey('terminal-live-banner')), findsNothing);
      final stopped = bridge.reads;
      await tester.pump(const Duration(seconds: 20));
      expect(bridge.reads, stopped);
      expect(bridge.sessionLists, 0);
      bridge.live = true;
      await container
          .read(chatControllerProvider(key).notifier)
          .refresh(silent: true);
      await tester.pump();
      final beforeLeaving = bridge.reads;
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await tester.pump(const Duration(seconds: 20));
      expect(bridge.reads, beforeLeaving);
    },
  );
}
