import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../../ui/theme/ios_theme.dart';
import '../lanes/bridge_connection_provider.dart';
import '../servers/server_repository.dart';

String formatSystemBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const kb = 1024.0;
  const mb = kb * 1024;
  const gb = mb * 1024;
  const tb = gb * 1024;
  if (bytes >= tb) return '${(bytes / tb).toStringAsFixed(1)} TB';
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
  if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(0)} MB';
  if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(0)} KB';
  return '$bytes B';
}

String formatSystemUptime(int? seconds) {
  if (seconds == null || seconds < 0) return '—';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) return '$days ngày $hours giờ';
  if (hours > 0) return '$hours giờ $minutes phút';
  return '$minutes phút';
}

String formatBatteryStatus(String status) {
  switch (status.toLowerCase()) {
    case 'charging':
      return 'Đang sạc';
    case 'discharging':
      return 'Đang dùng pin';
    case 'full':
      return 'Pin đầy';
    case 'not charging':
      return 'Cắm nguồn';
    default:
      return status.isEmpty ? '' : status;
  }
}

String _formatClock(DateTime dt) {
  final h = dt.hour.toString().padLeft(2, '0');
  final m = dt.minute.toString().padLeft(2, '0');
  final s = dt.second.toString().padLeft(2, '0');
  return '$h:$m:$s';
}

enum _ProcessSort { cpu, memory }

class SystemScreen extends ConsumerStatefulWidget {
  const SystemScreen({
    super.key,
    this.pollInterval = const Duration(seconds: 3),
    this.statsFetcher,
  });

  final Duration pollInterval;
  final Future<SystemStats> Function(String serverId)? statsFetcher;

  @override
  ConsumerState<SystemScreen> createState() => _SystemScreenState();
}

class _SystemScreenState extends ConsumerState<SystemScreen>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _isVisible = false;
  bool _isResumed = true;
  bool _fetching = false;
  String? _selectedServerId;
  _ProcessSort _sort = _ProcessSort.cpu;
  SystemStats? _stats;
  String? _error;
  DateTime? _updatedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible != _isVisible) {
      _isVisible = visible;
      _syncPolling(fetchNow: visible);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed != _isResumed) {
      _isResumed = resumed;
      _syncPolling(fetchNow: resumed && _isVisible);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  void _syncPolling({required bool fetchNow}) {
    _timer?.cancel();
    _timer = null;
    if (!_isVisible || !_isResumed) return;
    if (fetchNow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_refresh());
      });
    }
    _timer = Timer.periodic(widget.pollInterval, (_) {
      if (mounted && _isVisible && _isResumed && !_fetching) {
        unawaited(_refresh(silent: true));
      }
    });
  }

  List<String> _readyServerIds() {
    final connections = ref.read(connectionManagerProvider);
    final servers = ref.read(serverRepositoryProvider).asData?.value ?? [];
    final ordered = <String>[];
    for (final server in servers) {
      if (connections[server.id]?.status == ConnectionStatus.ready) {
        ordered.add(server.id);
      }
    }
    for (final entry in connections.entries) {
      if (entry.value.status == ConnectionStatus.ready &&
          !ordered.contains(entry.key)) {
        ordered.add(entry.key);
      }
    }
    return ordered;
  }

  String? _resolveServerId(List<String> readyIds) {
    if (readyIds.isEmpty) return null;
    if (_selectedServerId != null && readyIds.contains(_selectedServerId)) {
      return _selectedServerId;
    }
    return readyIds.first;
  }

  Future<void> _refresh({bool silent = false}) async {
    if (_fetching) return;
    final readyIds = _readyServerIds();
    final serverId = _resolveServerId(readyIds);
    if (serverId == null) {
      if (mounted && (_stats != null || _error != null)) {
        setState(() {
          _stats = null;
          _error = null;
          _updatedAt = null;
        });
      }
      return;
    }
    _fetching = true;
    try {
      final SystemStats result;
      if (widget.statsFetcher != null) {
        result = await widget.statsFetcher!(serverId);
      } else {
        final client = ref
            .read(bridgeTransportProvider(serverId))
            .asData
            ?.value
            ?.client;
        if (client == null) {
          if (mounted && !silent) {
            setState(() {
              _error = 'Đang khởi tạo kết nối bridge…';
            });
          }
          return;
        }
        result = await client.systemStats();
      }
      if (!mounted) return;
      setState(() {
        _selectedServerId = serverId;
        _stats = result;
        _error = null;
        _updatedAt = DateTime.now();
      });
    } on RcBridgeException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.status == 404
            ? 'Bridge trên server chưa hỗ trợ xem thông số hệ thống. Hãy cập nhật bridge.'
            : error.message;
      });
    } catch (_) {
      if (!mounted) return;
      if (!silent || _stats == null) {
        setState(() {
          _error = 'Không lấy được thông số từ server.';
        });
      }
    } finally {
      _fetching = false;
    }
  }

  Color _usageColor(BuildContext context, double percent) {
    if (percent >= 85) return IosColors.resolve(IosColors.destructive, context);
    if (percent >= 60) return IosColors.warning;
    return IosColors.resolve(IosColors.success, context);
  }

  Widget _card(BuildContext context, {required Widget child, Key? key}) =>
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        child: Container(
          key: key,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: IosColors.resolve(IosColors.cell, context),
            borderRadius: BorderRadius.circular(12),
          ),
          child: child,
        ),
      );

  Widget _progressBar(BuildContext context, double percent) {
    final clamped = (percent / 100.0).clamp(0.0, 1.0);
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: Container(
        height: 8,
        color: IosColors.resolve(
          IosColors.separator,
          context,
        ).withValues(alpha: 0.4),
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: clamped,
          child: Container(color: _usageColor(context, percent)),
        ),
      ),
    );
  }

  Widget _buildOverviewCard(
    BuildContext context,
    SystemStats stats,
    Color secondary,
  ) {
    final battery = stats.battery;
    final batteryStatus = battery == null
        ? ''
        : formatBatteryStatus(battery.status);
    return _card(
      context,
      key: const ValueKey('system-overview-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.dns_outlined,
                size: 20,
                color: IosColors.resolve(IosColors.accent, context),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  stats.hostname.isNotEmpty ? stats.hostname : 'Server',
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_updatedAt != null)
                Text(
                  _formatClock(_updatedAt!),
                  style: TextStyle(fontSize: 12, color: secondary),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            [
              if (stats.os.isNotEmpty) stats.os,
              if (stats.arch.isNotEmpty) stats.arch,
            ].join(' · '),
            style: TextStyle(fontSize: 13, color: secondary),
          ),
          if (stats.kernel.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              'Kernel ${stats.kernel}',
              style: TextStyle(fontSize: 12, color: secondary),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            children: [
              _chip(
                context,
                Icons.schedule_outlined,
                'Uptime: ${formatSystemUptime(stats.uptimeSeconds)}',
              ),
              if (battery != null)
                _chip(
                  context,
                  Icons.battery_std_outlined,
                  batteryStatus.isNotEmpty
                      ? '${battery.percent}% · $batteryStatus'
                      : '${battery.percent}%',
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, IconData icon, String text) {
    final secondary = IosColors.resolve(IosColors.secondaryLabel, context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: IosColors.resolve(IosColors.groupedBackground, context),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: secondary),
          const SizedBox(width: 4),
          Text(text, style: TextStyle(fontSize: 12, color: secondary)),
        ],
      ),
    );
  }

  Widget _buildCpuCard(
    BuildContext context,
    SystemCpuStats cpu,
    Color secondary,
  ) {
    final pct = cpu.percent ?? 0;
    final loadText = cpu.loadAvg.isNotEmpty
        ? cpu.loadAvg.map((v) => v.toStringAsFixed(2)).join(' / ')
        : '—';
    return _card(
      context,
      key: const ValueKey('system-cpu-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                'CPU',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              Text(
                '${cpu.cores} nhân',
                style: TextStyle(fontSize: 12, color: secondary),
              ),
              const Spacer(),
              if (cpu.temperatureC != null) ...[
                Text(
                  '${cpu.temperatureC!.toStringAsFixed(0)}°C',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: cpu.temperatureC! >= 80
                        ? IosColors.resolve(IosColors.destructive, context)
                        : secondary,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Text(
                cpu.percent != null ? '${pct.toStringAsFixed(1)}%' : '—',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: _usageColor(context, pct),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _progressBar(context, pct),
          const SizedBox(height: 8),
          Text(
            'Load average (1m / 5m / 15m): $loadText',
            style: TextStyle(fontSize: 12, color: secondary),
          ),
        ],
      ),
    );
  }

  Widget _buildMemoryCard(
    BuildContext context,
    SystemMemoryStats mem,
    Color secondary,
  ) => _card(
    context,
    key: const ValueKey('system-memory-card'),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'RAM',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            Text(
              '${formatSystemBytes(mem.usedBytes)} / ${formatSystemBytes(mem.totalBytes)}',
              style: TextStyle(fontSize: 13, color: secondary),
            ),
            const SizedBox(width: 8),
            Text(
              '${mem.percent.toStringAsFixed(1)}%',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: _usageColor(context, mem.percent),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _progressBar(context, mem.percent),
        const SizedBox(height: 6),
        Text(
          'Khả dụng: ${formatSystemBytes(mem.availableBytes)}',
          style: TextStyle(fontSize: 12, color: secondary),
        ),
        if (mem.swapTotalBytes > 0) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Text(
                'Swap',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: secondary,
                ),
              ),
              const Spacer(),
              Text(
                '${formatSystemBytes(mem.swapUsedBytes)} / ${formatSystemBytes(mem.swapTotalBytes)} (${mem.swapPercent.toStringAsFixed(1)}%)',
                style: TextStyle(fontSize: 12, color: secondary),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _progressBar(context, mem.swapPercent),
        ],
      ],
    ),
  );

  Widget _buildDisksCard(
    BuildContext context,
    List<SystemDiskStats> disks,
    Color secondary,
  ) => _card(
    context,
    key: const ValueKey('system-disk-card'),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Ổ đĩa',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        for (var i = 0; i < disks.length; i++) ...[
          SizedBox(height: i == 0 ? 10 : 14),
          Row(
            children: [
              Text(
                disks[i].mount,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              Text(
                '${formatSystemBytes(disks[i].usedBytes)} / ${formatSystemBytes(disks[i].totalBytes)}',
                style: TextStyle(fontSize: 12, color: secondary),
              ),
              const SizedBox(width: 8),
              Text(
                '${disks[i].percent.toStringAsFixed(1)}%',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: _usageColor(context, disks[i].percent),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _progressBar(context, disks[i].percent),
          const SizedBox(height: 4),
          Text(
            'Còn trống: ${formatSystemBytes(disks[i].freeBytes)}',
            style: TextStyle(fontSize: 12, color: secondary),
          ),
        ],
      ],
    ),
  );

  Widget _buildProcessesCard(
    BuildContext context,
    SystemStats stats,
    Color secondary,
  ) {
    final rows = _sort == _ProcessSort.cpu ? stats.topCpu : stats.topMemory;
    return _card(
      context,
      key: const ValueKey('system-processes-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Top tiến trình',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
              ),
              CupertinoSlidingSegmentedControl<_ProcessSort>(
                key: const ValueKey('system-process-sort'),
                groupValue: _sort,
                children: const {
                  _ProcessSort.cpu: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    child: Text('CPU', style: TextStyle(fontSize: 12)),
                  ),
                  _ProcessSort.memory: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    child: Text('RAM', style: TextStyle(fontSize: 12)),
                  ),
                },
                onValueChanged: (value) {
                  if (value != null) setState(() => _sort = value);
                },
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (rows.isEmpty)
            Text(
              'Không có dữ liệu tiến trình.',
              style: TextStyle(fontSize: 13, color: secondary),
            )
          else
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0)
                Container(
                  height: 1 / MediaQuery.devicePixelRatioOf(context),
                  margin: const EdgeInsets.symmetric(vertical: 8),
                  color: IosColors.resolve(IosColors.separator, context),
                ),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          rows[i].name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        Text(
                          'PID ${rows[i].pid}',
                          style: TextStyle(fontSize: 11, color: secondary),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${rows[i].cpuPercent.toStringAsFixed(1)}%',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: _sort == _ProcessSort.cpu
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: _sort == _ProcessSort.cpu
                          ? IosColors.resolve(IosColors.label, context)
                          : secondary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 68,
                    child: Text(
                      formatSystemBytes(rows[i].memoryBytes),
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: _sort == _ProcessSort.memory
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: _sort == _ProcessSort.memory
                            ? IosColors.resolve(IosColors.label, context)
                            : secondary,
                      ),
                    ),
                  ),
                ],
              ),
            ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final connections = ref.watch(connectionManagerProvider);
    final servers = ref.watch(serverRepositoryProvider).asData?.value ?? [];
    final names = {for (final s in servers) s.id: s.name};
    final readyIds = <String>[
      for (final s in servers)
        if (connections[s.id]?.status == ConnectionStatus.ready) s.id,
      for (final entry in connections.entries)
        if (entry.value.status == ConnectionStatus.ready &&
            !servers.any((s) => s.id == entry.key))
          entry.key,
    ];
    final activeServerId = _resolveServerId(readyIds);
    // Keep bridge transport alive while viewing this server.
    if (activeServerId != null && widget.statsFetcher == null) {
      ref.watch(bridgeTransportProvider(activeServerId));
    }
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
          key: const PageStorageKey('system-scroll'),
          physics: const AlwaysScrollableScrollPhysics(
            parent: BouncingScrollPhysics(),
          ),
          slivers: [
            const CupertinoSliverNavigationBar(
              automaticallyImplyLeading: false,
              largeTitle: Text('System'),
            ),
            CupertinoSliverRefreshControl(onRefresh: _refresh),
            SliverSafeArea(
              top: false,
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (readyIds.length > 1 && activeServerId != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                        child: CupertinoSlidingSegmentedControl<String>(
                          key: const ValueKey('system-server-picker'),
                          groupValue: activeServerId,
                          children: {
                            for (final id in readyIds)
                              id: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                  horizontal: 8,
                                ),
                                child: Text(
                                  names[id] ?? id,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                          },
                          onValueChanged: (id) {
                            if (id != null && id != _selectedServerId) {
                              setState(() {
                                _selectedServerId = id;
                                _stats = null;
                                _error = null;
                              });
                              unawaited(_refresh());
                            }
                          },
                        ),
                      ),
                    if (activeServerId == null)
                      _card(
                        context,
                        key: const ValueKey('system-empty'),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Chưa kết nối server nào',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Kết nối tới một server ở tab Connect để theo dõi CPU, RAM, ổ đĩa và tiến trình.',
                              style: TextStyle(fontSize: 13, color: secondary),
                            ),
                          ],
                        ),
                      )
                    else if (_error != null && _stats == null)
                      _card(
                        context,
                        key: const ValueKey('system-error'),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _error!,
                              style: TextStyle(
                                fontSize: 14,
                                color: IosColors.resolve(
                                  IosColors.destructive,
                                  context,
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            CupertinoButton(
                              padding: EdgeInsets.zero,
                              onPressed: _refresh,
                              child: const Text('Thử lại'),
                            ),
                          ],
                        ),
                      )
                    else if (_stats == null)
                      const Padding(
                        padding: EdgeInsets.only(top: 48),
                        child: Center(child: CupertinoActivityIndicator()),
                      )
                    else ...[
                      _buildOverviewCard(context, _stats!, secondary),
                      _buildCpuCard(context, _stats!.cpu, secondary),
                      _buildMemoryCard(context, _stats!.memory, secondary),
                      if (_stats!.disks.isNotEmpty)
                        _buildDisksCard(context, _stats!.disks, secondary),
                      _buildProcessesCard(context, _stats!, secondary),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                        child: Text(
                          'Tự động cập nhật mỗi ${widget.pollInterval.inSeconds} giây khi đang mở tab System.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12, color: secondary),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
