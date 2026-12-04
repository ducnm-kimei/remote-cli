import 'package:flutter/cupertino.dart';

import '../theme/ios_theme.dart';

class PrimaryButton extends StatelessWidget {
  const PrimaryButton({
    super.key,
    required this.child,
    required this.onPressed,
    this.busy = false,
  });

  final Widget child;
  final VoidCallback? onPressed;
  final bool busy;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: CupertinoButton(
      minimumSize: const Size(44, 50),
      borderRadius: BorderRadius.circular(12),
      color: IosColors.resolve(IosColors.accent, context),
      foregroundColor: CupertinoTheme.brightnessOf(context) == Brightness.dark
          ? CupertinoColors.black
          : CupertinoColors.white,
      onPressed: busy ? null : onPressed,
      child: busy ? const CupertinoActivityIndicator() : child,
    ),
  );
}
