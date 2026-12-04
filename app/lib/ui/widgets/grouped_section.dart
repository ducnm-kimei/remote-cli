import 'package:flutter/cupertino.dart';

import '../theme/ios_theme.dart';

class GroupedSection extends StatelessWidget {
  const GroupedSection({
    super.key,
    this.title,
    this.footer,
    required this.children,
    this.separatorInset = 16,
  });

  final String? title;
  final Widget? footer;
  final List<Widget> children;
  final double separatorInset;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Text(
              title!.toUpperCase(),
              style: IosTypography.groupLabel.copyWith(
                color: IosColors.resolve(IosColors.secondaryLabel, context),
              ),
            ),
          ),
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: ColoredBox(
            color: IosColors.resolve(IosColors.cell, context),
            child: Column(
              children: [
                for (var index = 0; index < children.length; index++) ...[
                  if (index != 0)
                    Padding(
                      padding: EdgeInsets.only(left: separatorInset),
                      child: Container(
                        height: 1 / MediaQuery.devicePixelRatioOf(context),
                        color: IosColors.resolve(IosColors.separator, context),
                      ),
                    ),
                  children[index],
                ],
              ],
            ),
          ),
        ),
        if (footer != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: DefaultTextStyle(
              style: IosTypography.caption.copyWith(
                color: IosColors.resolve(IosColors.secondaryLabel, context),
                height: 1.4,
              ),
              child: footer!,
            ),
          ),
      ],
    ),
  );
}
