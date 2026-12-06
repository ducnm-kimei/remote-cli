import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/outbox/outbox_controller.dart';
import '../../core/storage/cleanup_settings.dart';
import '../../ui/shell/session_selection.dart';
import '../servers/server_repository.dart';
import 'backend_lanes.dart';
import 'bridge_connection_provider.dart';
import 'lane_state.dart';
import 'lanes_controller.dart';
import 'session_cleanup.dart';
import 'session_preferences.dart';

String diskSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

Future<void> openCleanup(BuildContext context, {String? serverId}) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CleanupScreen(initialServerId: serverId),
      ),
    );

class CleanupScreen extends ConsumerStatefulWidget {
  const CleanupScreen({super.key, this.initialServerId});
  final String? initialServerId;
  @override
  ConsumerState<CleanupScreen> createState() => _CleanupScreenState();
}

class _CleanupScreenState extends ConsumerState<CleanupScreen> {
  late String? _server = widget.initialServerId;
  AgentBackendId? _backend;
  int _hours = 24;
  bool _working = false;
  String? _report;
  final _undo = <({SessionKey key, Lane lane})>[];

  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(serverRepositoryProvider).asData?.value ?? [];
    final preferences =
        ref.watch(sessionPreferencesProvider).asData?.value ??
        const SessionPreferences();
    final connections = ref.watch(connectionManagerProvider);
    final settings =
        ref.watch(cleanupSettingsProvider).asData?.value ??
        const <String, int>{};
    ref.watch(selectedSessionProvider);
    final candidates = <({SessionKey key, Lane lane})>[];
    final service = ref.read(sessionCleanupProvider);
    final states = {
      for (final profile in profiles)
        profile.id: ref.watch(allBackendLanesProvider(profile.id)),
    };
    for (final profile in profiles) {
      ref.watch(outboxControllerProvider(profile.id));
      if ((_server != null && _server != profile.id) ||
          connections[profile.id]?.status != ConnectionStatus.ready) {
        continue;
      }
      final state = states[profile.id]!;
      for (final lane in state.lanes.values) {
        final key = (serverId: profile.id, sessionId: lane.key);
        if ((_backend == null || _backend == lane.backend) &&
            !state.childSessionIds.contains(lane.key) &&
            service.protection(key, lane) == null &&
            cleanupEligible(
              lane,
              preferences.flags(key),
              DateTime.now().toUtc(),
              Duration(hours: _hours),
            )) {
          candidates.add((key: key, lane: lane));
        }
      }
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Dọn dẹp')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'Lưu trữ ẩn phiên khỏi danh sách, giữ nguyên hội thoại và có thể hoàn tác.',
          ),
          DropdownButtonFormField<String>(
            key: const ValueKey('cleanup-server'),
            initialValue: _server ?? '',
            decoration: const InputDecoration(labelText: 'Server'),
            items: [
              const DropdownMenuItem(
                value: '',
                child: Text('Mọi server đang kết nối'),
              ),
              for (final profile in profiles)
                DropdownMenuItem(value: profile.id, child: Text(profile.name)),
            ],
            onChanged: _working
                ? null
                : (value) =>
                      setState(() => _server = value == '' ? null : value),
          ),
          DropdownButtonFormField<String>(
            initialValue: '',
            decoration: const InputDecoration(labelText: 'CLI'),
            items: [
              const DropdownMenuItem(value: '', child: Text('Mọi CLI')),
              for (final backend in AgentBackendId.values)
                DropdownMenuItem(
                  value: backend.name,
                  child: Text(backend.label),
                ),
            ],
            onChanged: _working
                ? null
                : (value) => setState(
                    () => _backend = value == ''
                        ? null
                        : AgentBackendId.values.byName(value!),
                  ),
          ),
          DropdownButtonFormField<int>(
            key: const ValueKey('cleanup-age'),
            initialValue: _hours,
            decoration: const InputDecoration(labelText: 'Không hoạt động hơn'),
            items: [
              for (final hours in [24, 72, 168])
                DropdownMenuItem(
                  value: hours,
                  child: Text('${hours ~/ 24} ngày'),
                ),
            ],
            onChanged: _working
                ? null
                : (value) => setState(() => _hours = value!),
          ),
          const SizedBox(height: 16),
          Text(
            '${candidates.length} phiên có thể lưu trữ trong danh sách đã tải',
            key: const ValueKey('cleanup-preview-count'),
          ),
          for (final backend in AgentBackendId.values)
            Text(
              '${backend.label}: ${candidates.where((entry) => entry.lane.backend == backend).length}',
            ),
          const Text(
            'Bỏ qua phiên đang chạy/chờ, được ghim, đang mở và còn tin trong outbox. opencode cũ không hỗ trợ sẽ được báo và bỏ qua.',
          ),
          for (final profile in profiles)
            if (_server == null || _server == profile.id)
              TextButton(
                onPressed: _working
                    ? null
                    : () => ref
                          .read(lanesControllerProvider(profile.id).notifier)
                          .loadMoreClaude(),
                child: Text('Tải thêm phiên · ${profile.name}'),
              ),
          FilledButton(
            key: const ValueKey('cleanup-archive'),
            onPressed: _working || candidates.isEmpty
                ? null
                : () => _archive(candidates),
            child: Text('Lưu trữ ${candidates.length} phiên'),
          ),
          if (_undo.isNotEmpty)
            TextButton(
              onPressed: _working ? null : _restore,
              child: Text('Hoàn tác lưu trữ ${_undo.length} phiên'),
            ),
          if (_report != null)
            Text(_report!, key: const ValueKey('cleanup-report')),
          const Divider(),
          ListTile(
            title: const Text('Giải phóng dung lượng'),
            subtitle: const Text(
              'Xem dung lượng tạo phẩm và transcript đã lưu trữ; chọn mục trước khi xoá thật.',
            ),
            leading: const Icon(Icons.storage),
            onTap: _working
                ? null
                : () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          DiskCleanupScreen(initialServerId: _server),
                    ),
                  ),
          ),
          const Divider(),
          const Text('Cài đặt tự gom vào “Đã xong” (không xoá dữ liệu)'),
          for (final profile in profiles)
            if (_server == null || _server == profile.id)
              DropdownButtonFormField<int>(
                key: ValueKey(
                  'completed-hours-${profile.id}-${settings[profile.id] ?? 24}',
                ),
                initialValue: settings[profile.id] ?? 24,
                decoration: InputDecoration(labelText: profile.name),
                items: [
                  for (final entry in const {
                    6: '6 giờ',
                    24: '24 giờ',
                    72: '3 ngày',
                    168: '7 ngày',
                    0: 'Không bao giờ',
                  }.entries)
                    DropdownMenuItem(
                      value: entry.key,
                      child: Text(entry.value),
                    ),
                ],
                onChanged: (value) => ref
                    .read(cleanupSettingsProvider.notifier)
                    .setHours(profile.id, value!),
              ),
          const Text(
            'Phiên tạo từ app chỉ gom sau 7 ngày; phiên vừa mở gần đây được giữ ở danh sách chính. Không tự xoá thật.',
          ),
        ],
      ),
    );
  }

  Future<void> _archive(List<({SessionKey key, Lane lane})> candidates) async {
    setState(() {
      _working = true;
      _report = null;
    });
    final errors = <String>[];
    for (final entry in candidates) {
      try {
        final current = ref
            .read(allBackendLanesProvider(entry.key.serverId))
            .lanes[entry.lane.key];
        final flags =
            ref
                .read(sessionPreferencesProvider)
                .asData
                ?.value
                .flags(entry.key) ??
            const SessionFlags();
        if (current == null ||
            !cleanupEligible(
              current,
              flags,
              DateTime.now().toUtc(),
              Duration(hours: _hours),
            )) {
          errors.add('Phiên vừa thay đổi; đã bỏ qua.');
          continue;
        }
        await ref
            .read(sessionCleanupProvider)
            .setArchived(entry.key, current, true, bulk: true);
        _undo.add(entry);
      } on StateError catch (error) {
        errors.add(error.message);
      } catch (_) {
        errors.add('Không lưu trữ được một phiên; hãy thử lại.');
      }
      if (!mounted) return;
    }
    if (mounted) {
      setState(() {
        _working = false;
        _report =
            'Đã lưu trữ ${_undo.length} phiên. ${errors.length} mục bỏ qua/lỗi. ${errors.toSet().join(' ')}';
      });
    }
  }

  Future<void> _restore() async {
    setState(() => _working = true);
    for (final entry in List.of(_undo)) {
      try {
        await ref
            .read(sessionCleanupProvider)
            .setArchived(entry.key, entry.lane, false);
        _undo.remove(entry);
      } catch (_) {
        /* Retain failed entries so undo can be retried. */
      }
      if (!mounted) return;
    }
    if (mounted) {
      setState(() {
        _working = false;
        _report = _undo.isEmpty
            ? 'Đã khôi phục các phiên; hội thoại được giữ nguyên.'
            : 'Còn ${_undo.length} phiên chưa khôi phục; hãy thử lại.';
      });
    }
  }
}

class DiskCleanupItem {
  const DiskCleanupItem({
    required this.id,
    required this.sessionId,
    required this.kind,
    required this.bytes,
    this.protectedReason,
    this.title,
  });
  factory DiskCleanupItem.fromJson(
    Map<String, dynamic> json, {
    String? localReason,
  }) => DiskCleanupItem(
    id: json['id'] as String,
    sessionId: json['sessionId'] as String,
    kind: json['kind'] as String,
    bytes: json['bytes'] as int,
    protectedReason: localReason ?? json['protectedReason'] as String?,
    title: json['title'] as String?,
  );
  final String id;
  final String sessionId;
  final String kind;
  final int bytes;
  final String? protectedReason;
  final String? title;
}

class DiskCleanupScreen extends ConsumerStatefulWidget {
  const DiskCleanupScreen({super.key, this.initialServerId});
  final String? initialServerId;
  @override
  ConsumerState<DiskCleanupScreen> createState() => _DiskCleanupScreenState();
}

class _DiskCleanupScreenState extends ConsumerState<DiskCleanupScreen> {
  late String? _server = widget.initialServerId;
  int _days = 1;
  String? _cursor;
  List<Map<String, dynamic>> _rows = [];
  int? _free;
  bool _loading = false;
  String? _error;

  Future<void> _scan({bool more = false}) async {
    final server = _server;
    if (server == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final backends = await ref.read(bridgeBackendsProvider(server).future);
      if (backends?.clients[AgentBackendId.claude]?.diskCleanup != true) {
        throw StateError(
          'Server chưa hỗ trợ ước tính/dọn dung lượng. Hãy cập nhật bridge.',
        );
      }
      final page = await backends!.connection.client.diskPage(
        hours: _days * 24,
        before: more ? _cursor : null,
      );
      if (!mounted) return;
      setState(() {
        _rows = [
          if (more) ..._rows,
          ...bridgeList(page['items'], (row) => row),
        ];
        _cursor = page['nextCursor'] as String?;
        _free = page['freeBytes'] as int?;
      });
    } on StateError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Không quét được dung lượng. Hãy kiểm tra kết nối.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(serverRepositoryProvider).asData?.value ?? [];
    ref.watch(sessionPreferencesProvider);
    ref.watch(selectedSessionProvider);
    if (_server != null) {
      ref.watch(outboxControllerProvider(_server!));
      ref.watch(allBackendLanesProvider(_server!));
    }
    final service = ref.read(sessionCleanupProvider);
    final items = [
      for (final row in _rows)
        DiskCleanupItem.fromJson(
          row,
          localReason: service.protection(
            (serverId: _server!, sessionId: 'claude:${row['sessionId']}'),
            ref
                .read(allBackendLanesProvider(_server!))
                .lanes['claude:${row['sessionId']}'],
          ),
        ),
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('Giải phóng dung lượng')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          DropdownButtonFormField<String>(
            initialValue: _server,
            decoration: const InputDecoration(labelText: 'Server'),
            items: [
              for (final profile in profiles)
                DropdownMenuItem(value: profile.id, child: Text(profile.name)),
            ],
            onChanged: _loading
                ? null
                : (value) => setState(() {
                    _server = value;
                    _rows = [];
                    _cursor = null;
                    _free = null;
                  }),
          ),
          DropdownButtonFormField<int>(
            initialValue: _days,
            decoration: const InputDecoration(
              labelText: 'Phiên đã xong cũ hơn',
            ),
            items: [
              for (final days in [1, 3, 7])
                DropdownMenuItem(value: days, child: Text('$days ngày')),
            ],
            onChanged: _loading
                ? null
                : (value) => setState(() {
                    _days = value!;
                    _rows = [];
                    _cursor = null;
                  }),
          ),
          TextButton(
            onPressed: _loading || _server == null ? null : _scan,
            child: Text(_loading ? 'Đang ước tính…' : 'Ước tính dung lượng'),
          ),
          if (_cursor != null)
            TextButton(
              onPressed: _loading ? null : () => _scan(more: true),
              child: const Text('Quét trang tiếp theo'),
            ),
          if (_error != null) Text(_error!),
          if (_free != null) Text('Ổ trống trước khi dọn: ${diskSize(_free!)}'),
          const Text(
            'Ước tính chỉ dùng kích thước tệp; không tải nội dung hội thoại. Transcript chỉ chọn được sau khi lưu trữ. Chưa hỗ trợ dọn dung lượng opencode/Antigravity.',
          ),
          DiskCleanupPanel(
            key: ValueKey(
              '$_server/$_days/${_rows.map((row) => row['id']).join(',')}',
            ),
            items: items,
            onDelete: (selected) async {
              final server = _server!;
              final protected = <String>[];
              for (final item in items) {
                final key = (
                  serverId: server,
                  sessionId: 'claude:${item.sessionId}',
                );
                final lane = ref
                    .read(allBackendLanesProvider(server))
                    .lanes[key.sessionId];
                if (service.protection(key, lane) != null) {
                  protected.add(item.sessionId);
                }
              }
              final backends = await ref.read(
                bridgeBackendsProvider(server).future,
              );
              if (backends == null) throw StateError('Server chưa kết nối.');
              return backends.connection.client.deleteDisk(
                selected.map((item) => item.id).toList(),
                protected,
              );
            },
          ),
        ],
      ),
    );
  }
}

class DiskCleanupPanel extends StatefulWidget {
  const DiskCleanupPanel({
    super.key,
    required this.items,
    required this.onDelete,
  });
  final List<DiskCleanupItem> items;
  final Future<Map<String, dynamic>> Function(List<DiskCleanupItem>) onDelete;
  @override
  State<DiskCleanupPanel> createState() => _DiskCleanupPanelState();
}

class _DiskCleanupPanelState extends State<DiskCleanupPanel> {
  late final Set<String> _selected = {
    for (final item in widget.items)
      if (item.kind != 'transcript' && item.protectedReason == null) item.id,
  };
  final _deleted = <String>{};
  bool _working = false;
  String? _report;

  @override
  Widget build(BuildContext context) {
    final groups = <String, List<DiskCleanupItem>>{};
    for (final item in widget.items.where(
      (item) => !_deleted.contains(item.id),
    )) {
      groups.putIfAbsent(item.kind, () => []).add(item);
    }
    final entries = groups.entries.toList()
      ..sort(
        (a, b) => b.value
            .fold<int>(0, (sum, item) => sum + item.bytes)
            .compareTo(a.value.fold<int>(0, (sum, item) => sum + item.bytes)),
      );
    final selected = widget.items
        .where(
          (item) =>
              _selected.contains(item.id) &&
              !_deleted.contains(item.id) &&
              item.protectedReason == null,
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final group in entries) ...[
          CheckboxListTile(
            title: Text(switch (group.key) {
              'jobsTmp' => 'Tạo phẩm job (jobs/*/tmp)',
              'sessionChildren' => 'Thư mục con phiên (subagents/tool-results)',
              _ => 'Transcript phiên đã lưu trữ',
            }),
            subtitle: Text(
              '${group.value.map((item) => item.sessionId).toSet().length} phiên · ${diskSize(group.value.fold<int>(0, (sum, item) => sum + item.bytes))}',
            ),
            value: group.value.any(
              (item) =>
                  _selected.contains(item.id) && item.protectedReason == null,
            ),
            onChanged:
                _working ||
                    group.value.every((item) => item.protectedReason != null)
                ? null
                : (value) => setState(() {
                    for (final item in group.value.where(
                      (item) => item.protectedReason == null,
                    )) {
                      if (value == true) {
                        _selected.add(item.id);
                      } else {
                        _selected.remove(item.id);
                      }
                    }
                  }),
          ),
          for (var index = 0; index < group.value.length; index++)
            CheckboxListTile(
              key: ValueKey('disk-item-${group.value[index].id}'),
              title: Text(
                '${group.value[index].title ?? group.value[index].sessionId} · ${diskSize(group.value[index].bytes)}',
              ),
              subtitle: group.value[index].protectedReason == null
                  ? null
                  : Text(group.value[index].protectedReason!),
              value:
                  group.value[index].protectedReason == null &&
                  _selected.contains(group.value[index].id),
              onChanged: _working || group.value[index].protectedReason != null
                  ? null
                  : (value) => setState(() {
                      if (value == true) {
                        _selected.add(group.value[index].id);
                      } else {
                        _selected.remove(group.value[index].id);
                      }
                    }),
            ),
        ],
        FilledButton(
          key: const ValueKey('disk-delete'),
          onPressed: _working || selected.isEmpty
              ? null
              : () => _delete(selected),
          child: Text(
            'Xoá để giải phóng · ${diskSize(selected.fold<int>(0, (sum, item) => sum + item.bytes))}',
          ),
        ),
        if (_report != null) Text(_report!, key: const ValueKey('disk-result')),
      ],
    );
  }

  Future<void> _delete(List<DiskCleanupItem> selected) async {
    final bytes = selected.fold<int>(0, (sum, item) => sum + item.bytes);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Xoá vĩnh viễn ${selected.length} mục?'),
        content: Text(
          'Dung lượng ước tính ${diskSize(bytes)}. Xoá thật các mục đã chọn; không thể hoàn tác.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xoá vĩnh viễn'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _working = true);
    try {
      final current = selected
          .where(
            (item) => widget.items.any(
              (row) => row.id == item.id && row.protectedReason == null,
            ),
          )
          .toList();
      if (current.isEmpty) {
        throw StateError('Các phiên vừa được bảo vệ; hãy quét lại.');
      }
      final result = await widget.onDelete(current);
      if (!mounted) return;
      final rows = bridgeList(result['results'], (row) => row);
      setState(() {
        _deleted.addAll(
          rows
              .where((row) => row['deleted'] == true)
              .map((row) => row['id'] as String),
        );
        _report =
            'Đã xoá ${result['deletedCount']} mục · đã giải phóng ${diskSize(result['freedBytes'] as int)}. '
            'Ổ trống sau khi dọn: ${result['freeBytesAfter'] is int ? diskSize(result['freeBytesAfter'] as int) : 'chưa đo được'}. '
            '${rows.where((row) => row['error'] != null).map((row) => bridgeObject(row['error'])['message']).join(' ')}';
      });
    } catch (_) {
      if (mounted) {
        setState(
          () => _report = 'Không xoá được. Hãy quét lại để xem kết quả từng mục trước khi thử lại.',
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }
}
