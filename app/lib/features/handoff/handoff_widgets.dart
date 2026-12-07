import 'package:flutter/material.dart';

import 'handoff_policy.dart';
import 'handoff_service.dart';

class ContextMeter extends StatelessWidget {
  const ContextMeter({
    super.key,
    required this.decision,
    required this.budget,
    this.onTap,
  });
  final HandoffDecision decision;
  final int budget;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final limit = decision.contextLimit;
    final color = decision.needed
        ? Colors.red
        : decision.warning
        ? Colors.amber.shade800
        : Theme.of(context).colorScheme.onSurfaceVariant;
    return InkWell(
      onTap: onTap,
      child: Text(
        '${tokenLabel(decision.contextTokens)} / ${limit > 0 ? '${tokenLabel(limit)} · ${(decision.contextTokens / limit * 100).round()}%' : 'ngân sách ${budget == 0 ? 'tắt' : tokenLabel(budget)}'}',
        key: const ValueKey('context-meter'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 11, color: color),
      ),
    );
  }
}

class LaneLinkBanner extends StatelessWidget {
  const LaneLinkBanner({
    super.key,
    required this.link,
    required this.outgoing,
    required this.onOpen,
  });
  final LaneLink link;
  final bool outgoing;
  final VoidCallback onOpen;
  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.secondaryContainer,
    child: ListTile(
      dense: true,
      onTap: onOpen,
      title: Text(
        outgoing
            ? link.accepted
                  ? 'Lane này đã chuyển sang › ${link.newTitle}'
                  : 'Bàn giao chưa được nhận › ${link.newTitle}'
            : '← Tiếp nối từ ${link.oldTitle}',
      ),
      subtitle: link.archiveMessage == null ? null : Text(link.archiveMessage!),
      trailing: const Icon(Icons.chevron_right),
    ),
  );
}

class HandoffContextCard extends StatelessWidget {
  const HandoffContextCard({super.key, required this.text});
  final String text;
  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      title: Text(
        text.startsWith('Bạn đang TIẾP TỤC')
            ? '📋 Bản bàn giao'
            : '📋 Ngữ cảnh từ lane trước',
      ),
      children: [
        Padding(padding: const EdgeInsets.all(16), child: SelectableText(text)),
      ],
    ),
  );
}

class HandoffProgress extends StatelessWidget {
  const HandoffProgress({super.key});
  @override
  Widget build(BuildContext context) => const Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      LinearProgressIndicator(),
      Padding(padding: EdgeInsets.all(8), child: Text('Đang tóm tắt context…')),
    ],
  );
}
