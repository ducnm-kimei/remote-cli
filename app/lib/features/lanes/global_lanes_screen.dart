import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show
        Icons,
        Dismissible,
        DismissDirection,
        LinearProgressIndicator,
        Material,
        ScaffoldMessenger,
        SnackBar;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/request_failure.dart';
import '../../ui/shell/session_selection.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_page.dart';
import '../../ui/widgets/grouped_section.dart';
import '../../ui/widgets/pill.dart';
import '../../ui/widgets/status_dot.dart';
import '../handoff/handoff_controller.dart';
import '../chat/chat_controller.dart';
import '../lanes/lane_state.dart';
import '../servers/server_profile.dart';
import '../servers/server_repository.dart';
import 'lanes_controller.dart';
import 'session_actions.dart';
import 'session_preferences.dart';
import 'stale_lane_monitor.dart';
import '../../core/notify/notification_banner.dart';

String _relativeUpdatedAt(DateTime updatedAt, DateTime now) {
  final elapsed = now.difference(updatedAt);
  if (updatedAt.millisecondsSinceEpoch == 0) return 'Chưa rõ thời gian';
  if (elapsed.inMinutes < 1) return 'Vừa xong';
  if (elapsed.inHours < 1) return '${elapsed.inMinutes} phút trước';
  if (elapsed.inDays < 1) return '${elapsed.inHours} giờ trước';
  return '${elapsed.inDays} ngày trước';
}

class GlobalLanesScreen extends ConsumerStatefulWidget {
  const GlobalLanesScreen({super.key, this.initialServerId});

  final String? initialServerId;

  @override
  ConsumerState<GlobalLanesScreen> createState() => _GlobalLanesScreenState();
}

class _ServerLanes {
  const _ServerLanes(this.profile, this.connection, this.state);
  final ServerProfile profile;
  final ServerConnection connection;
  final LaneState state;
}

class _SessionEntry {
  const _SessionEntry(this.server, this.lane, this.flags);
  final _ServerLanes server;
  final Lane lane;
  final SessionFlags flags;

  SessionKey get key => (serverId: server.profile.id, sessionId: lane.id);
}

class _GlobalLanesScreenState extends ConsumerState<GlobalLanesScreen> {
  final _search = TextEditingController();
  String? _filter;
  bool _editing = false;
  bool _showArchived = false;
  final Set<String> _selected = {};
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _filter = widget.initialServerId;
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant GlobalLanesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialServerId != widget.initialServerId) {
      _filter = widget.initialServerId;
    }
  }

  @override
  void dispose() {
    _clock?.cancel();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final profiles =
        ref.watch(serverRepositoryProvider).asData?.value ??
        const <ServerProfile>[];
    final connections = ref.watch(connectionManagerProvider);
    final preferences =
        ref.watch(sessionPreferencesProvider).asData?.value ??
        const SessionPreferences();
    final serverIds = {
      ...profiles.map((profile) => profile.id),
      ...connections.keys,
    };
    final servers = <_ServerLanes>[];
    for (final id in serverIds) {
      final connection = connections[id] ?? const ServerConnection();
      final profile = profiles.where((item) => item.id == id).firstOrNull;
      if (profile == null) continue;
      servers.add(
        _ServerLanes(profile, connection, ref.watch(visibleLanesProvider(id))),
      );
    }
    servers.sort(
      (a, b) =>
          a.profile.name.toLowerCase().compareTo(b.profile.name.toLowerCase()),
    );
    final selectedFilter = servers.any((server) => server.profile.id == _filter)
        ? _filter
        : null;
    final canCreate = servers.any(
      (server) =>
          (selectedFilter == null || selectedFilter == server.profile.id) &&
          server.connection.status == ConnectionStatus.ready,
    );
    final query = _search.text.trim().toLowerCase();
    final entries =
        <_SessionEntry>[
          for (final server in servers)
            if (selectedFilter == null || selectedFilter == server.profile.id)
              for (final lane in server.state.lanes.values)
                if (!server.state.childSessionIds.contains(lane.id))
                  _SessionEntry(
                    server,
                    lane,
                    preferences.flags((
                      serverId: server.profile.id,
                      sessionId: lane.id,
                    )),
                  ),
        ].where((entry) {
          if (query.isNotEmpty &&
              !'${entry.lane.title} ${_projectName(entry.server.state, entry.lane)} ${entry.lane.directory}'
                  .toLowerCase()
                  .contains(query)) {
            return false;
          }
          return true;
        }).toList();
    int compare(_SessionEntry a, _SessionEntry b) {
      final attention = (b.lane.needsAttention ? 1 : 0).compareTo(
        a.lane.needsAttention ? 1 : 0,
      );
      if (attention != 0) return attention;
      final busy = (b.lane.status == LaneStatus.busy ? 1 : 0).compareTo(
        a.lane.status == LaneStatus.busy ? 1 : 0,
      );
      if (busy != 0) return busy;
      return b.lane.updatedAt.compareTo(a.lane.updatedAt);
    }

    entries.sort(compare);
    final active = entries
        .where(
          (entry) => entry.lane.archivedAt == null && !entry.flags.archived,
        )
        .toList();
    final archived = entries
        .where((entry) => entry.lane.archivedAt != null || entry.flags.archived)
        .toList();
    final visible = active;
    final now = ref.read(staleLaneClockProvider)();
    final staleEntries = active
        .where(
          (entry) =>
              entry.server.connection.status == ConnectionStatus.ready &&
              staleLaneLabel(entry.lane, now) != null,
        )
        .toList();

    return GroupedPage(
      title: 'Chat',
      scrollKey: const PageStorageKey('global-lanes-scroll'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          CupertinoButton(
            key: const ValueKey('edit-sessions'),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            onPressed: () => setState(() {
              _editing = !_editing;
              _selected.clear();
            }),
            child: Text(_editing ? 'Xong' : 'Sửa'),
          ),
          CupertinoButton(
            key: const ValueKey('new-session'),
            minimumSize: const Size(44, 44),
            padding: EdgeInsets.zero,
            onPressed: canCreate ? _newSession : null,
            child: const Text('＋ Session mới'),
          ),
        ],
      ),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: CupertinoSearchTextField(
            key: const ValueKey('session-search'),
            controller: _search,
            placeholder: 'Tìm session',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: const Icon(Icons.cancel),
            onChanged: (_) => setState(() {}),
          ),
        ),
        if (selectedFilter != null)
          _connectionSummary(
            servers.firstWhere((server) => server.profile.id == selectedFilter),
          ),
        if (servers.isNotEmpty)
          SizedBox(
            height: 48,
            child: ListView(
              key: const ValueKey('server-filters'),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              scrollDirection: Axis.horizontal,
              children: [
                _filterChip('Tất cả', null, selectedFilter == null),
                for (final server in servers)
                  _filterChip(
                    server.profile.name,
                    server.profile.id,
                    selectedFilter == server.profile.id,
                  ),
              ],
            ),
          ),
        if (staleEntries.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: CupertinoButton.filled(
              key: const ValueKey('stop-unresponsive-lanes'),
              onPressed: () => _stopUnresponsive(staleEntries),
              child: Text(
                'Dừng các lane không phản hồi (${staleEntries.length})',
              ),
            ),
          ),
        if (servers.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              'Kết nối với một máy ở tab Connect để xem session.',
              textAlign: TextAlign.center,
            ),
          ),
        if (servers.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: CupertinoButton.filled(
              key: const ValueKey('new-session-primary'),
              onPressed: canCreate ? _newSession : null,
              child: const Text('＋ Session mới'),
            ),
          ),
        for (final server in servers)
          if (selectedFilter == null || selectedFilter == server.profile.id)
            _serverGroup(
              server,
              visible
                  .where(
                    (entry) => entry.server.profile.id == server.profile.id,
                  )
                  .toList(),
              showSummary: selectedFilter == null,
            ),
        if (active.isEmpty && servers.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(32),
            child: Text(
              query.isEmpty ? 'Chưa có session nào' : 'Không tìm thấy session.',
              textAlign: TextAlign.center,
            ),
          ),
        if (archived.isNotEmpty)
          GroupedSection(
            children: [
              CupertinoButton(
                key: const ValueKey('archived-sessions'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                onPressed: () => setState(() => _showArchived = !_showArchived),
                child: Row(
                  children: [
                    Expanded(child: Text('Đã lưu trữ (${archived.length})')),
                    Icon(
                      _showArchived ? Icons.expand_less : Icons.expand_more,
                      size: 20,
                    ),
                  ],
                ),
              ),
              if (_showArchived)
                for (var index = 0; index < archived.length; index++) ...[
                  if (index > 0)
                    Padding(
                      padding: const EdgeInsets.only(left: 16),
                      child: Container(
                        height: 1 / MediaQuery.devicePixelRatioOf(context),
                        color: IosColors.resolve(IosColors.separator, context),
                      ),
                    ),
                  _sessionRow(archived[index]),
                ],
            ],
          ),
        if (_editing && _selected.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
            child: Row(
              children: [
                Expanded(
                  child: CupertinoButton.filled(
                    onPressed: _bulkArchive,
                    child: Text('Lưu trữ (${_selected.length})'),
                  ),
                ),
                const SizedBox(width: 10),
                CupertinoButton(
                  onPressed: _bulkDelete,
                  child: const Text(
                    'Xoá',
                    style: TextStyle(color: IosColors.destructive),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _filterChip(String label, String? id, bool selected) => Padding(
    padding: const EdgeInsets.only(right: 6),
    child: CupertinoButton(
      key: ValueKey('filter-${id ?? 'all'}'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      minimumSize: const Size(44, 32),
      color: selected
          ? IosColors.resolve(IosColors.accent, context)
          : IosColors.resolve(CupertinoColors.systemGrey5, context),
      borderRadius: BorderRadius.circular(8),
      onPressed: () => setState(() => _filter = id),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 13,
          fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
          color: selected
              ? CupertinoColors.white
              : IosColors.resolve(IosColors.label, context),
        ),
      ),
    ),
  );

  Widget _connectionSummary(_ServerLanes server) {
    final ready = server.connection.status == ConnectionStatus.ready;
    final sessions = ref.watch(activeSessionsProvider(server.profile.id));
    final running = sessions
        .where((lane) => lane.status == LaneStatus.busy)
        .length;
    final waiting = sessions.where((lane) => lane.needsAttention).length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: CupertinoButton(
        key: ValueKey('session-summary-${server.profile.id}'),
        padding: const EdgeInsets.symmetric(vertical: 6),
        alignment: Alignment.centerLeft,
        onPressed: ready
            ? null
            : () => context.go(
                '/servers/${Uri.encodeComponent(server.profile.id)}',
              ),
        child: Text(
          ready
              ? '● Đã kết nối · ${sessions.length} session · $running đang chạy · $waiting chờ bạn'
              : '○ Chưa kết nối — Kết nối',
          style: IosTypography.caption.copyWith(
            color: IosColors.resolve(
              ready ? IosColors.secondaryLabel : IosColors.accent,
              context,
            ),
          ),
        ),
      ),
    );
  }

  Widget _serverGroup(
    _ServerLanes server,
    List<_SessionEntry> entries, {
    required bool showSummary,
  }) {
    final directories = entries
        .map((entry) => _projectName(server.state, entry.lane))
        .toSet()
        .join(', ');
    final reconnecting =
        server.connection.status == ConnectionStatus.reconnecting;
    final ready = server.connection.status == ConnectionStatus.ready;
    final count = ref.watch(activeSessionsProvider(server.profile.id)).length;
    final statusColor = reconnecting
        ? IosColors.warning
        : ready
        ? IosColors.statusGreen
        : IosColors.secondaryLabel;
    return Opacity(
      opacity: reconnecting ? .75 : 1,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 18, 24, 6),
            child: Row(
              children: [
                StatusDot(
                  color: statusColor,
                  label: ready ? 'Đã kết nối' : 'Chưa kết nối',
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '${server.profile.name} · $count',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: IosTypography.groupLabel.copyWith(
                      fontWeight: FontWeight.w600,
                      color: IosColors.resolve(IosColors.label, context),
                    ),
                  ),
                ),
                if (directories.isNotEmpty)
                  Expanded(
                    child: Text(
                      ' · $directories',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: IosTypography.caption.copyWith(
                        color: IosColors.resolve(
                          IosColors.secondaryLabel,
                          context,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (showSummary) _connectionSummary(server),
          if (entries.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: ColoredBox(
                  color: IosColors.resolve(IosColors.cell, context),
                  child: Column(
                    children: [
                      for (var index = 0; index < entries.length; index++) ...[
                        if (index > 0)
                          Padding(
                            padding: const EdgeInsets.only(left: 16),
                            child: Container(
                              height:
                                  1 / MediaQuery.devicePixelRatioOf(context),
                              color: IosColors.resolve(
                                IosColors.separator,
                                context,
                              ),
                            ),
                          ),
                        _sessionRow(entries[index]),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _sessionRow(_SessionEntry entry) {
    final lane = entry.lane;
    final key = '${entry.server.profile.id}/${lane.id}';
    final unresponsive = staleLaneLabel(
      lane,
      ref.read(staleLaneClockProvider)(),
    );
    final selected =
        usesSplitLayout(context) &&
        ref.watch(selectedSessionProvider) == entry.key;
    final request = lane.pendingQuestion > 0
        ? 'Trả lời'
        : lane.pendingPermission > 0
        ? 'Duyệt'
        : null;
    final sub = <String>[
      _projectName(entry.server.state, lane),
      _relativeUpdatedAt(lane.updatedAt, DateTime.now().toUtc()),
    ];
    if (entry.flags.pinned) sub.add('Đã ghim');
    final activity =
        unresponsive ??
        (lane.needsAttention
            ? lane.pendingQuestion > 0
                  ? 'Agent hỏi cần bạn trả lời'
                  : 'Xin quyền cần bạn duyệt'
            : lane.activity ??
                  switch (lane.status) {
                    LaneStatus.busy => 'Đang chạy',
                    LaneStatus.idle => 'Vừa xong',
                    LaneStatus.error => lane.lastError ?? 'Có lỗi',
                  });
    return Dismissible(
      key: ValueKey('session-$key'),
      direction: _editing ? DismissDirection.none : DismissDirection.horizontal,
      background: const ColoredBox(
        color: IosColors.accent,
        child: Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Text(
              'Thao tác',
              style: TextStyle(color: CupertinoColors.white),
            ),
          ),
        ),
      ),
      secondaryBackground: const ColoredBox(
        color: IosColors.destructive,
        child: Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Text('Xoá', style: TextStyle(color: CupertinoColors.white)),
          ),
        ),
      ),
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.endToStart) {
          if (await confirmSessionDeletion(context, 1)) {
            await _delete(entry);
          }
        } else {
          await _actions(entry);
        }
        return false;
      },
      child: ColoredBox(
        color: selected
            ? IosColors.resolve(
                const CupertinoDynamicColor.withBrightness(
                  color: Color(0xFFDCE8FB),
                  darkColor: Color(0xFF17345C),
                ),
                context,
              )
            : IosColors.resolve(IosColors.cell, context),
        child: Semantics(
          selected: selected,
          child: GestureDetector(
            onLongPress: _editing ? null : () => _actions(entry),
            child: CupertinoButton(
              key: ValueKey('session-row-$key'),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              onPressed: () => _editing ? _toggleSelection(key) : _open(entry),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (_editing)
                    CupertinoCheckbox(
                      value: _selected.contains(key),
                      onChanged: (_) => _toggleSelection(key),
                    ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (entry.flags.pinned)
                              Padding(
                                padding: const EdgeInsets.only(right: 5),
                                child: Icon(
                                  Icons.push_pin,
                                  size: 13,
                                  color: IosColors.resolve(
                                    IosColors.accent,
                                    context,
                                  ),
                                ),
                              ),
                            Expanded(
                              child: Text(
                                lane.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: IosTypography.body.copyWith(
                                  color: IosColors.resolve(
                                    IosColors.label,
                                    context,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          sub.join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: IosTypography.caption.copyWith(
                            color: IosColors.resolve(
                              IosColors.secondaryLabel,
                              context,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Icon(
                              lane.needsAttention
                                  ? Icons.help_outline
                                  : unresponsive != null
                                  ? Icons.warning_amber_rounded
                                  : lane.status == LaneStatus.busy
                                  ? Icons.autorenew
                                  : lane.status == LaneStatus.error
                                  ? Icons.error_outline
                                  : Icons.check_circle_outline,
                              size: 15,
                              color: IosColors.resolve(
                                lane.needsAttention
                                    ? IosColors.warningLabel
                                    : unresponsive != null
                                    ? IosColors.warningLabel
                                    : lane.status == LaneStatus.busy
                                    ? IosColors.accent
                                    : lane.status == LaneStatus.error
                                    ? IosColors.destructive
                                    : IosColors.success,
                                context,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                activity,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: IosTypography.caption.copyWith(
                                  color: IosColors.resolve(
                                    lane.needsAttention
                                        ? IosColors.warningLabel
                                        : unresponsive != null
                                        ? IosColors.warningLabel
                                        : lane.status == LaneStatus.busy
                                        ? IosColors.accent
                                        : IosColors.secondaryLabel,
                                    context,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (request != null && !_editing)
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: CupertinoButton.filled(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        borderRadius: BorderRadius.circular(18),
                        onPressed: () => _open(entry),
                        child: Text(
                          request,
                          style: const TextStyle(
                            color: CupertinoColors.black,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    )
                  else if (lane.status == LaneStatus.busy &&
                      !_editing &&
                      unresponsive == null)
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: Pill(
                        label: lane.activity?.split(' · ').first ?? 'Đang chạy',
                      ),
                    )
                  else if (!_editing)
                    Icon(
                      Icons.chevron_right,
                      size: 18,
                      color: IosColors.resolve(
                        IosColors.secondaryLabel,
                        context,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _projectName(LaneState state, Lane lane) =>
      state.projects
          .where((project) => project.id == lane.projectId)
          .firstOrNull
          ?.name ??
      lane.directory.split('/').where((part) => part.isNotEmpty).lastOrNull ??
      lane.directory;

  void _toggleSelection(String key) => setState(
    () => _selected.contains(key) ? _selected.remove(key) : _selected.add(key),
  );

  Future<void> _stopUnresponsive(List<_SessionEntry> candidates) async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text('Dừng ${candidates.length} lane không phản hồi?'),
        content: const Text(
          'Chỉ dừng lượt đang chạy; lịch sử trò chuyện sẽ được giữ lại.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Dừng các lane'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final now = ref.read(staleLaneClockProvider)();
    final current = <({String serverId, Lane lane})>[];
    final connections = ref.read(connectionManagerProvider);
    for (final entry in candidates) {
      if (connections[entry.server.profile.id]?.status !=
          ConnectionStatus.ready) {
        continue;
      }
      final lane = ref
          .read(visibleLanesProvider(entry.server.profile.id))
          .lanes[entry.lane.id];
      if (lane != null && staleLaneLabel(lane, now) != null) {
        current.add((serverId: entry.server.profile.id, lane: lane));
      }
    }
    if (current.isEmpty) return;
    final results = await Future.wait(
      current.map((entry) async {
        try {
          await ref
              .read(lanesControllerProvider(entry.serverId).notifier)
              .abortLane(entry.lane);
          return true;
        } catch (_) {
          return false;
        }
      }),
    );
    if (!mounted) return;
    final failed = results.where((success) => !success).length;
    ref
        .read(notificationBannerProvider.notifier)
        .show(
          InAppNotice(
            title: failed == 0
                ? 'Đã gửi yêu cầu dừng ${results.length} lane.'
                : 'Đã dừng ${results.length - failed}/${results.length} lane. Hãy thử lại các lane còn lại.',
          ),
        );
  }

  Future<void> _open(_SessionEntry entry) async {
    unawaited(
      ref
          .read(recentProjectProvider.notifier)
          .remember(entry.server.profile.id, entry.lane.directory)
          .catchError((Object _) {}),
    );
    openSession(context, ref, entry.key);
  }

  Future<void> _actions(_SessionEntry entry) async {
    final lane = entry.lane;
    final flags = entry.flags;
    final action = await showSessionActions(
      context,
      title: lane.title,
      detail:
          '${entry.server.profile.name} · ${_projectName(entry.server.state, lane)}',
      pinned: flags.pinned,
      archived: lane.archivedAt != null || flags.archived,
    );
    if (!mounted || action == null) return;
    final key = entry.key;
    switch (action) {
      case SessionAction.rename:
        final title = await renameSessionDialog(context, lane.title);
        if (title == null || !mounted) return;
        try {
          await ref
              .read(lanesControllerProvider(key.serverId).notifier)
              .renameLane(lane, title);
        } catch (_) {
          _message('Không đổi được tên session. Hãy thử lại.');
        }
      case SessionAction.pin:
        await ref
            .read(sessionPreferencesProvider.notifier)
            .setFlags(key, pinned: !flags.pinned);
      case SessionAction.summarize:
        try {
          final link = await ref
              .read(handoffControllerProvider(key.serverId).notifier)
              .transfer(lane.id, manual: true);
          if (link != null && mounted) {
            _open(
              _SessionEntry(
                entry.server,
                Lane(
                  id: link.newId,
                  title: link.newTitle,
                  directory: link.directory,
                  projectId: lane.projectId,
                  updatedAt: DateTime.now().toUtc(),
                ),
                const SessionFlags(),
              ),
            );
          }
        } catch (_) {
          if (mounted) {
            _message('Không tóm tắt được session. Hãy kiểm tra kết nối.');
          }
        }
      case SessionAction.archive:
        await _archive(entry);
      case SessionAction.delete:
        if (await confirmSessionDeletion(context, 1)) await _delete(entry);
    }
  }

  Future<void> _archive(_SessionEntry entry) async {
    final key = entry.key;
    final localArchived = entry.flags.archived;
    if (entry.lane.archivedAt != null || localArchived) {
      try {
        if (entry.lane.archivedAt != null) {
          final supported = await ref.read(
            sessionArchiveSupportProvider(key.serverId).future,
          );
          if (supported) {
            await ref
                .read(lanesControllerProvider(key.serverId).notifier)
                .archiveLane(entry.lane, restore: true);
          }
        }
        await ref
            .read(sessionPreferencesProvider.notifier)
            .setFlags(key, archived: false);
      } catch (_) {
        if (mounted) {
          _message('Không bỏ lưu trữ được session.');
        }
      }
      return;
    }
    try {
      final supported = await ref.read(
        sessionArchiveSupportProvider(key.serverId).future,
      );
      if (supported) {
        await ref
            .read(lanesControllerProvider(key.serverId).notifier)
            .archiveLane(entry.lane);
      } else {
        await ref
            .read(sessionPreferencesProvider.notifier)
            .setFlags(key, archived: true);
      }
    } catch (_) {
      if (mounted) {
        _message('Không lưu trữ được session. Hãy thử lại.');
      }
    }
  }

  Future<void> _delete(_SessionEntry entry) async {
    try {
      await ref
          .read(lanesControllerProvider(entry.server.profile.id).notifier)
          .deleteLane(entry.lane);
      await ref
          .read(sessionPreferencesProvider.notifier)
          .setFlags(entry.key, remove: true);
    } catch (_) {
      if (mounted) {
        _message('Không xoá được session. Hãy thử lại.');
      }
    }
  }

  List<_SessionEntry> get _selectedEntries {
    final profiles =
        ref.read(serverRepositoryProvider).asData?.value ??
        const <ServerProfile>[];
    final connections = ref.read(connectionManagerProvider);
    final result = <_SessionEntry>[];
    for (final profile in profiles) {
      final state = ref.read(visibleLanesProvider(profile.id));
      for (final lane in state.lanes.values) {
        if (_selected.contains('${profile.id}/${lane.id}')) {
          final connection =
              connections[profile.id] ?? const ServerConnection();
          result.add(
            _SessionEntry(
              _ServerLanes(profile, connection, state),
              lane,
              const SessionFlags(),
            ),
          );
        }
      }
    }
    return result;
  }

  Future<void> _bulkArchive() async {
    for (final entry in _selectedEntries) {
      await _archive(entry);
    }
    if (mounted) {
      setState(() {
        _selected.clear();
        _editing = false;
      });
    }
  }

  Future<void> _bulkDelete() async {
    final entries = _selectedEntries;
    if (entries.isEmpty ||
        !await confirmSessionDeletion(context, entries.length)) {
      return;
    }
    for (final entry in entries) {
      await _delete(entry);
    }
    if (mounted) {
      setState(() {
        _selected.clear();
        _editing = false;
      });
    }
  }

  void _message(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _newSession() async {
    final profiles =
        ref.read(serverRepositoryProvider).asData?.value ??
        const <ServerProfile>[];
    final connections = ref.read(connectionManagerProvider);
    final ready = profiles.where((profile) {
      final status = connections[profile.id]?.status;
      return status == ConnectionStatus.ready;
    }).toList();
    if (ready.isEmpty) return;
    final created =
        await showCupertinoModalPopup<({String serverId, String sessionId})>(
          context: context,
          barrierDismissible: true,
          builder: (context) =>
              _NewSessionSheet(serverProfiles: ready, initialServerId: _filter),
        );
    if (created == null || !mounted) return;
    final lane = ref
        .read(visibleLanesProvider(created.serverId))
        .lanes[created.sessionId];
    if (lane != null) {
      unawaited(
        ref
            .read(recentProjectProvider.notifier)
            .remember(created.serverId, lane.directory)
            .catchError((Object _) {}),
      );
    }
    openSession(context, ref, created, focusInput: true);
  }
}

class _NewSessionSheet extends ConsumerStatefulWidget {
  const _NewSessionSheet({required this.serverProfiles, this.initialServerId});
  final List<ServerProfile> serverProfiles;
  final String? initialServerId;

  @override
  ConsumerState<_NewSessionSheet> createState() => _NewSessionSheetState();
}

class _NewSessionSheetState extends ConsumerState<_NewSessionSheet> {
  late String _serverId =
      widget.serverProfiles.any((item) => item.id == widget.initialServerId)
      ? widget.initialServerId!
      : widget.serverProfiles.first.id;
  String? _directory;
  ChatOptions _options = const ChatOptions();
  ChatModel? _model;
  String? _agent;
  final _message = TextEditingController();
  final _directoryInput = TextEditingController();
  bool _loading = true;
  bool _optionsReady = false;
  bool _creating = false;
  String? _error;
  int _loadGeneration = 0;
  OpencodeSession? _createdSession;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _message.dispose();
    _directoryInput.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    final serverId = _serverId;
    setState(() {
      _loading = true;
      _error = null;
      _options = const ChatOptions();
      _optionsReady = false;
      _model = null;
      _agent = null;
    });
    try {
      final client = ref.read(laneClientProvider(serverId));
      if (client == null) throw StateError('Máy chưa sẵn sàng.');
      await ref.read(lanesControllerProvider(serverId).notifier).refresh();
      if (!mounted || generation != _loadGeneration) return;
      final state = ref.read(visibleLanesProvider(serverId));
      final recent = await ref.read(recentProjectProvider.future);
      var directory =
          _directory ??
          recent[serverId] ??
          state.projects.firstOrNull?.worktree;
      if (directory == null || directory.isEmpty) {
        final ssh = ref
            .read(connectionManagerProvider.notifier)
            .sshFor(serverId);
        final home = await ssh?.exec(r'printf %s "$HOME"');
        if (home?.exitCode == 0 && home!.stdout.trim().startsWith('/')) {
          directory = home.stdout.trim();
        }
      }
      if (!mounted || generation != _loadGeneration) return;
      if (directory == null || directory.isEmpty) {
        throw StateError('Chưa xác định được thư mục project.');
      }
      _directory = directory;
      final options = await client.chatOptions(directory: directory);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _options = options;
        _optionsReady = true;
        _model = options.defaultModel;
        _agent = options.defaultAgent;
        _loading = false;
      });
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() {
          _loading = false;
          _error = 'Không tải được project, model hoặc agent.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(visibleLanesProvider(_serverId));
    final profile = widget.serverProfiles.firstWhere(
      (item) => item.id == _serverId,
    );
    final height = MediaQuery.sizeOf(context).height * .94;
    return RepaintBoundary(
      key: const ValueKey('new-session-capture'),
      child: Material(
        color: CupertinoColors.black,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(
              top: MediaQuery.paddingOf(context).top + 10,
            ),
            child: Container(
              height: height,
              decoration: BoxDecoration(
                color: IosColors.resolve(IosColors.groupedBackground, context),
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(12),
                ),
              ),
              child: Column(
                children: [
                  const SizedBox(height: 6),
                  Container(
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
                  SizedBox(
                    height: 48,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 80,
                          child: CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: _creating
                                ? null
                                : () => Navigator.pop(context),
                            child: const Text('Huỷ'),
                          ),
                        ),
                        const Expanded(
                          child: Center(
                            child: Text(
                              'Session mới',
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 80,
                          child: CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed:
                                _loading ||
                                    _creating ||
                                    _directory == null ||
                                    !_optionsReady
                                ? null
                                : _create,
                            child: Text(
                              _creating
                                  ? 'Đang tạo…'
                                  : _createdSession != null
                                  ? 'Mở chat'
                                  : 'Tạo',
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_loading) const LinearProgressIndicator(minHeight: 2),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.only(bottom: 24),
                      children: [
                        _label('Máy'),
                        GroupedSection(
                          children: [
                            for (
                              var i = 0;
                              i < widget.serverProfiles.length;
                              i++
                            ) ...[
                              if (i > 0) const SizedBox.shrink(),
                              _selectionRow(
                                widget.serverProfiles[i].name,
                                selected:
                                    widget.serverProfiles[i].id == _serverId,
                                subtitle:
                                    widget.serverProfiles[i].id == _serverId
                                    ? 'Sẵn sàng'
                                    : null,
                                enabled: true,
                                onTap: () {
                                  setState(() {
                                    _serverId = widget.serverProfiles[i].id;
                                    _directory = null;
                                  });
                                  unawaited(_load());
                                },
                              ),
                            ],
                          ],
                        ),
                        _label('Project'),
                        GroupedSection(
                          children: [
                            if (_directory != null &&
                                !state.projects.any(
                                  (project) => project.worktree == _directory,
                                ))
                              _selectionRow(
                                _directory!,
                                selected: true,
                                onTap: () {},
                              ),
                            for (final project in state.projects)
                              _selectionRow(
                                project.name,
                                subtitle: project.worktree,
                                selected: _directory == project.worktree,
                                onTap: () {
                                  setState(() => _directory = project.worktree);
                                  unawaited(_load());
                                },
                              ),
                            _selectionRow(
                              'Chọn thư mục khác…',
                              selected: false,
                              accent: true,
                              onTap: _chooseDirectory,
                            ),
                          ],
                        ),
                        _label('Bắt đầu với'),
                        GroupedSection(
                          children: [
                            _choiceRow(
                              'Model',
                              _model?.name ?? _model?.modelId ?? 'Chưa chọn',
                              onTap: () => _chooseModel(),
                            ),
                            _choiceRow(
                              'Agent',
                              _agent ?? 'Mặc định',
                              onTap: () => _chooseAgent(),
                            ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
                          child: Text(
                            'TIN NHẮN ĐẦU TIÊN',
                            style: IosTypography.groupLabel.copyWith(
                              color: IosColors.resolve(
                                IosColors.secondaryLabel,
                                context,
                              ),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: CupertinoTextField(
                            key: const ValueKey('first-session-message'),
                            controller: _message,
                            placeholder: 'Bạn muốn opencode làm gì?',
                            minLines: 4,
                            maxLines: 4,
                            padding: const EdgeInsets.all(14),
                            textCapitalization: TextCapitalization.sentences,
                          ),
                        ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.all(16),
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
                        if (state.projects.isEmpty && !_loading)
                          const Padding(
                            padding: EdgeInsets.all(24),
                            child: Text(
                              'Máy chưa có project. Chọn một thư mục để tiếp tục.',
                              textAlign: TextAlign.center,
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(32, 14, 32, 0),
                          child: Text(
                            'Tạo session trên ${profile.name}. Bạn có thể đổi model hoặc agent trong cuộc trò chuyện.',
                            style: IosTypography.caption.copyWith(
                              color: IosColors.resolve(
                                IosColors.secondaryLabel,
                                context,
                              ),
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
        ),
      ),
    );
  }

  Widget _label(String value) => Padding(
    padding: const EdgeInsets.fromLTRB(32, 18, 32, 6),
    child: Text(
      value.toUpperCase(),
      style: IosTypography.groupLabel.copyWith(
        color: IosColors.resolve(IosColors.secondaryLabel, context),
      ),
    ),
  );

  Widget _selectionRow(
    String title, {
    String? subtitle,
    required bool selected,
    required VoidCallback onTap,
    bool enabled = true,
    bool accent = false,
  }) => CupertinoButton(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    onPressed: enabled && !_creating && _createdSession == null ? onTap : null,
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: IosColors.resolve(
                    accent ? IosColors.accent : IosColors.label,
                    context,
                  ),
                ),
              ),
              if (subtitle != null)
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: IosTypography.caption.copyWith(
                    color: IosColors.resolve(IosColors.secondaryLabel, context),
                  ),
                ),
            ],
          ),
        ),
        if (selected) const Icon(Icons.check, color: IosColors.accent),
      ],
    ),
  );

  Widget _choiceRow(
    String title,
    String value, {
    required VoidCallback onTap,
  }) => CupertinoButton(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    onPressed: !_creating && !_loading && _createdSession == null
        ? onTap
        : null,
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              color: IosColors.resolve(IosColors.label, context),
            ),
          ),
        ),
        Flexible(
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Icon(
          Icons.chevron_right,
          size: 16,
          color: IosColors.resolve(IosColors.secondaryLabel, context),
        ),
      ],
    ),
  );

  Future<void> _chooseDirectory() async {
    _directoryInput.text = _directory ?? '';
    final value = await showCupertinoDialog<String>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Chọn thư mục khác'),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: CupertinoTextField(
            key: const ValueKey('project-directory'),
            controller: _directoryInput,
            placeholder: '/đường/dẫn/project',
            autofocus: true,
          ),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            onPressed: () {
              final path = _directoryInput.text.trim();
              if (path.isNotEmpty) Navigator.pop(context, path);
            },
            child: const Text('Chọn'),
          ),
        ],
      ),
    );
    if (value != null && mounted) {
      setState(() => _directory = value);
      unawaited(_load());
    }
  }

  Future<void> _chooseModel() async {
    final model = await showCupertinoModalPopup<ChatModel>(
      context: context,
      builder: (context) => _pickerSheet('Chọn model', [
        for (final model in _options.models)
          _pickerRow(
            model.name ?? model.modelId,
            model.id,
            () => Navigator.pop(context, model),
          ),
      ]),
    );
    if (model != null && mounted) setState(() => _model = model);
  }

  Future<void> _chooseAgent() async {
    final agent = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => _pickerSheet('Chọn agent', [
        for (final agent in _options.agents)
          _pickerRow(
            agent.name,
            null,
            () => Navigator.pop(context, agent.name),
          ),
      ]),
    );
    if (agent != null && mounted) setState(() => _agent = agent);
  }

  Widget _pickerSheet(String title, List<Widget> choices) => Material(
    color: CupertinoColors.black.withValues(alpha: .25),
    child: Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            color: IosColors.resolve(IosColors.groupedBackground, context),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 7),
              Container(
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
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              ...choices,
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _pickerRow(String title, String? subtitle, VoidCallback onTap) =>
      CupertinoButton(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        onPressed: onTap,
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  color: IosColors.resolve(IosColors.label, context),
                ),
              ),
            ),
            if (subtitle != null)
              Text(
                subtitle,
                style: IosTypography.caption.copyWith(
                  color: IosColors.resolve(IosColors.secondaryLabel, context),
                ),
              ),
          ],
        ),
      );

  Future<void> _create() async {
    if (_creating) return;
    final directory = _directory;
    final serverId = _serverId;
    if (directory == null) {
      setState(() => _error = 'Hãy chọn project trước.');
      return;
    }
    if (_createdSession case final session?) {
      Navigator.pop(context, (serverId: serverId, sessionId: session.id));
      return;
    }
    final client = ref.read(laneClientProvider(serverId));
    if (client == null) {
      setState(() => _error = 'Máy chưa sẵn sàng. Hãy kết nối lại.');
      return;
    }
    final model = _model;
    final agent = _agent;
    final firstMessage = _message.text.trim();
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      final controller = ref.read(lanesControllerProvider(serverId).notifier);
      final session = await controller.createLane(directory);
      if (!mounted) return;
      _createdSession = session;
      final preferences = ref.read(
        chatPreferencesProvider((serverId: serverId, sessionId: session.id))
            .notifier,
      );
      if (model != null) preferences.model(model);
      if (agent != null) preferences.agent(agent);
      if (firstMessage.isNotEmpty) {
        final key = (serverId: serverId, sessionId: session.id);
        // Retain the optimistic first message across the sheet -> chat route
        // transition, including HTTP acceptance before persistence/SSE catches up.
        ref.listenManual(chatControllerProvider(key), (_, _) {});
        await Future<void>.delayed(Duration.zero);
        if (!mounted) return;
        final sent = await ref
            .read(chatControllerProvider(key).notifier)
            .send(firstMessage);
        if (!mounted) return;
        if (!sent) {
          final chat = ref.read(chatControllerProvider(key));
          setState(() {
            _creating = false;
            _error =
                'Session đã tạo. ${chat.error ?? 'Tin nhắn đầu chưa được xác nhận.'} '
                'Mở chat để kiểm tra và gửi lại.';
          });
          return;
        }
      }
      if (mounted) {
        Navigator.pop(context, (serverId: serverId, sessionId: session.id));
      }
    } catch (error) {
      if (mounted) {
        final session = _createdSession;
        final endpoint = session == null
            ? 'POST /session'
            : 'POST /session/{id}/prompt_async';
        final failure = OpencodeRequestFailure.from(error, endpoint: endpoint);
        if (session != null) {
          ref
              .read(
                chatPreferencesProvider((
                  serverId: serverId,
                  sessionId: session.id,
                )).notifier,
              )
              .draft(firstMessage);
        }
        setState(() {
          _creating = false;
          _error = session == null
              ? '$failure Hãy kiểm tra kết nối rồi thử lại.'
              : 'Session đã tạo. $failure Mở chat để kiểm tra và gửi lại.';
        });
      }
    }
  }
}
