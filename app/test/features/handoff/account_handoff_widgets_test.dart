import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/handoff/account_handoff_controller.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/handoff/account_handoff_widgets.dart';
import 'package:remote_cli/features/handoff/handoff_transcript.dart';
import 'package:remote_cli/features/handoff/handoff_widgets.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'fake_account_handoff.dart';

const accountChatKey = (serverId: 'server', sessionId: 'claude:source');

class AccountHandoffSnapshotFixture extends AccountHandoffController {
  AccountHandoffSnapshotFixture(this.snapshot, this.wire)
    : super(accountChatKey);
  final AccountHandoffSnapshot snapshot;
  final AccountHandoffWire wire;
  @override
  AccountHandoffSnapshot build() => snapshot;
  @override
  AccountHandoffWire get bridge => wire;
  @override
  Future<void> refresh() async {}
}

class AccountHandoffChatFixture extends ChatController {
  AccountHandoffChatFixture({this.waiting = false}) : super(accountChatKey);
  final bool waiting;
  @override
  ChatState build() => ChatState(
    sessionId: key.sessionId,
    connected: true,
    requests: waiting
        ? [
            PermissionRequest(
              id: 'p',
              sessionId: key.sessionId,
              permission: 'bash',
            ),
          ]
        : [],
  );
}

void main() {
  late AccountHandoffWire wire;
  final reset = DateTime.now().toUtc().add(const Duration(hours: 2));
  setUp(() {
    wire = AccountHandoffWire();
  });
  tearDown(() async {
    await wire.bus.close();
    await wire.close();
  });

  AccountHandoffSnapshot snapshot({bool blocked = false}) {
    final accounts = [
      for (final row in wire.accountsFixture)
        BridgeAccount.fromJson({
          ...row,
          if (row['id'] == 'claude1' || blocked)
            'limit': {'blocked': true, 'until': reset.toIso8601String()},
        }),
      BridgeAccount.fromJson({
        'id': 'missing',
        'label': 'Chưa đăng nhập',
        'configDir': '/fixture/missing',
        'loggedIn': false,
      }),
    ];
    return AccountHandoffSnapshot(
      source: BridgeSession.fromJson({
        ...wire.rows['source']!,
        'error': {'code': 'usage_limit', 'resetsAt': reset.toIso8601String()},
      }),
      accounts: accounts,
      targets: handoffTargets(
        accounts: accounts,
        otherBackends: const [
          HandoffTarget(
            backend: AgentBackendId.opencode,
            label: 'opencode',
            model: accountHandoffModel,
          ),
        ],
        visited: {},
        sourceIdentity: 'claude:claude1',
        now: DateTime.now(),
      ),
    );
  }

  Future<ProviderContainer> show(
    WidgetTester tester,
    AccountHandoffSnapshot data, {
    bool waiting = false,
  }) async {
    final lane = Lane(
      id: 'claude:source',
      title: 'Task',
      directory: '/project',
      projectId: 'project',
      backend: AgentBackendId.claude,
      updatedAt: DateTime.now(),
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(
          accountHandoffClient(wire, AccountHandoffNativeClient(wire)),
        ),
        lanesControllerProvider('server').overrideWith(
          () =>
              FakeLanesController('server', LaneState(lanes: {lane.id: lane})),
        ),
        accountHandoffProvider(accountChatKey)
            .overrideWith(() => AccountHandoffSnapshotFixture(data, wire)),
        chatControllerProvider(accountChatKey)
            .overrideWith(() => AccountHandoffChatFixture(waiting: waiting)),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: AccountHandoffChoices(chatKey: accountChatKey),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  testWidgets(
    'usage limit shows current account/local reset, target backend/model and provider notice',
    (tester) async {
      await show(tester, snapshot());
      expect(find.text('claude1 đang bị khoá'), findsOneWidget);
      expect(
        find.text('Reset lúc ${handoffTime(reset)} (giờ địa phương)'),
        findsOneWidget,
      );
      expect(find.text('Chưa đăng nhập'), findsNothing);
      expect(
        find.byKey(const ValueKey('handoff-target-claude:claude2')),
        findsOneWidget,
      );
      expect(find.textContaining('claude/sonnet'), findsOneWidget);
      expect(find.textContaining('paid/recent-model'), findsOneWidget);
      expect(find.textContaining('Ngữ cảnh code sẽ gửi sang'), findsOneWidget);
      expect(find.textContaining('10.000 token'), findsWidgets);
      await tester.tap(find.byType(DropdownButton<HandoffDepth>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(HandoffDepth.lite.description).last);
      await tester.pumpAndSettle();
      expect(find.textContaining('5.000 token'), findsWidgets);
    },
  );
  testWidgets(
    'all Claude accounts blocked disables them and keeps another CLI plus wait reset',
    (tester) async {
      await show(tester, snapshot(blocked: true));
      expect(
        find.textContaining('Tất cả tài khoản Claude đã hết limit'),
        findsOneWidget,
      );
      final target = tester.widget<ListTile>(
        find.byKey(const ValueKey('handoff-target-claude:claude2')),
      );
      expect(target.enabled, isFalse);
      expect(target.onTap, isNull);
      expect(
        find.textContaining('limit đến ${handoffTime(reset)}'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<ListTile>(
              find.byKey(const ValueKey('handoff-target-opencode:')),
            )
            .enabled,
        isTrue,
      );
      expect(find.text('Chờ reset rồi tự tiếp tục'), findsOneWidget);
    },
  );
  testWidgets(
    'pending permission disables every transfer with explicit reason',
    (tester) async {
      await show(tester, snapshot(), waiting: true);
      expect(
        find.text('Đang chờ quyền/câu hỏi. Hãy trả lời trước khi chuyển.'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<ListTile>(
              find.byKey(const ValueKey('handoff-target-claude:claude2')),
            )
            .onTap,
        isNull,
      );
      expect(wire.creates, 0);
    },
  );
  testWidgets(
    'reset action posts once, displays scheduled time and can cancel',
    (tester) async {
      await show(tester, snapshot());
      final wait = find.text('Chờ reset rồi tự tiếp tục');
      await tester.ensureVisible(wait);
      await tester.tap(wait);
      await tester.pumpAndSettle();
      expect(wire.resumePosts, 1);
      expect(
        find.text('Sẽ tiếp tục lúc ${handoffTime(reset)}'),
        findsOneWidget,
      );
      final body = wire.bodies['/sessions/source/resume-at']!.single;
      expect(body['prompt'], resetContinuationPrompt);
      expect(DateTime.parse(body['at'] as String), reset);
      final cancel = find.text('Huỷ chờ reset');
      await tester.ensureVisible(cancel);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(find.text('Chờ reset rồi tự tiếp tục'), findsOneWidget);
      expect(wire.calls, contains('DELETE /sessions/source/resume-at'));
      expect(wire.resumePosts, 1);
    },
  );
  testWidgets(
    'new handoff message stays collapsed; acknowledgement starts open and Stop is immediate',
    (tester) async {
      const prompt =
          'Bạn đang TIẾP TỤC công việc dở từ phiên trước (source)\n## Bản tóm tắt\nlong body';
      final messages = [
        ChatMessage(
          info: MessageInfo(id: 'handoff', sessionId: 'dest', role: 'user'),
          parts: [
            ChatPart({'type': 'text', 'text': prompt}),
          ],
        ),
        ChatMessage(
          info: MessageInfo(id: 'agent', sessionId: 'dest', role: 'assistant'),
          parts: [
            ChatPart({
              'type': 'text',
              'text': 'XÁC NHẬN HIỂU\nSẽ kiểm tra file và làm tiếp.',
            }),
          ],
        ),
      ];
      expect(isHandoffMessage(messages.first), isTrue);
      final acknowledgement = handoffAcknowledgement(messages)!;
      var stopped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const HandoffContextCard(text: prompt),
                HandoffAcknowledgementCard(
                  text: acknowledgement,
                  onStop: () => stopped = true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(prompt), findsNothing);
      expect(find.text('📋 Bản bàn giao'), findsOneWidget);
      expect(find.text(acknowledgement), findsOneWidget);
      await tester.tap(find.text('Dừng'));
      expect(stopped, isTrue);
      await tester.tap(find.text('XÁC NHẬN HIỂU'));
      await tester.pumpAndSettle();
      expect(find.text(acknowledgement), findsNothing);
    },
  );
  test('visited and locked destinations cannot be selected; expired limit becomes available', () {
    final accounts = snapshot(blocked: true).accounts;
    final targets = handoffTargets(
      accounts: accounts,
      otherBackends: const [],
      visited: {'claude:claude2'},
      sourceIdentity: 'claude:claude1',
      now: reset.add(const Duration(minutes: 1)),
    );
    expect(targets.single.enabled, isFalse);
    expect(targets.single.disabledReason, contains('Đã đi qua'));
    expect(
      handoffTargets(
        accounts: accounts,
        otherBackends: const [],
        visited: {},
        sourceIdentity: 'claude:claude1',
        now: reset.add(const Duration(minutes: 1)),
      ).single.enabled,
      isTrue,
    );
  });
  test('both usage-limit API forms are recognized while network and authentication errors stay distinct', () {
    for (final error in [
      {'code': 'usage_limit'},
      {'apiError': 'usage_limit_reached'},
      {
        'error': 'rate_limit',
        'apiErrorParams': {
          'rate_limit_info': {'status': 'rejected'},
        },
      },
      {'code': 'rate_limit', 'message': "You've hit your 5-hour limit"},
    ]) {
      expect(isHandoffUsageLimit(error), isTrue);
    }
    for (final error in [
      {'code': 'auth_required'},
      {'code': 'connection_failed'},
      {'code': 'rate_limit'},
      {
        'error': 'rate_limit',
        'apiErrorParams': {
          'rate_limit_info': {'status': 'allowed_warning'},
        },
      },
    ]) {
      expect(isHandoffUsageLimit(error), isFalse);
    }
  });
}
