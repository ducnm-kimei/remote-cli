import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show Icons, Material, showModalBottomSheet;

import '../theme/ios_theme.dart';
import 'pill.dart';

/// The route owns the barrier and drag gesture; only the sheet paints a surface.
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: CupertinoColors.transparent,
    builder: builder,
  );
}

/// Keeps actions above a scrollable body, within the space above the keyboard.
class AppSheet extends StatelessWidget {
  const AppSheet({
    super.key,
    required this.title,
    required this.child,
    this.trailing,
    this.canCancel = true,
    this.heightFactor = .7,
    this.headerBottom,
  });

  final String title;
  final Widget child;
  final Widget? trailing;
  final bool canCancel;
  final double heightFactor;
  final Widget? headerBottom;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final keyboard = MediaQuery.viewInsetsOf(context).bottom;
      final height = math.min(
        MediaQuery.sizeOf(context).height * heightFactor,
        math.max(0.0, constraints.maxHeight - keyboard),
      );
      return Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SizedBox(
          height: height,
          child: Material(
            color: IosColors.resolve(IosColors.groupedBackground, context),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
            clipBehavior: Clip.antiAlias,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => FocusScope.of(context).unfocus(),
              child: DefaultTextStyle(
                style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
                  color: IosColors.resolve(IosColors.label, context),
                ),
                child: SafeArea(
                  top: false,
                  child: Column(
                    children: [
                      SizedBox(
                        key: const ValueKey('sheet-drag-handle'),
                        height: 20,
                        child: Center(
                          child: Container(
                            width: 36,
                            height: 5,
                            decoration: BoxDecoration(
                              color: IosColors.resolve(
                                CupertinoColors.systemGrey3,
                                context,
                              ),
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                        ),
                      ),
                      Row(
                        children: [
                          SizedBox(
                            width: 80,
                            child: CupertinoButton(
                              key: const ValueKey('sheet-cancel'),
                              padding: EdgeInsets.zero,
                              onPressed: canCancel
                                  ? () => Navigator.pop(context)
                                  : null,
                              child: const Text('Huỷ'),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              title,
                              textAlign: TextAlign.center,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          SizedBox(width: 80, child: trailing),
                        ],
                      ),
                      ?headerBottom,
                      Expanded(child: child),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class PickerSheetItem<T> {
  const PickerSheetItem({
    required this.id,
    required this.title,
    required this.value,
    this.subtitle,
    this.group,
    this.badge,
  });

  final String id;
  final String title;
  final T value;
  final String? subtitle;
  final String? group;
  final String? badge;
}

Future<T?> showPickerSheet<T>({
  required BuildContext context,
  required String title,
  required List<PickerSheetItem<T>> items,
  String? selectedId,
}) => showAppSheet<T>(
  context: context,
  builder: (context) => AppSheet(
    title: title,
    child: PickerList<T>(
      items: items,
      selectedId: selectedId,
      onSelected: (value) => Navigator.pop(context, value),
    ),
  ),
);

/// Search stays visible while group headers and rows are built on demand.
class PickerList<T> extends StatefulWidget {
  const PickerList({
    super.key,
    required this.items,
    required this.onSelected,
    this.selectedId,
    this.enabled = true,
    this.footer,
    this.itemKeyPrefix = 'picker-option-',
  });

  final List<PickerSheetItem<T>> items;
  final ValueChanged<T> onSelected;
  final String? selectedId;
  final bool enabled;
  final Widget? footer;
  final String itemKeyPrefix;

  @override
  State<PickerList<T>> createState() => _PickerListState<T>();
}

class _PickerListState<T> extends State<PickerList<T>> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final groups = <String?, List<PickerSheetItem<T>>>{};
    for (final item in widget.items) {
      if ('${item.title} ${item.id} ${item.subtitle ?? ''}'
          .toLowerCase()
          .contains(_query)) {
        (groups[item.group] ??= []).add(item);
      }
    }
    final rows = <Object>[
      for (final group in groups.entries) ...[?group.key, ...group.value],
    ];
    final count = rows.isEmpty ? 1 : rows.length;
    return Column(
      children: [
        if (widget.items.length > 12)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
            child: CupertinoSearchTextField(
              key: const ValueKey('picker-search'),
              placeholder: 'Tìm theo tên hoặc id',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: const Icon(Icons.cancel),
              onChanged: (value) =>
                  setState(() => _query = value.trim().toLowerCase()),
            ),
          ),
        Expanded(
          child: ListView.builder(
            key: const ValueKey('picker-list'),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.only(bottom: 24),
            itemCount: count + (widget.footer == null ? 0 : 1),
            itemBuilder: (context, index) {
              if (index == count) return widget.footer!;
              if (rows.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('Không tìm thấy lựa chọn.'),
                );
              }
              final row = rows[index];
              if (row is String) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 6),
                  child: Text(
                    row,
                    style: IosTypography.groupLabel.copyWith(
                      color: IosColors.resolve(
                        IosColors.secondaryLabel,
                        context,
                      ),
                    ),
                  ),
                );
              }
              final item = row as PickerSheetItem<T>;
              final selected = item.id == widget.selectedId;
              return Semantics(
                selected: selected,
                child: CupertinoButton(
                  key: ValueKey('${widget.itemKeyPrefix}${item.id}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 12,
                  ),
                  onPressed: widget.enabled
                      ? () => widget.onSelected(item.value)
                      : null,
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: IosTypography.body.copyWith(
                                color: IosColors.resolve(
                                  IosColors.label,
                                  context,
                                ),
                              ),
                            ),
                            if (item.subtitle != null) ...[
                              const SizedBox(height: 3),
                              Text(
                                item.subtitle!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: IosTypography.caption.copyWith(
                                  color: IosColors.resolve(
                                    IosColors.secondaryLabel,
                                    context,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (item.badge != null) ...[
                        const SizedBox(width: 8),
                        Pill(label: item.badge!),
                      ],
                      if (selected) ...[
                        const SizedBox(width: 8),
                        Icon(
                          Icons.check_rounded,
                          key: ValueKey('picker-selected-${item.id}'),
                          semanticLabel: 'Đang chọn',
                          size: 20,
                          color: IosColors.resolve(IosColors.accent, context),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
