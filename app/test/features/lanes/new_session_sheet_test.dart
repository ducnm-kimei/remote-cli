import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/sheet_test_support.dart';
import '../../support/widget_helpers.dart' show selectSessionOption;

Future<void> _openSessionSheet(WidgetTester tester) async {
  usePhoneViewport(tester);
  final profile = testServer(id: 'server', name: 'Mac mini');
  final client = FakeChatClient()
    ..options = ChatOptions(
      models: sixtyModels,
      defaultModel: sixtyModels.first,
      agents: List.generate(20, (index) => ChatAgent(name: 'Agent $index')),
      defaultAgent: 'Agent 0',
    );
  final manager = FakeConnectionManager({
    'server': const ServerConnection(status: ConnectionStatus.ready),
  })..clients['server'] = client;
  final lanes = FakeLanesController(
    'server',
    LaneState(
      projects: List.generate(
        12,
        (index) => OpencodeProject(
          id: 'project-$index',
          worktree: '/workspace/project-$index',
        ),
      ),
    ),
  );
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(FakeSecureStore()),
      connectionManagerProvider.overrideWith(() => manager),
      lanesControllerProvider('server').overrideWith(() => lanes),
    ],
  );
  addTearDown(container.dispose);
  await container
      .read(serverRepositoryProvider.notifier)
      .save(profile, secret: testPasswordSecret);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const SheetTestApp(home: GlobalLanesScreen()),
    ),
  );
  await tester.pumpAndSettle();
  await selectSessionOption(tester, 'new-session');
  await tester.pumpAndSettle();
}

Finder get _sessionScrollable => find.descendant(
  of: find.byKey(const ValueKey('new-session-scroll')),
  matching: find.byType(Scrollable),
);

void main() {
  setUpAll(loadSheetTestFonts);

  testWidgets('first message and Create stay above a 336pt keyboard', (
    tester,
  ) async {
    await _openSessionSheet(tester);
    final message = find.byKey(const ValueKey('first-session-message'));
    await tester.scrollUntilVisible(
      message,
      400,
      scrollable: _sessionScrollable,
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(message);
    await tester.pumpAndSettle();
    await tester.tap(message);
    // Exercise the metrics changes that arrive during an iOS keyboard animation.
    for (final inset in [112.0, 224.0, 336.0]) {
      setSheetKeyboard(tester, inset);
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pumpAndSettle();
    await tester.enterText(message, 'Sửa lỗi API và bổ sung kiểm thử.');
    await tester.pumpAndSettle();

    final field = tester.widget<CupertinoTextField>(message);
    final fieldRect = tester.getRect(message);
    final createRect = tester.getRect(
      find.byKey(const ValueKey('create-session')),
    );
    expect(field.focusNode!.hasFocus, isTrue);
    expect(field.controller!.text, 'Sửa lỗi API và bổ sung kiểm thử.');
    expect(fieldRect.bottom, lessThanOrEqualTo(844 - 336));
    expect(fieldRect.top, greaterThanOrEqualTo(createRect.bottom));
    expect(createRect.top, greaterThanOrEqualTo(47));
    expect(createRect.bottom, lessThan(fieldRect.top));
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const ValueKey('sheet-test-capture')),
      matchesGoldenFile('goldens/new_session_keyboard.png'),
    );

    await tester.tap(find.text('Session mới'));
    await tester.pumpAndSettle();
    expect(field.focusNode!.hasFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.tap(message);
    await tester.pumpAndSettle();
    expect(field.focusNode!.hasFocus, isTrue);
    final listRect = tester.getRect(
      find.byKey(const ValueKey('new-session-scroll')),
    );
    await tester.dragFrom(Offset(8, listRect.center.dy), const Offset(0, -80));
    await tester.pumpAndSettle();
    expect(field.focusNode!.hasFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('model and agent pickers select and return to the session form', (
    tester,
  ) async {
    await _openSessionSheet(tester);
    await tester.scrollUntilVisible(
      find.text('Model'),
      400,
      scrollable: _sessionScrollable,
    );
    await tester.tap(find.text('Model'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('picker-search')), findsOneWidget);
    await tester.tapAt(const Offset(12, 120));
    await tester.pumpAndSettle();
    expect(find.text('Session mới'), findsOneWidget);
    expect(find.text('Chọn model'), findsNothing);
    await tester.tap(find.text('Model'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('picker-search')),
      'MODEL 59',
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('picker-option-${sixtyModels.last.id}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Session mới'), findsOneWidget);
    expect(find.text('Model 59'), findsOneWidget);
    await tester.tap(find.text('Agent'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('picker-search')),
      'AGENT 19',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('picker-option-Agent 19')));
    await tester.pumpAndSettle();
    expect(find.text('Agent 19'), findsOneWidget);
    expect(find.text('Chọn agent'), findsNothing);
    expect(
      find.byKey(const ValueKey('create-session')).hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
