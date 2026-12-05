import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import 'activity_fixture.dart';

ActivityBlock _block(List<ChatPart> parts) =>
    AgentTimeline.build([timelineMessage('a', parts)]).items
        .whereType<ActivityBlock>()
        .single;

Future<void> _show(
  WidgetTester tester,
  ActivityBlock block, {
  bool busy = false,
}) => tester.pumpWidget(
  MaterialApp(
    theme: IosTheme.material(Brightness.light),
    home: Scaffold(
      body: SingleChildScrollView(
        child: ActivityBlockView(
          key: PageStorageKey(block.id),
          block: block,
          active: busy,
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets(
    'closed block builds no steps or details; two taps reveal limited output and diff',
    (tester) async {
      final block = _block([
        activityPart(
          'edit',
          'edit',
          input: {'filePath': 'lane_state.dart'},
          output: List.generate(205, (i) => 'output-$i').join('\n'),
          metadata: {'diff': '-old\n+new'},
        ),
        reasoningPart('reason'),
      ]);
      await _show(tester, block);
      expect(find.text('Đã sửa 1 file'), findsOneWidget);
      expect(find.byType(ActivityStep), findsNothing);
      expect(find.byType(LimitedCode), findsNothing);
      await tester.tap(find.text('Đã sửa 1 file'));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityStep), findsNWidgets(2));
      expect(find.text('Suy nghĩ'), findsOneWidget);
      expect(find.byType(LimitedCode), findsNothing);
      await tester.tap(find.text('Sửa  lane_state.dart'));
      await tester.pumpAndSettle();
      final codes = tester
          .widgetList<CodeBlock>(find.byType(CodeBlock))
          .toList();
      expect(
        codes.any(
          (code) =>
              code.text.contains('output-199') &&
              !code.text.contains('output-200'),
        ),
        isTrue,
      );
      expect(codes.singleWhere((code) => code.diff).text, '-old\n+new');
      expect(find.text('Xem thêm'), findsOneWidget);
      for (final limited in find.byType(LimitedCode).evaluate()) {
        expect(limited.size!.height, lessThanOrEqualTo(320));
      }
    },
  );

  testWidgets('reasoning and retry stay collapsed until their own step opens', (
    tester,
  ) async {
    final reason = reasoningPart('reason');
    final block = _block([reason]);
    await _show(tester, block);
    await tester.tap(find.text('Đã suy nghĩ'));
    await tester.pumpAndSettle();
    expect(find.text(reason.text), findsNothing);
    await tester.tap(find.text('Suy nghĩ'));
    await tester.pumpAndSettle();
    expect(find.text(reason.text), findsOneWidget);
    final retry = ChatPart({
      'id': 'retry',
      'type': 'retry',
      'error': {'message': 'Thử lại sau 2 giây'},
    });
    await _show(tester, _block([retry]));
    expect(find.text('Đã thử lại 1 lần'), findsOneWidget);
    expect(find.text('Thử lại sau 2 giây'), findsNothing);
    await tester.tap(find.text('Đã thử lại 1 lần'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thử lại'));
    await tester.pumpAndSettle();
    expect(find.text('Thử lại sau 2 giây'), findsOneWidget);
  });

  testWidgets(
    'busy last block has one spinner and current action; idle restores summary',
    (tester) async {
      final running = _block([
        activityPart('one', 'bash'),
        activityPart(
          'two',
          'read',
          status: 'running',
          input: {'filePath': 'lane_state.dart'},
        ),
      ]);
      await _show(tester, running, busy: true);
      expect(find.text('Đang đọc lane_state.dart…'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-thinking')), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.byType(ActivityStep), findsNothing);
      await tester.tap(find.text('Đang đọc lane_state.dart…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      await _show(tester, running);
      expect(find.text('Đã chạy 1 lệnh, đọc 1 file'), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsNothing);
    },
  );

  testWidgets(
    'error count is red and errors do not automatically expand the block',
    (tester) async {
      await _show(
        tester,
        _block([activityPart('bad', 'bash', status: 'error')]),
      );
      final error = tester.widget<Text>(find.text(' · 1 lỗi'));
      expect(
        error.style!.color!.toARGB32(),
        IosColors.destructive.color.toARGB32(),
      );
      expect(find.byType(ActivityStep), findsNothing);
      expect(find.byType(ErrorBox), findsNothing);
    },
  );

  testWidgets(
    '300 closed tools have the same widget count as one closed tool',
    (tester) async {
      await _show(tester, _block([activityPart('0', 'bash')]));
      final one = tester.allWidgets.length;
      await _show(
        tester,
        _block([
          for (var i = 0; i < 300; i++)
            activityPart('$i', 'bash', output: 'long output\n' * 205),
        ]),
      );
      expect(find.text('Đã chạy 300 lệnh'), findsOneWidget);
      expect(find.byType(ActivityStep), findsNothing);
      expect(find.byType(ToolCard), findsNothing);
      expect(find.byType(CodeBlock), findsNothing);
      expect(tester.allWidgets.length, one);
    },
  );

  testWidgets(
    'PageStorage restores block and step expansion after scrolling them out of view',
    (tester) async {
      final block = _block([
        activityPart('one', 'bash', output: 'saved output'),
      ]);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView.builder(
              controller: scroll,
              addAutomaticKeepAlives: false,
              itemCount: 50,
              itemBuilder: (context, index) => index == 0
                  ? ActivityBlockView(
                      key: PageStorageKey(block.id),
                      block: block,
                    )
                  : const SizedBox(height: 100),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Đã chạy 1 lệnh'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chạy  flutter test'));
      await tester.pumpAndSettle();
      expect(find.text('saved output'), findsOneWidget);
      scroll.jumpTo(3000);
      await tester.pumpAndSettle();
      expect(find.byType(ActivityBlockView), findsNothing);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.text('saved output'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
