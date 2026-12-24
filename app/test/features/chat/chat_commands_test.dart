import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_commands.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/shell/session_selection.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _DormantTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}

class _NoCompactClient extends FakeChatClient {
  @override
  bool get supportsContextCompaction => false;
  @override
  String? get contextCompactionUnavailableReason => 'Chưa hỗ trợ nén.';
}

LaneState _laneState() => LaneState(
  projects: [OpencodeProject(id: 'p', worktree: '/project')],
  lanes: {chatLane.id: chatLane},
);

ProviderContainer _container(
  FakeChatClient client,
  FakeLanesController lanes,
) => ProviderContainer(
  overrides: [
    secureStoreProvider.overrideWithValue(FakeSecureStore()),
    outboxTimerProvider.overrideWithValue((_, _) => _DormantTimer()),
    laneClientProvider('server').overrideWithValue(client),
    lanesControllerProvider('server').overrideWith(() => lanes),
  ],
);

Future<void> _show(
  WidgetTester tester,
  ProviderContainer container, {
  Size size = const Size(900, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: IosTheme.material(Brightness.light),
        home: ChatScreen(serverId: 'server', lane: chatLane),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _sendText(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(const ValueKey('chat-input')), text);
  await tester.pump();
  final send = find.byKey(const ValueKey('chat-send'));
  final busySend = find.byKey(const ValueKey('chat-send-busy'));
  await tester.tap(send.evaluate().isNotEmpty ? send : busySend);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('parseChatCommand', () {
    test('recognizes /compact with optional instructions', () {
      expect(parseChatCommand('/compact')?.command, ChatCommand.compact);
      expect(parseChatCommand('  /compact  ')?.instructions, '');
      final parsed = parseChatCommand('/COMPACT tóm tắt ngắn');
      expect(parsed?.command, ChatCommand.compact);
      expect(parsed?.instructions, 'tóm tắt ngắn');
    });

    test('recognizes /clear case-insensitively', () {
      expect(parseChatCommand('/clear')?.command, ChatCommand.clear);
      expect(parseChatCommand(' /Clear ')?.command, ChatCommand.clear);
    });

    test('rejects near misses and non-message forms', () {
      expect(parseChatCommand('/compactx'), isNull);
      expect(parseChatCommand('xin /clear'), isNull);
      expect(parseChatCommand('/clear now'), isNull);
      expect(parseChatCommand('/compact\nhướng dẫn'), isNull);
      expect(parseChatCommand('/compact\n/clear'), isNull);
      expect(parseChatCommand('```\n/clear\n```'), isNull);
    });

    test('rejects commands with attachments', () {
      expect(parseChatCommand('/compact', hasAttachments: true), isNull);
      expect(parseChatCommand('/clear', hasAttachments: true), isNull);
    });
  });

  group('chat commands in composer', () {
    testWidgets('/compact compacts in place without sending the text', (
      tester,
    ) async {
      final client = FakeChatClient();
      final container = _container(
        client,
        FakeLanesController('server', _laneState()),
      );
      addTearDown(container.dispose);
      await _show(tester, container);

      await _sendText(tester, '/compact');

      expect(client.compactions, 1);
      expect(client.prompts, isEmpty);
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '');
    });

    testWidgets('/compact reports a queued terminal compaction', (
      tester,
    ) async {
      final client = FakeChatClient()
        ..compactionOutcome = ContextCompactionOutcome.queued;
      final container = _container(
        client,
        FakeLanesController('server', _laneState()),
      );
      addTearDown(container.dispose);
      await _show(tester, container);

      await _sendText(tester, '/compact');

      expect(client.compactions, 1);
      expect(
        find.text('Đã xếp lệnh nén, terminal sẽ chạy khi rảnh.'),
        findsOneWidget,
      );
    });

    testWidgets('/compactx is sent as a normal message', (tester) async {
      final client = FakeChatClient();
      final container = _container(
        client,
        FakeLanesController('server', _laneState()),
      );
      addTearDown(container.dispose);
      await _show(tester, container);

      await _sendText(tester, '/compactx');

      expect(client.compactions, 0);
      expect(client.prompts.single['text'], '/compactx');
    });

    testWidgets('unsupported backend keeps /compact in the composer', (
      tester,
    ) async {
      final client = _NoCompactClient();
      final container = _container(
        client,
        FakeLanesController('server', _laneState()),
      );
      addTearDown(container.dispose);
      await _show(tester, container);

      await _sendText(tester, '/compact');

      expect(client.compactions, 0);
      expect(client.prompts, isEmpty);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('chat-input')),
      );
      expect(field.controller?.text, '/compact');
      expect(
        container.read(chatPreferencesProvider(chatKey)).draft,
        '/compact',
      );
      expect(find.text('Chưa hỗ trợ nén.'), findsOneWidget);
    });

    testWidgets('busy session rejects /clear without losing the text', (
      tester,
    ) async {
      final client = FakeChatClient();
      final lanes = FakeLanesController('server', _laneState());
      final container = _container(client, lanes);
      addTearDown(container.dispose);
      await _show(tester, container);
      lanes.emitEvent(
        chatEvent('session.status', {
          'status': {'type': 'busy'},
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await _sendText(tester, '/clear');

      expect(lanes.creations, isEmpty);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('chat-input')),
      );
      expect(field.controller?.text, '/clear');
      expect(container.read(chatPreferencesProvider(chatKey)).draft, '/clear');
    });

    testWidgets('/clear creates an empty session and switches to it', (
      tester,
    ) async {
      final client = FakeChatClient();
      final lanes = FakeLanesController('server', _laneState());
      final container = _container(client, lanes);
      addTearDown(container.dispose);
      final automation = container.read(
        sessionAutomationProvider(chatKey).notifier,
      );
      await automation.restored;
      await automation.setAutoAccess(true);
      await _show(tester, container);

      await _sendText(tester, '/clear');

      expect(lanes.creations.single.directory, '/project');
      final nextKey = (serverId: 'server', sessionId: 'ses_created');
      expect(container.read(selectedSessionProvider), nextKey);
      final lanesState = container.read(lanesControllerProvider('server'));
      expect(lanesState.lanes.containsKey(chatKey.sessionId), isTrue);
      expect(lanesState.lanes.containsKey(nextKey.sessionId), isTrue);
      expect(container.read(chatPreferencesProvider(nextKey)).model, chatModel);
      final nextAutomation = container.read(
        sessionAutomationProvider(nextKey).notifier,
      );
      await nextAutomation.restored;
      expect(nextAutomation.currentPolicy.autoAccess, isTrue);
      expect(client.prompts, isEmpty);
      expect(container.read(outboxControllerProvider('server')).items, isEmpty);
    });

    testWidgets('typing / shows the short command list', (tester) async {
      final client = FakeChatClient();
      final container = _container(
        client,
        FakeLanesController('server', _laneState()),
      );
      addTearDown(container.dispose);
      await _show(tester, container);

      await tester.enterText(find.byKey(const ValueKey('chat-input')), '/');
      await tester.pump();

      expect(find.byKey(const ValueKey('chat-command-hints')), findsOneWidget);
      expect(find.textContaining('/compact'), findsOneWidget);
      expect(find.textContaining('/clear'), findsOneWidget);
    });
  });
}
