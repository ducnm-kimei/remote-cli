import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../ui/theme/ios_theme.dart';
import '../handoff/handoff_policy.dart';

class ChatControl extends StatelessWidget {
  const ChatControl({
    super.key,
    required this.label,
    required this.tooltip,
    required this.onPressed,
    this.child,
    this.dropdown = false,
  });

  final String label;
  final String tooltip;
  final VoidCallback onPressed;
  final Widget? child;
  final bool dropdown;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      minimumSize: const Size(44, 44),
      onPressed: onPressed,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: IosColors.resolve(IosColors.groupedBackground, context),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (child != null) ...[child!, const SizedBox(width: 5)],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: IosColors.resolve(IosColors.label, context),
                  fontSize: 13,
                ),
              ),
            ),
            if (dropdown) ...[
              const SizedBox(width: 5),
              Icon(
                Icons.expand_more_rounded,
                size: 10,
                color: IosColors.resolve(IosColors.secondaryLabel, context),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

class ChatContextControl extends StatelessWidget {
  const ChatContextControl({
    super.key,
    required this.decision,
    required this.budget,
    required this.onTap,
    this.usageKnown = true,
    this.compacting = false,
    this.useFixedBudget = false,
  });

  final HandoffDecision decision;
  final int budget;
  final VoidCallback onTap;
  final bool usageKnown;
  final bool compacting;
  final bool useFixedBudget;

  @override
  Widget build(BuildContext context) {
    final showWarning = decision.needed || decision.warning;
    final knownWindow = useFixedBudget ? budget > 0 : decision.contextLimit > 0;
    final limit = useFixedBudget
        ? (budget > 0 ? budget : decision.contextLimit)
        : (decision.contextLimit > 0 ? decision.contextLimit : budget);
    final fraction = limit > 0
        ? (decision.contextTokens / limit).clamp(0.0, 1.0)
        : 0.0;
    final percent = (fraction * 100).round();
    final color = IosColors.resolve(
      decision.needed
          ? IosColors.destructive
          : decision.warning
          ? IosColors.warningLabel
          : IosColors.success,
      context,
    );
    return Semantics(
      label: !usageKnown
          ? 'Chưa có số liệu context từ CLI'
          : 'Context ${tokenLabel(decision.contextTokens)}${knownWindow
                ? ' trên ${tokenLabel(limit)}, $percent phần trăm'
                : budget > 0
                ? ', ngân sách ${tokenLabel(budget)}'
                : ', chưa rõ cửa sổ model'}',
      child: ChatControl(
        key: const ValueKey('context-meter'),
        label: compacting
            ? 'Đang nén…'
            : !usageKnown
            ? 'Context'
            : knownWindow
            ? '$percent%'
            : tokenLabel(decision.contextTokens),
        tooltip: compacting
            ? 'Đang nén…'
            : !usageKnown
            ? 'Chưa có số liệu context từ CLI'
            : knownWindow
            ? 'Context ${tokenLabel(decision.contextTokens)} / ${tokenLabel(limit)} ($percent%)'
            : 'Context ${tokenLabel(decision.contextTokens)}${budget > 0 ? ' / ngân sách ${tokenLabel(budget)}' : ' · chưa rõ cửa sổ model'}',
        onPressed: onTap,
        child: showWarning
            ? SizedBox(
                width: 22,
                height: 14,
                child: Center(
                  child: Semantics(
                    container: true,
                    label: 'Context sắp vượt ngân sách',
                    child: Text(
                      '!',
                      key: const ValueKey('context-warning-badge'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        height: 1,
                      ),
                    ),
                  ),
                ),
              )
            : !usageKnown
            ? null
            : SizedBox(
                width: 22,
                height: 4,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: ExcludeSemantics(
                    child: LinearProgressIndicator(
                      value: fraction,
                      color: color,
                      backgroundColor: IosColors.resolve(
                        IosColors.separator,
                        context,
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class ChatComposerButton extends StatelessWidget {
  const ChatComposerButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.primary = false,
    this.busy = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool primary;
  final bool busy;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: label,
    child: Semantics(
      label: label,
      button: true,
      child: CupertinoButton(
        padding: EdgeInsets.zero,
        minimumSize: const Size(44, 44),
        onPressed: onPressed,
        child: Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: IosColors.resolve(
              primary && onPressed != null
                  ? IosColors.accent
                  : IosColors.separator,
              context,
            ),
          ),
          child: busy
              ? const CupertinoActivityIndicator()
              : Icon(
                  icon,
                  size: 20,
                  color: primary && onPressed != null
                      ? CupertinoTheme.brightnessOf(context) == Brightness.dark
                            ? CupertinoColors.black
                            : CupertinoColors.white
                      : IosColors.resolve(IosColors.label, context),
                ),
        ),
      ),
    ),
  );
}
