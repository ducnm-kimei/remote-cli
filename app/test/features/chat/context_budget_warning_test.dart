import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/backend_capabilities.dart';
import 'package:remote_cli/features/chat/context_budget_warning.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';

void main() {
  for (final backend in AgentBackendId.values) {
    for (final enabled in [false, true]) {
      testWidgets(
        '${backend.name} warning ${enabled ? 'offers native compression' : 'explains unavailable compression'}',
        (tester) async {
          var compactions = 0;
          var handoffs = 0;
          final capabilities = backend == AgentBackendId.opencode
              ? BackendCapabilities.opencode(
                  compact: enabled,
                  compactReason: 'CLI chưa hỗ trợ nén.',
                )
              : BackendCapabilities.bridge(backend, {
                  'compact': enabled,
                  'compactReason': 'CLI chưa hỗ trợ nén.',
                  'sessions': true,
                  'history': true,
                  'prompt': true,
                  if (backend == AgentBackendId.codex)
                    'protocol': 'app-server-v2-0.161.0',
                });
          Widget warning(bool blocked) => MaterialApp(
            home: Scaffold(
              body: ContextBudgetWarning(
                decision: const HandoffDecision(
                  contextTokens: 160000,
                  trigger: HandoffTrigger.budget,
                  reason: 'Vượt ngân sách.',
                ),
                capabilities: capabilities,
                blocked: blocked,
                compacting: false,
                onCompact: () => compactions++,
                onHandoff: () => handoffs++,
              ),
            ),
          );
          await tester.pumpWidget(warning(false));
          expect(compactions, 0);
          expect(find.text('Vượt ngân sách.'), findsOneWidget);
          if (enabled) {
            await tester.tap(find.text('Nén'));
            expect(compactions, 1);
            await tester.pumpWidget(warning(true));
            expect(
              tester
                  .widget<TextButton>(
                    find.byKey(const ValueKey('compact-context-warning')),
                  )
                  .onPressed,
              isNull,
            );
          } else {
            expect(find.text('Nén'), findsNothing);
            expect(
              find.textContaining(
                backend == AgentBackendId.codex
                    ? 'Chưa xác minh'
                    : 'CLI chưa hỗ trợ nén.',
              ),
              findsOneWidget,
            );
          }
          if (capabilities.handoff) {
            expect(find.text('Bàn giao sang phiên mới…'), findsOneWidget);
            await tester.pumpWidget(warning(false));
            await tester.tap(find.text('Bàn giao sang phiên mới…'));
            expect(handoffs, 1);
          }
        },
      );
    }
  }
  testWidgets('compaction stays enabled while handoff is still blocked', (
    tester,
  ) async {
    var compactions = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContextBudgetWarning(
            decision: const HandoffDecision(
              contextTokens: 160000,
              trigger: HandoffTrigger.budget,
              reason: 'Vượt ngân sách.',
            ),
            capabilities: const BackendCapabilities.opencode(),
            blocked: true,
            compactBlocked: false,
            compacting: false,
            onCompact: () => compactions++,
            onHandoff: () {},
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('compact-context-warning')));
    expect(compactions, 1);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('handoff-context-warning')),
          )
          .onPressed,
      isNull,
    );
  });
}
