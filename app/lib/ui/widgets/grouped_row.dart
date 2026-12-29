import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;

import '../theme/ios_theme.dart';

class GroupedRow extends StatelessWidget {
  const GroupedRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.icon,
    this.iconColor = IosColors.accent,
    this.trailing,
    this.detail,
    this.chevron = false,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
  });

  final Widget title;
  final Widget? subtitle;
  final Widget? leading;
  final IconData? icon;
  final Color iconColor;
  final Widget? trailing;

  /// Trailing value text of unbounded length. It gets at most [_detailShare] of
  /// the row and wraps, so it can never squeeze the title out.
  final Widget? detail;
  final bool chevron;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  static const _detailShare = .55;

  @override
  Widget build(BuildContext context) {
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Padding(
        padding: padding,
        child: detail == null
            ? _row(context, null)
            : LayoutBuilder(
                builder: (context, constraints) =>
                    _row(context, constraints.maxWidth * _detailShare),
              ),
      ),
    );
    return onTap == null
        ? content
        : Semantics(
            button: true,
            child: CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: onTap,
              child: content,
            ),
          );
  }

  Widget _row(BuildContext context, double? detailWidth) => Row(
    children: [
      if (leading != null || icon != null) ...[
        leading ??
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: IosColors.resolve(iconColor, context),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 20, color: CupertinoColors.white),
            ),
        const SizedBox(width: 12),
      ],
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            DefaultTextStyle(
              style: IosTypography.body.copyWith(
                color: IosColors.resolve(IosColors.label, context),
              ),
              child: title,
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 2),
              DefaultTextStyle(
                style: IosTypography.caption.copyWith(
                  color: IosColors.resolve(IosColors.secondaryLabel, context),
                ),
                child: subtitle!,
              ),
            ],
          ],
        ),
      ),
      if (trailing != null) ...[const SizedBox(width: 8), trailing!],
      if (detail != null) ...[
        const SizedBox(width: 8),
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: detailWidth!),
          child: detail,
        ),
      ],
      if (chevron) ...[
        const SizedBox(width: 8),
        Icon(
          Icons.chevron_right,
          size: 14,
          color: IosColors.resolve(IosColors.secondaryLabel, context),
        ),
      ],
    ],
  );
}
