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
      expect(find.text('25%'), findsOneWidget);
      expect(find.byTooltip('Context 50K / 200K (25%)'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('context-meter')));
      expect(tapped, isTrue);
      semantics.dispose();
    },
  );

  testWidgets('warning shows a red badge inside the context control', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: const ColorScheme.light(error: Colors.red),
        ),
        home: Scaffold(
          body: ChatContextControl(
            decision: const HandoffDecision(
              trigger: HandoffTrigger.budget,
              contextTokens: 160000,
              threshold: 150000,
              reason: 'Vượt ngân sách.',
            ),
            budget: 150000,
            onTap: () {},
          ),
        ),
      ),
    );
    final badge = find.byKey(const ValueKey('context-warning-badge'));
    expect(badge, findsOneWidget);
    expect(tester.widget<Text>(badge).style?.color, Colors.red);
    expect(
      find.bySemanticsLabel(RegExp('Context sắp vượt ngân sách')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('context-budget-warning')), findsNothing);
    semantics.dispose();
  });

  testWidgets('no warning means no badge', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatContextControl(
            decision: const HandoffDecision(contextTokens: 1000),
            budget: 150000,
            onTap: () {},
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('context-warning-badge')), findsNothing);
  });

  testWidgets('compacting is reported in the context control', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatContextControl(
            decision: const HandoffDecision(
              trigger: HandoffTrigger.budget,
              contextTokens: 160000,
              threshold: 150000,
            ),
            budget: 150000,
            compacting: true,
            onTap: () {},
          ),
        ),
      ),
    );
    expect(find.text('Đang nén…'), findsOneWidget);
  });
}
