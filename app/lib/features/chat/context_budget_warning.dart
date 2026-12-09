import 'package:flutter/material.dart';

import '../../core/agents/backend_capabilities.dart';
import '../handoff/handoff_policy.dart';

class ContextBudgetWarning extends StatelessWidget {
  const ContextBudgetWarning({
    super.key,
    required this.decision,
    required this.capabilities,
    required this.blocked,
    this.compactBlocked,
    required this.compacting,
    required this.onCompact,
    required this.onHandoff,
  });

  final HandoffDecision decision;
  final BackendCapabilities capabilities;
  final bool blocked;
  final bool? compactBlocked;
  final bool compacting;
  final VoidCallback onCompact, onHandoff;

  @override
  Widget build(BuildContext context) {
    if (!decision.needed && !decision.warning) return const SizedBox.shrink();
    return Material(
      color: Theme.of(context).colorScheme.errorContainer,
      child: Padding(
        key: const ValueKey('context-budget-warning'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              decision.reason.isEmpty
                  ? 'Context gần vượt ngân sách.'
                  : decision.reason,
            ),
            if (!capabilities.compact)
              Text(
                capabilities.compactReason ??
                    'CLI chưa xác minh được khả năng nén context.',
              ),
            Wrap(
              spacing: 8,
              children: [
                if (capabilities.compact)
                  TextButton(
                    key: const ValueKey('compact-context-warning'),
                    onPressed: (compactBlocked ?? blocked) ? null : onCompact,
                    child: Text(compacting ? 'Đang nén…' : 'Nén'),
                  ),
                if (capabilities.handoff)
                  TextButton(
                    key: const ValueKey('handoff-context-warning'),
                    onPressed: blocked ? null : onHandoff,
                    child: const Text('Bàn giao sang phiên mới…'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
