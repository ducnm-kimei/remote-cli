import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;

import '../theme/ios_theme.dart';

/// Large titles share the page's scroll position and collapse on iOS.
class GroupedPage extends StatelessWidget {
  const GroupedPage({
    super.key,
    required this.title,
    required this.children,
    this.trailing,
    this.scrollKey,
    this.lazy = false,
  });

  final String title;
  final List<Widget> children;
  final Widget? trailing;
  final Key? scrollKey;
  final bool lazy;

  @override
  Widget build(BuildContext context) => CupertinoPageScaffold(
    backgroundColor: IosColors.resolve(IosColors.groupedBackground, context),
    child: DefaultTextStyle(
      style: CupertinoTheme.of(context).textTheme.textStyle,
      child: CustomScrollView(
        key: scrollKey,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          CupertinoSliverNavigationBar(
            automaticallyImplyLeading: false,
            leading: Navigator.of(context).canPop()
                ? Semantics(
                    label: 'Quay lại',
                    button: true,
                    child: CupertinoButton(
                      minimumSize: const Size(44, 44),
                      padding: EdgeInsets.zero,
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Icon(Icons.arrow_back_ios_new, size: 22),
                    ),
                  )
                : null,
            largeTitle: Text(title),
            trailing: trailing,
            previousPageTitle: 'Connect',
          ),
          SliverSafeArea(
            top: false,
            sliver: lazy
                ? SliverList.builder(
                    itemCount: children.length + 1,
                    itemBuilder: (context, index) => Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 840),
                        child: SizedBox(
                          width: double.infinity,
                          child: index == children.length
                              ? const SizedBox(height: 24)
                              : children[index],
                        ),
                      ),
                    ),
                  )
                : SliverToBoxAdapter(
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 840),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [...children, const SizedBox(height: 24)],
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    ),
  );
}
