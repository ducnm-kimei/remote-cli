import 'package:flutter/cupertino.dart';

import '../theme/ios_theme.dart';

class Pill extends StatelessWidget {
  const Pill({
    super.key,
    required this.label,
    this.backgroundColor = IosColors.warningBackground,
    this.foregroundColor = IosColors.warningLabel,
  });

  final String label;
  final Color backgroundColor;
  final Color foregroundColor;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: IosColors.resolve(backgroundColor, context),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Text(
      label,
      style: IosTypography.caption.copyWith(
        color: IosColors.resolve(foregroundColor, context),
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
