import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/chat/chat_controls.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';

void main() {
  testWidgets(
    'native compaction remains reachable before the CLI reports usage',
    (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatContextControl(
              decision: const HandoffDecision(),
              budget: 150000,
              usageKnown: false,
              onTap: () => tapped = true,
            ),
          ),
        ),
      );
      expect(find.text('Context'), findsOneWidget);
      expect(find.text('0'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.byKey(const ValueKey('context-meter')));
      expect(tapped, isTrue);
    },
  );
  testWidgets(
    'unknown model window describes the budget without a context percentage',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatContextControl(
              decision: const HandoffPolicy().evaluate(
                contextTokens: 120000,
                turns: 0,
              ),
              budget: 150000,
              onTap: () {},
            ),
          ),
        ),
      );
      expect(
        find.bySemanticsLabel(RegExp('Context 120K, ngân sách 150K')),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel(RegExp('phần trăm')), findsNothing);
      expect(find.byTooltip('Context 120K / ngân sách 150K'), findsOneWidget);
      expect(find.text('120K'), findsOneWidget);
      semantics.dispose();
    },
  );

  testWidgets(
    'known window keeps the measured context percentage and tap action',
    (tester) async {
      final semantics = tester.ensureSemantics();
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatContextControl(
              decision: const HandoffDecision(
                contextTokens: 50000,
                contextLimit: 200000,
              ),
              budget: 150000,
              onTap: () => tapped = true,
            ),
          ),
        ),
      );
      expect(find.bySemanticsLabel(RegExp('25 phần trăm')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('context-meter')));
      expect(tapped, isTrue);
      semantics.dispose();
    },
  );
}
