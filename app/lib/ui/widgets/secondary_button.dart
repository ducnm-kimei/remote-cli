import 'package:flutter/cupertino.dart';

import '../theme/ios_theme.dart';

class SecondaryButton extends StatelessWidget {
  const SecondaryButton({
    super.key,
    required this.child,
    required this.onPressed,
  });

  final Widget child;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: CupertinoButton(
      minimumSize: const Size(44, 50),
      borderRadius: BorderRadius.circular(12),
      color: IosColors.resolve(IosColors.groupedBackground, context),
      foregroundColor: IosColors.resolve(IosColors.accent, context),
      onPressed: onPressed,
      child: child,
    ),
  );
}
