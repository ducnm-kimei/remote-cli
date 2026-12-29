import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_section.dart';
import '../servers/server_repository.dart';
import 'usage_repository.dart';
import 'usage_summary.dart';

String formatUsageTokens(int tokens) {
  if (tokens >= 1000000) {
    return '${(tokens / 1000000).toStringAsFixed(1).replaceAll('.', ',')}M';
  }
  if (tokens >= 1000) {
    return '${(tokens / 1000).toStringAsFixed(1).replaceAll('.', ',')}K';
  }
  return '$tokens';
}

String _money(double? value) => value == null
    ? '—'
    : value == 0
    ? '\$0'
    : '\$${value.toStringAsFixed(2).replaceAll('.', ',')}';

class UsageScreen extends ConsumerStatefulWidget {
  const UsageScreen({super.key});

  @override
  ConsumerState<UsageScreen> createState() => _UsageScreenState();
}

class _UsageScreenState extends ConsumerState<UsageScreen> {
  UsagePeriod _period = UsagePeriod.week;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refresh());
    });
  }

  Future<void> _refresh() =>
      ref.read(usageRepositoryProvider.notifier).refresh();

  @override
  Widget build(BuildContext context) {
    final usage = ref.watch(usageRepositoryProvider);
    final data = usage.asData?.value ?? const UsageData();
    final prices = ref.watch(usagePricesProvider);
    final sessions = data.sessions.toList();
    final summary = aggregateUsage(
      sessions,
      period: _period,
      now: DateTime.now(),
      prices: prices.asData?.value ?? {},
      savings: ref.watch(usageSavingsProvider),
    );
    final servers = ref.watch(serverRepositoryProvider).asData?.value ?? [];
    final names = {for (final server in servers) server.id: server.name};
    final byServer = summary.byServer.entries.toList()
      ..sort((a, b) => b.value.tokens.total.compareTo(a.value.tokens.total));
    final byAccount = summary.byAccount.entries.toList()
      ..sort((a, b) => b.value.tokens.total.compareTo(a.value.tokens.total));
    final byModel = summary.byModel.entries.toList()
      ..sort((a, b) => b.value.tokens.total.compareTo(a.value.tokens.total));
    final secondary = IosColors.resolve(IosColors.secondaryLabel, context);

    final textStyle = CupertinoTheme.of(context).textTheme.textStyle
        .copyWith(color: IosColors.resolve(IosColors.label, context));

    return DefaultTextStyle(
      style: textStyle,
      child: CupertinoPageScaffold(
        backgroundColor: IosColors.resolve(
          IosColors.groupedBackground,
          context,
        ),
        child: CustomScrollView(
          key: const PageStorageKey('usage-scroll'),
          physics: const AlwaysScrollableScrollPhysics(
            parent: BouncingScrollPhysics(),
          ),
          slivers: [
            const CupertinoSliverNavigationBar(
              automaticallyImplyLeading: false,
              largeTitle: Text('Usage'),
            ),
            CupertinoSliverRefreshControl(onRefresh: _refresh),
            SliverSafeArea(
              top: false,
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Semantics(
                        label: 'Khoảng thời gian',
                        child: CupertinoSlidingSegmentedControl<UsagePeriod>(
                          key: const ValueKey('usage-period'),
                          groupValue: _period,
                          children: {
                            for (final period in UsagePeriod.values)
                              period: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                ),
                                child: Text(
                                  period.label,
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                          },
                          onValueChanged: (value) {
                            if (value != null) setState(() => _period = value);
                          },
                        ),
                      ),
                    ),
                    if (usage.isLoading || data.refreshing)
                      const Padding(
                        padding: EdgeInsets.only(top: 10),
                        child: CupertinoActivityIndicator(),
                      ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
                      child: Container(
                        key: const ValueKey('usage-summary'),
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: IosColors.resolve(IosColors.cell, context),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _metric(
                                  'Token',
                                  formatUsageTokens(summary.total.tokens.total),
                                ),
                                _metric(
                                  'Chi phí ước tính',
                                  _money(summary.total.cost),
                                ),
                                _metric('Session', '${summary.total.sessions}'),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Cache đọc lại ${(summary.total.tokens.cacheRatio * 100).round()}% · '
                              'tiết kiệm nhờ tự tóm tắt ≈ ${formatUsageTokens(summary.savedTokens)} token',
                              style: TextStyle(fontSize: 12, color: secondary),
                            ),
                            const SizedBox(height: 12),
                            UsageBarChart(days: summary.days),
                          ],
                        ),
                      ),
                    ),
                    if (summary.total.unpriced > 0)
                      _note(
                        '${summary.total.unpriced} session chưa có giá. '
                        'Phần đã biết: ${_money(summary.total.knownCost)}.',
                      ),
                    if (data.staleServers.isNotEmpty)
                      _note(
                        'Chưa làm mới được: ${data.staleServers.map((id) => names[id] ?? id).join(', ')}. '
                        '${data.updatedAt == null ? 'Kết nối máy rồi kéo xuống để tải.' : 'Đang hiển thị dữ liệu đã lưu.'}',
                      ),
                    if (data.error != null || usage.hasError || prices.hasError)
                      _note(
                        data.error ?? 'Không tải được dữ liệu hoặc bảng giá. Kéo xuống để thử lại.',
                      ),
                    if (summary.total.sessions == 0 &&
                        !data.refreshing &&
                        !usage.isLoading)
                      _note('Chưa có session trong khoảng thời gian này.'),
                    GroupedSection(
                      title: 'Theo tài khoản',
                      children: [
                        for (final entry in byAccount)
                          _usageRow(
                            title:
                                summary.accountLabels[entry.key] ?? entry.key,
                            subtitle: '${entry.value.sessions} session',
                            total: entry.value,
                          ),
                        if (byAccount.isEmpty)
                          _emptyRow('Chưa có dữ liệu theo tài khoản'),
                      ],
                    ),
                    GroupedSection(
                      title: 'Theo máy',
                      children: [
                        for (final entry in byServer)
                          _usageRow(
                            title: names[entry.key] ?? entry.key,
                            subtitle: '${entry.value.sessions} session',
                            total: entry.value,
                          ),
                        if (byServer.isEmpty)
                          _emptyRow('Chưa có dữ liệu theo máy'),
                      ],
                    ),
                    GroupedSection(
                      title: 'Theo model',
                      children: [
                        for (final entry in byModel)
                          Builder(
                            builder: (context) {
                              final modelSessions = sessions.where(
                                (row) => row.model == entry.key,
                              );
                              final providerName =
                                  modelSessions.firstOrNull?.providerName ??
                                  entry.key.providerId;
                              final free = modelSessions.every(
                                (row) => row.free,
                              );
                              final price = prices
                                  .asData
                                  ?.value[usagePriceKey(entry.key)];
                              final editable =
                                  entry.value.unpriced > 0 || price != null;
                              return _usageRow(
                                title: entry.key.modelId,
                                subtitle:
                                    '$providerName · ${entry.value.unpriced > 0
                                        ? 'chưa có bảng giá'
                                        : free
                                        ? 'miễn phí'
                                        : price != null
                                        ? 'giá tự nhập'
                                        : '${entry.value.sessions} session'}',
                                total: entry.value,
                                action: editable
                                    ? CupertinoButton(
                                        key: ValueKey(
                                          'usage-price-${usagePriceKey(entry.key)}',
                                        ),
                                        padding: EdgeInsets.zero,
                                        minimumSize: const Size(44, 44),
                                        onPressed: () =>
                                            _editPrice(entry.key, price),
                                        child: Text(
                                          price == null
                                              ? 'Nhập giá'
                                              : 'Sửa giá',
                                          style: const TextStyle(fontSize: 13),
                                        ),
                                      )
                                    : null,
                              );
                            },
                          ),
                        if (byModel.isEmpty)
                          _emptyRow('Chưa có dữ liệu theo model'),
                      ],
                    ),
                    _note(
                      'USD · Tổng hợp theo lần cập nhật cuối của session. '
                      'Tiết kiệm là ước tính một lần dùng lại context cho mỗi lần chuyển lane, trừ độ dài bản tóm tắt.',
                    ),
                    const SizedBox(height: 24),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _metric(String label, String value) => Expanded(
    child: Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 13,
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _note(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(32, 10, 32, 0),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 12,
        color: IosColors.resolve(IosColors.secondaryLabel, context),
      ),
    ),
  );

  Widget _emptyRow(String text) => Padding(
    padding: const EdgeInsets.all(16),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 15,
        color: IosColors.resolve(IosColors.secondaryLabel, context),
      ),
    ),
  );

  Widget _usageRow({
    required String title,
    required String subtitle,
    required UsageTotal total,
    Widget? action,
  }) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: IosTypography.body,
              ),
              const SizedBox(height: 1),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 13,
                  color: IosColors.resolve(IosColors.secondaryLabel, context),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              formatUsageTokens(total.tokens.total),
              style: IosTypography.body,
            ),
            Text(
              _money(total.cost),
              style: TextStyle(
                fontSize: 13,
                color: IosColors.resolve(IosColors.secondaryLabel, context),
              ),
            ),
            ?action,
          ],
        ),
      ],
    ),
  );

  Future<void> _editPrice(UsageModelKey model, UsagePrice? price) =>
      showCupertinoModalPopup<void>(
        context: context,
        builder: (_) => _UsagePriceSheet(model: model, price: price),
      );
}

class UsageBarChart extends StatelessWidget {
  const UsageBarChart({super.key, required this.days});
  final List<UsageDay> days;

  @override
  Widget build(BuildContext context) {
    final maxTokens = days.fold(0, (max, day) => math.max(max, day.tokens));
    final peak = days.indexWhere((day) => day.tokens == maxTokens);
    final secondary = IosColors.resolve(IosColors.secondaryLabel, context);
    final accent = IosColors.resolve(IosColors.accent, context);
    return Semantics(
      key: const ValueKey('usage-chart'),
      image: true,
      label:
          'Token theo ngày trong ${days.length} ngày. '
          '${[for (final day in days) '${day.date.day}/${day.date.month}: ${day.tokens} token'].join('; ')}. '
          '${maxTokens == 0 ? 'Chưa có token.' : 'Cao nhất ${days[peak].date.day}/${days[peak].date.month}.'}',
      child: ExcludeSemantics(
        child: SizedBox(
          height: 110,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < days.length; i++)
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: FractionallySizedBox(
                            widthFactor: .6,
                            child: Container(
                              key: ValueKey('usage-bar-$i'),
                              height: maxTokens == 0
                                  ? 0
                                  : 90 * days[i].tokens / maxTokens,
                              decoration: BoxDecoration(
                                color: i == peak
                                    ? accent
                                    : accent.withValues(alpha: .38),
                                borderRadius: const BorderRadius.vertical(
                                  top: Radius.circular(4),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      SizedBox(
                        height: 16,
                        child: Text(
                          days.length > 7
                              ? (i % 5 == 0 || i == days.length - 1
                                    ? '${days[i].date.day}'
                                    : '')
                              : days.length == 1
                              ? '${days[i].date.day}/${days[i].date.month}'
                              : days[i].date.weekday == 7
                              ? 'CN'
                              : 'T${days[i].date.weekday + 1}',
                          style: TextStyle(
                            fontSize: days.length > 7 ? 9 : 11,
                            color: secondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UsagePriceSheet extends ConsumerStatefulWidget {
  const _UsagePriceSheet({required this.model, this.price});
  final UsageModelKey model;
  final UsagePrice? price;

  @override
  ConsumerState<_UsagePriceSheet> createState() => _UsagePriceSheetState();
}

class _UsagePriceSheetState extends ConsumerState<_UsagePriceSheet> {
  late final _fields = [
    TextEditingController(text: widget.price?.input.toString() ?? ''),
    TextEditingController(text: widget.price?.output.toString() ?? ''),
    TextEditingController(text: widget.price?.cacheRead.toString() ?? ''),
    TextEditingController(text: widget.price?.cacheWrite.toString() ?? ''),
  ];
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    for (final field in _fields) {
      field.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Center(
    heightFactor: 1,
    child: Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DefaultTextStyle(
        style: CupertinoTheme.of(context).textTheme.textStyle
            .copyWith(color: IosColors.resolve(IosColors.label, context)),
        child: Container(
          key: const ValueKey('usage-price-sheet'),
          constraints: BoxConstraints(
            maxWidth: 560,
            maxHeight: MediaQuery.sizeOf(context).height * .85,
          ),
          decoration: BoxDecoration(
            color: IosColors.resolve(IosColors.groupedBackground, context),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
          ),
          child: SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      CupertinoButton(
                        onPressed: _saving
                            ? null
                            : () => Navigator.pop(context),
                        child: const Text('Huỷ'),
                      ),
                      const Expanded(
                        child: Text(
                          'Nhập giá',
                          textAlign: TextAlign.center,
                          style: IosTypography.navigationTitle,
                        ),
                      ),
                      CupertinoButton(
                        onPressed: _saving ? null : _save,
                        child: Text(_saving ? 'Đang lưu…' : 'Lưu'),
                      ),
                    ],
                  ),
                  Text(
                    '${widget.model.providerId} / ${widget.model.modelId}',
                    textAlign: TextAlign.center,
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      'USD cho mỗi 1 triệu token. Nhập 0 cho loại token không tính phí.',
                      style: TextStyle(fontSize: 13),
                    ),
                  ),
                  for (var i = 0; i < _fields.length; i++) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 10, bottom: 5),
                      child: Text(
                        [
                          'Input',
                          'Output / suy luận',
                          'Cache đọc',
                          'Cache ghi',
                        ][i],
                        style: IosTypography.caption,
                      ),
                    ),
                    CupertinoTextField(
                      key: ValueKey('usage-price-field-$i'),
                      controller: _fields[i],
                      enabled: !_saving,
                      padding: const EdgeInsets.all(12),
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      placeholder: '0,00',
                    ),
                  ],
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: IosColors.resolve(
                            IosColors.destructive,
                            context,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> _save() async {
    final values = _fields
        .map((field) => UsagePrice.parse(field.text))
        .toList();
    if (values.any((value) => value == null)) {
      setState(() => _error = 'Nhập đủ bốn mức giá là số không âm.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref
          .read(usagePricesProvider.notifier)
          .save(
            widget.model,
            UsagePrice(
              input: values[0]!,
              output: values[1]!,
              cacheRead: values[2]!,
              cacheWrite: values[3]!,
            ),
          );
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Không lưu được bảng giá. Hãy thử lại.';
        });
      }
    }
  }
}
