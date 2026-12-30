import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show
        Icons,
        Dismissible,
        DismissDirection,
        LinearProgressIndicator,
        RefreshIndicator,
        PopupMenuButton,
        PopupMenuItem,
        PopupMenuPosition;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/recovery_notice.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart' show RcBridgeException;
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/request_failure.dart';
import '../../ui/shell/session_selection.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_page.dart';
import '../../ui/widgets/grouped_section.dart';
import '../../ui/widgets/pill.dart';
import '../../ui/widgets/picker_sheet.dart';
import '../../ui/widgets/status_dot.dart';
import '../handoff/handoff_controller.dart';
import '../chat/chat_controller.dart';
import '../chat/chat_status_line.dart';
import '../lanes/lane_state.dart';
import '../servers/server_profile.dart';
import '../servers/server_repository.dart';
import 'lanes_controller.dart';
import 'backend_lanes.dart';
import 'session_actions.dart';
import 'session_preferences.dart';
import 'remote_directory_picker.dart';
import 'session_cli_picker.dart';
import 'stale_lane_monitor.dart';
import 'bridge_connection_provider.dart';
import 'claude_accounts.dart';
import 'claude_account_picker.dart';
import 'bridge_keychain_warning.dart';
import 'opencode_update_banner.dart';
import 'session_polling.dart';
import '../../core/notify/notification_banner.dart';
import '../../core/agents/project_label.dart';
import '../../core/storage/cleanup_settings.dart';
import 'cleanup_screen.dart';
import 'session_cleanup.dart';
import 'session_tree.dart';
import 'project_group_preferences.dart';
import 'project_directories.dart';

String _formatRunningDuration(DateTime now, DateTime startedAt) {
  final diff = now.difference(startedAt);
  if (diff.isNegative) return '0s';
  if (diff.inMinutes < 1) return '${diff.inSeconds}s';
  if (diff.inHours < 1) {
    final secs = diff.inSeconds % 60;
    return '${diff.inMinutes}m ${secs.toString().padLeft(2, '0')}s';
  }
  final mins = diff.inMinutes % 60;
  return '${diff.inHours}g ${mins.toString().padLeft(2, '0')}m';
}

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

  SessionKey get key => (serverId: server.profile.id, sessionId: lane.key);
}

class _GlobalLanesScreenState extends ConsumerState<GlobalLanesScreen> {
  final _search = TextEditingController();
  String? _filter;
  AgentBackendId? _backendFilter;
  bool _editing = false;
  bool _showArchived = false;
  bool _showCompleted = false;
  bool _scanning = false;
  final Set<String> _selected = {};
  final Set<String> _collapsed = {};
  final Set<String> _expandedCompleted = {};
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _filter = widget.initialServerId;
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) {
        ref.invalidate(sessionListNowProvider);
        setState(() {});
      }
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

  Future<void> _refreshSessions(String? selectedFilter) async {
    if (_scanning) return;
    _scanning = true;
    try {
      final manager = ref.read(connectionManagerProvider.notifier);
      final connections = ref.read(connectionManagerProvider);
      final profiles = ref.read(serverRepositoryProvider).asData?.value ?? [];
      final targets = <String>{
        if (selectedFilter != null)
          selectedFilter
        else ...[
          for (final entry in connections.entries)
            if (entry.value.status != ConnectionStatus.idle) entry.key,
          if (connections.values.every(
            (value) => value.status == ConnectionStatus.idle,
          ))
            for (final profile in profiles) profile.id,
        ],
      };
      await Future.wait([
        for (final id in targets)
          () async {
            try {
              var reconnect =
                  connections[id]?.status != ConnectionStatus.ready ||
                  ref.read(bridgeTransportProvider(id)).hasError;
              if (!reconnect) {
                try {
                  await ref
                      .read(lanesControllerProvider(id).notifier)
                      .scanAndRefresh();
                  if (!mounted) return;
                  reconnect =
                      ref.read(allBackendLanesProvider(id)).error != null ||
                      ref.read(bridgeTransportProvider(id)).hasError ||
                      ref.read(connectionManagerProvider)[id]?.status !=
                          ConnectionStatus.ready;
                } catch (_) {
                  reconnect = true;
                }
              }
              if (!mounted || !reconnect) return;
              await manager.resync(id, force: true);
              if (!mounted) return;
              ref.invalidate(bridgeTransportProvider(id));
              if (ref.read(connectionManagerProvider)[id]?.status ==
                  ConnectionStatus.ready) {
                await ref.read(lanesControllerProvider(id).notifier).refresh();
              }
            } catch (_) {
              // Each server owns its error state and cached rows. A failed
              // recovery must not stop another server's refresh.
            }
          }(),
      ]);
    } finally {
      _scanning = false;
    }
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
        _ServerLanes(
          profile,
          connection,
          ref.watch(allBackendLanesProvider(id)),
        ),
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
      (server) => ref.watch(sessionSshConnectedProvider(server.profile.id)),
    );
    final query = _search.text.trim().toLowerCase();
    final allEntries = <_SessionEntry>[
      for (final server in servers)
        if (selectedFilter == null || selectedFilter == server.profile.id)
          for (final lane in server.state.lanes.values)
            if (_backendFilter == null || lane.backend == _backendFilter)
              _SessionEntry(
                server,
                lane,
                preferences.flags((
                  serverId: server.profile.id,
                  sessionId: lane.key,
                )),
              ),
    ];
    bool matchesQuery(_SessionEntry entry) =>
        query.isEmpty ||
        '${entry.lane.title} ${entry.lane.accountLabel ?? ''} ${_projectName(entry.server.state, entry.lane)} ${entry.lane.directory}'
            .toLowerCase()
            .contains(query);
    int compare(_SessionEntry a, _SessionEntry b) {
      final pinned = (b.flags.pinned ? 1 : 0).compareTo(a.flags.pinned ? 1 : 0);
      if (pinned != 0) return pinned;
      final response = compareLanes(a.lane, b.lane);
      if (response != 0) return response;
      return '${a.server.profile.id}/${a.lane.key}'.compareTo(
        '${b.server.profile.id}/${b.lane.key}',
      );
    }

    allEntries.sort(compare);
    final entries = allEntries.where(matchesQuery).toList();
    ref.watch(sessionListNowProvider);
    final now = ref.read(staleLaneClockProvider)();
    final completedHours =
        ref.watch(cleanupSettingsProvider).asData?.value ??
        const <String, int>{};
    bool folded(_SessionEntry entry) {
      final hours = completedHours[entry.key.serverId] ?? 24;
      return isCompletedSession(
        entry.lane,
        entry.flags,
        now,
        completedAfter: hours == 0 ? null : Duration(hours: hours),
      );
    }

    final unarchived = entries
        .where((entry) => !isSessionArchived(entry.lane, entry.flags))
        .toList();
    final active = unarchived.where((entry) => !folded(entry)).toList();
    final completed = unarchived.where(folded).toList();
    final staleEntries = active
        .where(
          (entry) =>
              entry.server.connection.status == ConnectionStatus.ready &&
              staleLaneLabel(entry.lane, now) != null,
        )
        .toList();

    _SessionEntry entryFor(_ServerLanes server, Lane lane) => _SessionEntry(
      server,
      lane,
      preferences.flags((serverId: server.profile.id, sessionId: lane.key)),
    );
    bool foldedLane(_ServerLanes server, Lane lane) =>
        folded(entryFor(server, lane));
    bool archivedLane(_ServerLanes server, Lane lane) =>
        isSessionArchived(lane, entryFor(server, lane).flags);

    bool subtreeActive(_ServerLanes server, SessionNode node) =>
        (!archivedLane(server, node.lane) && !foldedLane(server, node.lane)) ||
        node.children.any((child) => subtreeActive(server, child));

    final archivedContext = <({String serverId, String sessionId})>{};
    final searchKeep = <String, Set<String>>{};
    final activeRoots = <({_ServerLanes server, SessionNode root})>[];
    final doneRoots = <({_ServerLanes server, SessionNode root})>[];
    for (final server in servers) {
      if (selectedFilter != null && selectedFilter != server.profile.id) {
        continue;
      }
      final lanes = [
        for (final entry in allEntries)
          if (entry.server.profile.id == server.profile.id) entry.lane,
      ];
      final tree = visibleSessionTree(
        server.state,
        lanes,
        archived: (lane) => archivedLane(server, lane),
      );
      archivedContext.addAll(
        tree.nodes.values
            .where((node) => archivedLane(server, node.lane))
            .map((node) => entryFor(server, node.lane).key),
      );
      final keep = query.isEmpty
          ? null
          : tree.keepSearchMatches(
              (lane) => matchesQuery(entryFor(server, lane)),
            );
      if (keep != null) searchKeep[server.profile.id] = keep;
      for (final root in tree.roots) {
        if (keep != null && !keep.contains(root.key)) continue;
        (subtreeActive(server, root) ? activeRoots : doneRoots).add((
          server: server,
          root: root,
        ));
      }
    }
    final archived = entries
        .where(
          (entry) =>
              isSessionArchived(entry.lane, entry.flags) &&
              !archivedContext.contains(entry.key),
        )
        .toList();
    bool pinnedRoot(({_ServerLanes server, SessionNode root}) view) =>
        entryFor(view.server, view.root.lane).flags.pinned;
    final pinnedRoots = activeRoots.where(pinnedRoot).toList();
    final groupedRoots = activeRoots
        .where((view) => !pinnedRoot(view))
        .toList();

    final page = GroupedPage(
      title: 'Chat',
      lazy: archived.length > 20,
      scrollKey: const PageStorageKey('global-lanes-scroll'),
      trailing: PopupMenuButton<String>(
        key: const ValueKey('session-options'),
        tooltip: 'Tùy chọn session',
        useRootNavigator: true,
        padding: EdgeInsets.zero,
        position: PopupMenuPosition.under,
        icon: Icon(
          Icons.more_vert,
          size: 24,
          color: IosColors.resolve(IosColors.accent, context),
        ),
        onSelected: (action) {
          switch (action) {
            case 'cleanup':
              openCleanup(context, serverId: selectedFilter);
            case 'edit':
              setState(() {
                _editing = !_editing;
                _selected.clear();
              });
            case 'new':
              unawaited(_newSession());
          }
        },
        itemBuilder: (context) => [
          const PopupMenuItem(
            key: ValueKey('cleanup-sessions'),
            value: 'cleanup',
            child: Text('Dọn dẹp'),
          ),
          PopupMenuItem(
            key: const ValueKey('edit-sessions'),
            value: 'edit',
            child: Text(_editing ? 'Xong' : 'Sửa'),
          ),
          PopupMenuItem(
            key: const ValueKey('new-session'),
            value: 'new',
            enabled: canCreate,
            child: const Text('Session mới'),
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
        if (selectedFilter != null)
          OpencodeUpdateBanner(serverId: selectedFilter),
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
        if (servers.any(
          (server) => server.profile.enabledBackends.any(
            (id) => id != AgentBackendId.opencode,
          ),
        ))
          SizedBox(
            height: 48,
            child: ListView(
              key: const ValueKey('cli-filters'),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              children: [
                for (final id in [null, ...AgentBackendId.values])
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: CupertinoButton(
                      key: ValueKey('cli-filter-${id?.name ?? 'all'}'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      color: _backendFilter == id
                          ? IosColors.resolve(IosColors.accent, context)
                          : IosColors.resolve(
                              CupertinoColors.systemGrey5,
                              context,
                            ),
                      onPressed: () => setState(() {
                        _backendFilter = id;
                      }),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (id != null) ...[
                            CliLogo(id, size: 18),
                            const SizedBox(width: 6),
                          ],
                          Text(
                            id?.label ?? 'Mọi CLI',
                            style: TextStyle(
                              fontSize: 13,
                              color: _backendFilter == id
                                  ? CupertinoColors.white
                                  : IosColors.resolve(IosColors.label, context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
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
        _statusLine(servers, selectedFilter),
        if (pinnedRoots.isNotEmpty)
          GroupedSection(
            title: 'Session ghim',
            children: [
              for (final view in pinnedRoots)
                ..._treeRows(
                  view.server,
                  view.root,
                  query: query,
                  searchKeep: searchKeep,
                ),
            ],
          ),
        for (final server in servers)
          if (selectedFilter == null || selectedFilter == server.profile.id)
            _serverGroup(server, const [], showSummary: selectedFilter == null),
        ..._treeSections(
          groupedRoots,
          query: query,
          bucket: 'active',
          searchKeep: searchKeep,
        ),
        if (activeRoots.isEmpty &&
            doneRoots.isEmpty &&
            servers.isNotEmpty &&
            !servers.any(
              (server) =>
                  (selectedFilter == null ||
                      selectedFilter == server.profile.id) &&
                  (server.state.error != null || server.state.isLoading),
            ))
          Padding(
            padding: const EdgeInsets.all(32),
            child: Text(
              query.isEmpty ? 'Chưa có session nào' : 'Không tìm thấy session.',
              textAlign: TextAlign.center,
            ),
          ),
        if (completed.isNotEmpty)
          GroupedSection(
            children: [
              CupertinoButton(
                key: const ValueKey('completed-sessions'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                onPressed: () =>
                    setState(() => _showCompleted = !_showCompleted),
                child: Row(
                  children: [
                    Expanded(child: Text('Đã xong · ${completed.length}')),
                    Icon(
                      _showCompleted || query.isNotEmpty
                          ? Icons.expand_less
                          : Icons.expand_more,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ],
          ),
        if (_showCompleted || query.isNotEmpty)
          ..._treeSections(
            doneRoots,
            query: query,
            bucket: 'completed',
            searchKeep: searchKeep,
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
                      _showArchived || query.isNotEmpty
                          ? Icons.expand_less
                          : Icons.expand_more,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ],
          ),
        if (_showArchived || query.isNotEmpty)
          ..._projectSections(archived, query: query, bucket: 'archived'),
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
                if (_selectedEntries.any(
                  (entry) => capabilitiesFor(
                    ref.read(laneClientProvider(entry.server.profile.id)),
                    entry.lane.id,
                  ).delete,
                ))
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
    return SessionPolling(
      interval: null,
      onPoll: () async {
        final ids = ref
            .read(connectionManagerProvider)
            .entries
            .where((entry) => entry.value.status == ConnectionStatus.ready)
            .map((entry) => entry.key)
            .toList();
        await Future.wait([
          for (final id in ids)
            ref
                .read(lanesControllerProvider(id).notifier)
                .refresh(silent: true),
        ]);
        return mounted &&
            ids.every(
              (id) => ref.read(lanesControllerProvider(id)).error == null,
            );
      },
      child: RefreshIndicator(
        key: const ValueKey('refresh-sessions'),
        onRefresh: () => _refreshSessions(selectedFilter),
        child: ScrollConfiguration(
          behavior: const ScrollBehavior().copyWith(
            physics: const AlwaysScrollableScrollPhysics(
              parent: BouncingScrollPhysics(),
            ),
          ),
          child: page,
        ),
      ),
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

  /// Connection trouble is one spinner naming the backend that is down, so a
  /// broken OpenCode does not read as a broken server. A CLI filter hides the
  /// trouble of the other backends.
  Widget _statusLine(List<_ServerLanes> servers, String? selectedFilter) {
    final retrying = <String>[];
    final reload = <String>[];
    final readable = <String>[];
    for (final server in servers) {
      final id = server.profile.id;
      final error = server.state.error;
      if (selectedFilter != null && selectedFilter != id) continue;
      if (error == null || ref.watch(laneRecoveryNoticeProvider(id))) continue;
      final rest = readableListError(error);
      if (rest != null) {
        readable.add('${server.profile.name}: $rest');
        continue;
      }
      final sources = retriedListSources(error)
        ..removeWhere(
          (source, _) => switch (source) {
            ListRetrySource.opencode =>
              _backendFilter != null &&
                  _backendFilter != AgentBackendId.opencode,
            ListRetrySource.bridge => _backendFilter == AgentBackendId.opencode,
            ListRetrySource.list => false,
          },
        );
      if (sources.isEmpty) continue;
      final names = [
        for (final source in sources.keys)
          switch (source) {
            ListRetrySource.opencode => 'OpenCode',
            ListRetrySource.bridge => 'rc-bridge',
            ListRetrySource.list => 'Danh sách session',
          },
      ].join(', ');
      retrying.add(
        selectedFilter == null ? '${server.profile.name}: $names' : names,
      );
      if (sources.containsValue(true)) reload.add(id);
    }
    return ChatStatusLine(
      busy: retrying.isNotEmpty,
      busyLabel: retrying.isEmpty ? null : retrying.join('; '),
      error: readable.isEmpty ? null : readable.join('\n'),
      onRetry: () => unawaited(_refreshSessions(selectedFilter)),
      // Event streams reconnect on their own backoff; reloading the list would
      // only add load.
      onAutoRetry: reload.isEmpty
          ? null
          : () {
              for (final id in reload) {
                unawaited(
                  ref
                      .read(lanesControllerProvider(id).notifier)
                      .refresh(silent: true),
                );
              }
            },
    );
  }

  Widget _connectionSummary(_ServerLanes server) {
    final recovering = ref.watch(laneRecoveryNoticeProvider(server.profile.id));
    final ready = server.connection.status == ConnectionStatus.ready;
    final sessions = ref.watch(activeSessionsProvider(server.profile.id));
    final running = sessions.where((lane) => lane.countsAsRunning).length;
    final waiting = sessions.where((lane) => lane.isWaiting).length;
    final client = ref.watch(laneClientProvider(server.profile.id));
    final scannedAt =
        (client is MultiAgentClient
                ? client.bridge.scannedAt
                : client is BridgeSessionClient
                ? client.bridge.scannedAt
                : null)
            ?.toLocal();
    final updated = scannedAt == null
        ? ''
        : '\nCập nhật lúc ${scannedAt.hour.toString().padLeft(2, '0')}:${scannedAt.minute.toString().padLeft(2, '0')}';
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
          // Sessions already on screen stay described as connected: a short
          // gap is reported by the status line, only if it lasts.
          recovering && !(ready && sessions.isNotEmpty)
              ? 'Đang nối lại…'
              : ready
              ? sessions.isEmpty &&
                        server.state.error != null &&
                        readableListError(server.state.error!) != null
                    ? '● Đã kết nối · Không tải được danh sách session'
                    : sessions.isEmpty &&
                          (server.state.isLoading || server.state.error != null)
                    ? '● Đã kết nối · Đang tải danh sách session…'
                    : '● Đã kết nối · ${sessions.length} session · $running đang chạy · $waiting chờ bạn$updated'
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
          if (showSummary) OpencodeUpdateBanner(serverId: server.profile.id),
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

  _SessionEntry _entryFor(_ServerLanes server, Lane lane) {
    final preferences =
        ref.read(sessionPreferencesProvider).asData?.value ??
        const SessionPreferences();
    return _SessionEntry(
      server,
      lane,
      preferences.flags((serverId: server.profile.id, sessionId: lane.key)),
    );
  }

  bool _foldedLane(_ServerLanes server, Lane lane) {
    final hours =
        (ref.read(cleanupSettingsProvider).asData?.value ??
            const <String, int>{})[server.profile.id] ??
        24;
    return isCompletedSession(
      lane,
      _entryFor(server, lane).flags,
      ref.read(staleLaneClockProvider)(),
      completedAfter: hours == 0 ? null : Duration(hours: hours),
    );
  }

  bool _subtreeActive(_ServerLanes server, SessionNode node) =>
      (!isSessionArchived(node.lane, _entryFor(server, node.lane).flags) &&
          !_foldedLane(server, node.lane)) ||
      node.children.any((child) => _subtreeActive(server, child));

  String _orphanLabel(_ServerLanes server, SessionNode node) {
    final raw = node.orphanParent;
    if (raw == null) return '';
    final key = sessionParentRelationKey(node.lane, raw);
    for (final lane in server.state.lanes.values) {
      if (laneRelationId(lane) == key) return lane.title;
    }
    return raw;
  }

  List<Widget> _treeSections(
    List<({_ServerLanes server, SessionNode root})> roots, {
    required String query,
    required String bucket,
    required Map<String, Set<String>> searchKeep,
  }) {
    final collapsed =
        ref.watch(projectGroupPreferencesProvider).asData?.value ??
        const <String>{};
    final byProject =
        <ProjectGroupKey, List<({_ServerLanes server, SessionNode root})>>{};
    for (final view in roots) {
      final key = (
        serverId: view.server.profile.id,
        directory: view.server.state.projectDirectory(view.root.lane),
      );
      (byProject[key] ??= []).add(view);
    }
    final groups = byProject.entries.toList()
      ..sort((a, b) {
        final order = compareProjectGroups(
          a.value.map((view) => view.root.lane),
          b.value.map((view) => view.root.lane),
        );
        return order != 0
            ? order
            : a.key.directory != b.key.directory
            ? a.key.directory.compareTo(b.key.directory)
            : a.key.serverId.compareTo(b.key.serverId);
      });
    return [
      for (final group in groups)
        Builder(
          builder: (context) {
            final key = group.key;
            final id = projectGroupStorageKey(key);
            final name = sessionProjectLabel(key.directory);
            final duplicateName = groups.any(
              (other) =>
                  other.key != key &&
                  sessionProjectLabel(other.key.directory) == name,
            );
            final folded = query.isEmpty && collapsed.contains(id);
            final nodes = group.value
                .expand((view) => [view.root, ...view.root.descendants])
                .toList();
            final lanes = nodes.map((node) => node.lane);
            final server = group.value.first.server;
            return GroupedSection(
              key: ValueKey('project-group-$bucket-$id'),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: CupertinoButton(
                        key: ValueKey('project-toggle-$bucket-$id'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        onPressed: () async {
                          try {
                            await ref
                                .read(projectGroupPreferencesProvider.notifier)
                                .setCollapsed(key, !collapsed.contains(id));
                          } catch (_) {
                            if (mounted) {
                              _message(
                                'Không lưu được trạng thái thu gọn. Hãy thử lại.',
                              );
                            }
                          }
                        },
                        child: Row(
                          children: [
                            Icon(
                              folded ? Icons.chevron_right : Icons.expand_more,
                              size: 18,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: IosTypography.body.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: IosColors.resolve(
                                        IosColors.label,
                                        context,
                                      ),
                                    ),
                                  ),
                                  if (duplicateName)
                                    Text(
                                      key.directory,
                                      style: IosTypography.caption,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  Text(
                                    '${server.profile.name} · ${lanes.length} session · ${lanes.where((lane) => lane.countsAsRunning).length} đang chạy · ${lanes.where((lane) => lane.isWaiting).length} chờ bạn',
                                    style: IosTypography.caption.copyWith(
                                      color: IosColors.resolve(
                                        IosColors.secondaryLabel,
                                        context,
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
                    CupertinoButton(
                      key: ValueKey('project-create-$bucket-$id'),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      onPressed:
                          key.directory.isNotEmpty &&
                              ref.watch(
                                sessionSshConnectedProvider(key.serverId),
                              )
                          ? () => _newSession(
                              serverId: key.serverId,
                              directory: key.directory,
                            )
                          : null,
                      child: const Icon(
                        Icons.add,
                        semanticLabel: 'Session mới trong dự án',
                      ),
                    ),
                  ],
                ),
                if (!folded)
                  for (final view in group.value)
                    if (bucket != 'active' ||
                        !_entryFor(view.server, view.root.lane).flags.pinned)
                      ..._treeRows(
                        view.server,
                        view.root,
                        query: query,
                        searchKeep: searchKeep,
                      ),
              ],
            );
          },
        ),
    ];
  }

  List<Widget> _treeRows(
    _ServerLanes server,
    SessionNode node, {
    required String query,
    required Map<String, Set<String>> searchKeep,
  }) {
    final search = query.isNotEmpty;
    final keep = searchKeep[server.profile.id];
    final entry = _entryFor(server, node.lane);
    final nodeKey = '${server.profile.id}/${node.lane.key}';
    final visibleChildren = node.children
        .where((child) => !search || (keep?.contains(child.key) ?? false))
        .toList();
    final collapsed = !search && _collapsed.contains(nodeKey);
    final activeChildren = search
        ? visibleChildren
        : visibleChildren
              .where((child) => _subtreeActive(server, child))
              .toList();
    final doneChildren = search
        ? const <SessionNode>[]
        : visibleChildren
              .where((child) => !_subtreeActive(server, child))
              .toList();
    final childAttention = node.descendants.any(
      (child) =>
          child.lane.needsAttention || child.lane.status == LaneStatus.error,
    );
    final rows = <Widget>[
      _sessionRow(
        entry,
        depth: node.depth,
        hasChildren: visibleChildren.isNotEmpty,
        collapsed: collapsed,
        hiddenChildren: node.children.length,
        childAttention: childAttention,
        orphanParentLabel: node.isOrphan ? _orphanLabel(server, node) : null,
        onToggle: () => setState(() {
          if (!_collapsed.add(nodeKey)) _collapsed.remove(nodeKey);
        }),
      ),
    ];
    if (collapsed) return rows;
    for (final child in activeChildren) {
      rows.addAll(
        _treeRows(server, child, query: query, searchKeep: searchKeep),
      );
    }
    if (doneChildren.isNotEmpty) {
      final expanded = _expandedCompleted.contains(nodeKey);
      rows.add(
        CupertinoButton(
          key: ValueKey('completed-children-$nodeKey'),
          padding: EdgeInsets.fromLTRB(
            16 + (node.depth + 1).clamp(0, 2) * 16.0,
            8,
            16,
            8,
          ),
          onPressed: () => setState(() {
            if (!_expandedCompleted.add(nodeKey)) {
              _expandedCompleted.remove(nodeKey);
            }
          }),
          child: Row(
            children: [
              Text('đã xong (${doneChildren.length})'),
              const SizedBox(width: 4),
              Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 18),
            ],
          ),
        ),
      );
      if (expanded) {
        for (final child in doneChildren) {
          rows.addAll(
            _treeRows(server, child, query: query, searchKeep: searchKeep),
          );
        }
      }
    }
    return rows;
  }

  List<Widget> _projectSections(
    List<_SessionEntry> entries, {
    required String query,
    String bucket = 'active',
  }) {
    final collapsed =
        ref.watch(projectGroupPreferencesProvider).asData?.value ??
        const <String>{};
    final byProject = <ProjectGroupKey, List<_SessionEntry>>{};
    for (final entry in entries) {
      final key = (
        serverId: entry.server.profile.id,
        directory: entry.server.state.projectDirectory(entry.lane),
      );
      (byProject[key] ??= []).add(entry);
    }
    final groups = byProject.entries.toList()
      ..sort((a, b) {
        final order = compareProjectGroups(
          a.value.map((entry) => entry.lane),
          b.value.map((entry) => entry.lane),
        );
        return order != 0
            ? order
            : a.key.directory != b.key.directory
            ? a.key.directory.compareTo(b.key.directory)
            : a.key.serverId.compareTo(b.key.serverId);
      });
    return [
      for (final group in groups)
        Builder(
          builder: (context) {
            final key = group.key;
            final id = projectGroupStorageKey(key);
            final name = sessionProjectLabel(key.directory);
            final duplicateName = groups.any(
              (other) =>
                  other.key != key &&
                  sessionProjectLabel(other.key.directory) == name,
            );
            final folded = query.isEmpty && collapsed.contains(id);
            final lanes = group.value.map((entry) => entry.lane);
            final server = group.value.first.server;
            return GroupedSection(
              key: ValueKey('project-group-$bucket-$id'),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: CupertinoButton(
                        key: ValueKey('project-toggle-$bucket-$id'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        onPressed: () async {
                          try {
                            await ref
                                .read(projectGroupPreferencesProvider.notifier)
                                .setCollapsed(key, !collapsed.contains(id));
                          } catch (_) {
                            if (mounted) {
                              _message(
                                'Không lưu được trạng thái thu gọn. Hãy thử lại.',
                              );
                            }
                          }
                        },
                        child: Row(
                          children: [
                            Icon(
                              folded ? Icons.chevron_right : Icons.expand_more,
                              size: 18,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: IosTypography.body.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: IosColors.resolve(
                                        IosColors.label,
                                        context,
                                      ),
                                    ),
                                  ),
                                  if (duplicateName)
                                    Text(
                                      key.directory,
                                      style: IosTypography.caption,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  Text(
                                    '${server.profile.name} · ${group.value.length} session · ${lanes.where((lane) => lane.countsAsRunning).length} đang chạy · ${lanes.where((lane) => lane.isWaiting).length} chờ bạn',
                                    style: IosTypography.caption.copyWith(
                                      color: IosColors.resolve(
                                        IosColors.secondaryLabel,
                                        context,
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
                    CupertinoButton(
                      key: ValueKey('project-create-$bucket-$id'),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      onPressed:
                          key.directory.isNotEmpty &&
                              ref.watch(
                                sessionSshConnectedProvider(key.serverId),
                              )
                          ? () => _newSession(
                              serverId: key.serverId,
                              directory: key.directory,
                            )
                          : null,
                      child: const Icon(
                        Icons.add,
                        semanticLabel: 'Session mới trong dự án',
                      ),
                    ),
                  ],
                ),
                if (!folded)
                  for (final entry in group.value)
                    if (bucket != 'active' || !entry.flags.pinned)
                      _sessionRow(entry),
              ],
            );
          },
        ),
    ];
  }

  Widget _sessionRow(
    _SessionEntry entry, {
    int depth = 0,
    bool hasChildren = false,
    bool collapsed = false,
    int hiddenChildren = 0,
    bool childAttention = false,
    String? orphanParentLabel,
    VoidCallback? onToggle,
  }) {
    final lane = entry.lane;
    final archived = isSessionArchived(lane, entry.flags);
    final key = '${entry.server.profile.id}/${lane.key}';
    final indent = depth.clamp(0, 2);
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
      lane.backend.label,
      if (lane.accountLabel != null) lane.accountLabel!,
      entry.server.profile.name,
      _projectName(entry.server.state, lane),
      _relativeUpdatedAt(lane.updatedAt, ref.read(staleLaneClockProvider)()),
      if (lane.origin != null)
        switch (lane.origin!) {
          SessionOrigin.app => 'App',
          SessionOrigin.terminal => 'Terminal',
          SessionOrigin.desktop => 'Desktop',
          SessionOrigin.workflow => 'Workflow',
          SessionOrigin.background => 'Chạy nền',
        },
    ];
    if (entry.flags.pinned) sub.add('Đã ghim');
    final runningSuffix = lane.countsAsRunning && lane.busySince != null
        ? ' · ${_formatRunningDuration(DateTime.now(), lane.busySince!)}'
        : '';
    final activity =
        (lane.liveKind == 'headless'
            ? 'Đang chạy (workflow)$runningSuffix'
            : null) ??
        (lane.liveOnTerminal == true
            ? lane.isWaiting
                  ? 'Terminal · Chờ bạn${lane.waitingFor == null ? '' : ': ${lane.waitingFor}'}'
                  : lane.sessionState == AgentSessionState.finished
                  ? 'Terminal · Đã hoàn tất'
                  : lane.sessionState == AgentSessionState.idle
                  ? 'Terminal · Đang nghỉ'
                  : 'Đang chạy ở terminal$runningSuffix'
            : null) ??
        (lane.isWaiting && !lane.needsAttention
            ? 'Chờ bạn${lane.waitingFor == null ? '' : ': ${lane.waitingFor}'}'
            : null) ??
        (lane.terminalActive
            ? switch (lane.origin) {
                SessionOrigin.background => 'Đang chạy',
                SessionOrigin.workflow => 'Đang chạy (workflow)',
                SessionOrigin.desktop => 'Đang chạy trên Desktop',
                _ => 'Đang chạy ở terminal',
              }
            : null) ??
        unresponsive ??
        (lane.needsAttention
            ? lane.pendingQuestion > 0
                  ? 'Agent hỏi cần bạn trả lời'
                  : 'Xin quyền cần bạn duyệt'
            : lane.sessionState == AgentSessionState.stopped
            ? 'Đã dừng'
            : lane.sessionState == AgentSessionState.running
            ? lane.activity ?? 'Đang chạy'
            : lane.sessionState == AgentSessionState.finished
            ? 'Đã hoàn tất'
            : lane.sessionState == AgentSessionState.idle
            ? 'Đang nghỉ'
            : lane.activity ??
                  switch (lane.status) {
                    LaneStatus.busy => 'Đang chạy',
                    LaneStatus.idle => 'Vừa xong',
                    LaneStatus.error => lane.lastError ?? 'Có lỗi',
                  });
    final childSummary = collapsed && hasChildren
        ? '$hiddenChildren phiên con${childAttention ? ' · cần chú ý' : ''}'
        : null;
    final displayActivity = childSummary ?? activity;
    final attentionChild = collapsed && hasChildren && childAttention;
    return Dismissible(
      key: ValueKey('session-$key'),
      direction: _editing
          ? DismissDirection.none
          : capabilitiesFor(
              ref.read(laneClientProvider(entry.server.profile.id)),
              lane.id,
            ).delete
          ? DismissDirection.horizontal
          : DismissDirection.startToEnd,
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
              padding: EdgeInsets.fromLTRB(16 + indent * 16, 10, 16, 10),
              onPressed: () => _editing ? _toggleSelection(key) : _open(entry),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (_editing)
                    CupertinoCheckbox(
                      value: _selected.contains(key),
                      onChanged: (_) => _toggleSelection(key),
                    ),
                  if (depth > 0)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Text(
                        '└',
                        style: IosTypography.caption.copyWith(
                          color: IosColors.resolve(
                            IosColors.secondaryLabel,
                            context,
                          ),
                        ),
                      ),
                    ),
                  if (lane.accountLabel == null)
                    CliLogo(lane.backend, size: 28)
                  else
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CliLogo(lane.backend, size: 28),
                        const SizedBox(height: 2),
                        SizedBox(
                          width: 54,
                          child: Text(
                            lane.accountLabel!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: IosTypography.caption,
                          ),
                        ),
                      ],
                    ),
                  const SizedBox(width: 10),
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
                        if (orphanParentLabel != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Text(
                              'con của $orphanParentLabel',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: IosTypography.caption,
                            ),
                          ),
                        if (lane.origin == SessionOrigin.background ||
                            lane.sessionState == AgentSessionState.stopped)
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Wrap(
                              spacing: 6,
                              children: [
                                if (lane.origin == SessionOrigin.background)
                                  const Pill(label: 'Chạy nền'),
                                if (lane.sessionState ==
                                    AgentSessionState.stopped)
                                  const Pill(label: 'Đã dừng'),
                              ],
                            ),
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
                        if (archived && lane.backend != AgentBackendId.opencode)
                          Text(
                            '${lane.archivedBy == 'auto' ? 'Tự lưu trữ' : 'Do bạn lưu trữ'}${lane.archivedBy == 'auto' && lane.archivedAt != null ? ' lúc ${_archiveTime(lane.archivedAt!)}' : ''}',
                            style: IosTypography.caption,
                          ),
                        Row(
                          children: [
                            Icon(
                              attentionChild
                                  ? Icons.warning_amber_rounded
                                  : lane.isWaiting
                                  ? Icons.help_outline
                                  : lane.sessionState ==
                                        AgentSessionState.stopped
                                  ? Icons.stop_circle_outlined
                                  : lane.sessionState == AgentSessionState.idle
                                  ? Icons.pause_circle_outline
                                  : unresponsive != null
                                  ? Icons.warning_amber_rounded
                                  : lane.isRunning
                                  ? Icons.autorenew
                                  : lane.status == LaneStatus.error
                                  ? Icons.error_outline
                                  : Icons.check_circle_outline,
                              size: 15,
                              color: IosColors.resolve(
                                attentionChild || lane.isWaiting
                                    ? IosColors.warningLabel
                                    : unresponsive != null
                                    ? IosColors.warningLabel
                                    : lane.isRunning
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
                                displayActivity,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: IosTypography.caption.copyWith(
                                  color: IosColors.resolve(
                                    attentionChild || lane.isWaiting
                                        ? IosColors.warningLabel
                                        : unresponsive != null
                                        ? IosColors.warningLabel
                                        : lane.isRunning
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
                  if (hasChildren && !_editing)
                    CupertinoButton(
                      key: ValueKey('session-toggle-$key'),
                      padding: const EdgeInsets.only(left: 8),
                      minimumSize: const Size(32, 32),
                      onPressed: onToggle,
                      child: Icon(
                        collapsed ? Icons.chevron_right : Icons.expand_more,
                        size: 20,
                        color: IosColors.resolve(
                          IosColors.secondaryLabel,
                          context,
                        ),
                      ),
                    )
                  else if (archived && !_editing)
                    CupertinoButton(
                      key: ValueKey('restore-$key'),
                      padding: const EdgeInsets.only(left: 8),
                      onPressed: () => _archive(entry),
                      child: const Text(
                        'Khôi phục',
                        style: TextStyle(fontSize: 14),
                      ),
                    )
                  else if (request != null && !_editing)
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

  String _projectName(LaneState state, Lane lane) => state.projectLabel(lane);

  String _archiveTime(DateTime at) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(local.hour)}:${two(local.minute)} ${two(local.day)}/${two(local.month)}';
  }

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
    if (entry.lane.backend != AgentBackendId.opencode) {
      unawaited(
        ref
            .read(sessionPreferencesProvider.notifier)
            .recordInteraction(entry.key, ref.read(staleLaneClockProvider)())
            .catchError((Object _) {}),
      );
    }
    if (entry.lane.accountId != null) {
      unawaited(
        ref
            .read(recentClaudeAccountProvider.notifier)
            .remember(entry.server.profile.id, entry.lane.accountId!)
            .catchError((Object _) {}),
      );
    }
    unawaited(
      ref
          .read(recentProjectProvider.notifier)
          .remember(
            entry.server.profile.id,
            entry.server.state.projectDirectory(entry.lane),
          )
          .catchError((Object _) {}),
    );
    openSession(context, ref, entry.key);
  }

  Future<void> _actions(_SessionEntry entry) async {
    final lane = entry.lane;
    final capabilities = capabilitiesFor(
      ref.read(laneClientProvider(entry.server.profile.id)),
      lane.id,
    );
    final flags = entry.flags;
    final action = await showSessionActions(
      context,
      title: lane.title,
      detail:
          '${entry.server.profile.name} · ${_projectName(entry.server.state, lane)}',
      pinned: flags.pinned,
      archived: isSessionArchived(lane, flags),
      canRename: capabilities.rename,
      canSummarize:
          lane.backend == AgentBackendId.opencode && capabilities.handoff,
      canDelete: capabilities.delete,
      canArchive: lane.backend != AgentBackendId.codex || capabilities.archive,
      canForceClose:
          capabilities.forceArchive &&
          !isSessionArchived(lane, flags) &&
          (lane.isRunning || lane.isWaiting || lane.status == LaneStatus.error),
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
      case SessionAction.forceClose:
        if (await confirmForceArchive(context) && mounted) {
          await _forceArchive(entry);
        }
      case SessionAction.delete:
        if (await confirmSessionDeletion(context, 1)) await _delete(entry);
    }
  }

  Future<void> _archive(_SessionEntry entry) async {
    final archive = !isSessionArchived(entry.lane, entry.flags);
    if (archive) {
      final server = entry.server;
      final lanes = server.state.lanes.values
          .where(
            (lane) => !isSessionArchived(lane, _entryFor(server, lane).flags),
          )
          .toList();
      final descendants = sessionDescendants(
        lanes,
        entry.lane,
        parentOf: (lane) => displaySessionParent(server.state, lane),
      );
      if (descendants.isNotEmpty) {
        final running = descendants
            .where((lane) => lane.countsAsRunning)
            .length;
        final waiting = descendants.where((lane) => lane.isWaiting).length;
        if (!await confirmArchiveTree(
              context,
              total: descendants.length,
              running: running,
              waiting: waiting,
            ) ||
            !mounted) {
          return;
        }
      }
    }
    try {
      final warning = await ref
          .read(sessionCleanupProvider)
          .setArchived(entry.key, entry.lane, archive);
      if (mounted && warning != null) _message(warning);
    } catch (error) {
      if (!mounted) return;
      final canForce =
          archive &&
          capabilitiesFor(
            ref.read(laneClientProvider(entry.server.profile.id)),
            entry.lane.id,
          ).forceArchive;
      if (canForce && _busyArchiveError(error)) {
        if (await confirmForceArchive(context) && mounted) {
          await _forceArchive(entry);
        }
        return;
      }
      _message(
        error is StateError
            ? error.message
            : error is RcBridgeException
            ? '${entry.lane.title}: ${error.message}'
            : 'Không lưu trữ được session. Hãy thử lại.',
      );
    }
  }

  bool _busyArchiveError(Object error) {
    if (error is StateError) {
      final text = error.message.toLowerCase();
      return text.contains('đang chạy') || text.contains('chờ');
    }
    return error is RcBridgeException &&
        const {
          'session_busy',
          'terminal_busy',
          'session_active',
        }.contains(error.code);
  }

  Future<void> _forceArchive(_SessionEntry entry) async {
    try {
      final warning = await ref
          .read(sessionCleanupProvider)
          .forceArchive(entry.key, entry.lane);
      if (!mounted) return;
      _message(switch (warning) {
        null => 'Đã đóng phiên. Lịch sử vẫn được giữ.',
        'tree_close_incomplete' => 'Đã lưu trữ phiên cha. Một số tiến trình trong cây chưa xác nhận đã dừng.',
        String message => message,
      });
    } catch (error) {
      if (mounted) {
        _message(
          error is StateError
              ? error.message
              : error is RcBridgeException
              ? '${entry.lane.title}: ${error.message}'
              : 'Không đóng được phiên. Hãy thử lại.',
        );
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
      final state = ref.read(allBackendLanesProvider(profile.id));
      for (final lane in state.lanes.values) {
        if (_selected.contains('${profile.id}/${lane.key}')) {
          final connection =
              connections[profile.id] ?? const ServerConnection();
          result.add(
            _SessionEntry(
              _ServerLanes(profile, connection, state),
              lane,
              ref.read(sessionPreferencesProvider).asData?.value.flags((
                    serverId: profile.id,
                    sessionId: lane.key,
                  )) ??
                  const SessionFlags(),
            ),
          );
        }
      }
    }
    return result;
  }

  Future<void> _bulkArchive() async {
    var skipped = 0;
    for (final entry in _selectedEntries) {
      try {
        await ref
            .read(sessionCleanupProvider)
            .setArchived(entry.key, entry.lane, true, bulk: true);
      } catch (_) {
        skipped++;
      }
    }
    if (mounted) {
      if (skipped > 0) {
        _message(
          'Đã bỏ qua $skipped phiên: còn phiên con chưa đóng được, phiên được bảo vệ hoặc server chưa hỗ trợ lưu trữ.',
        );
      }
      setState(() {
        _selected.clear();
        _editing = false;
      });
    }
  }

  Future<void> _bulkDelete() async {
    final entries = _selectedEntries
        .where(
          (entry) => capabilitiesFor(
            ref.read(laneClientProvider(entry.server.profile.id)),
            entry.lane.id,
          ).delete,
        )
        .toList();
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

  void _message(String text) => ref
      .read(notificationBannerProvider.notifier)
      .show(InAppNotice(title: text));

  Future<void> _newSession({String? serverId, String? directory}) async {
    final profiles =
        ref.read(serverRepositoryProvider).asData?.value ??
        const <ServerProfile>[];
    if (!profiles.any(
      (profile) => ref.read(sessionSshConnectedProvider(profile.id)),
    )) {
      return;
    }
    final initial =
        serverId ??
        _filter ??
        profiles
            .where(
              (profile) => ref.read(sessionSshConnectedProvider(profile.id)),
            )
            .first
            .id;
    final created =
        await showCupertinoModalPopup<({String serverId, String sessionId})>(
          context: context,
          builder: (context) => SafeArea(
            bottom: false,
            child: _NewSessionSheet(
              serverProfiles: profiles,
              initialServerId: initial,
              initialDirectory: directory,
            ),
          ),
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
  const _NewSessionSheet({
    required this.serverProfiles,
    this.initialServerId,
    this.initialDirectory,
  });
  final List<ServerProfile> serverProfiles;
  final String? initialServerId;
  final String? initialDirectory;

  @override
  ConsumerState<_NewSessionSheet> createState() => _NewSessionSheetState();
}

class _NewSessionSheetState extends ConsumerState<_NewSessionSheet>
    with WidgetsBindingObserver {
  late String _serverId =
      widget.serverProfiles.any((item) => item.id == widget.initialServerId)
      ? widget.initialServerId!
      : widget.serverProfiles.first.id;
  late String? _directory = widget.initialDirectory;
  String? _directoryNotice;
  List<OpencodeProject> _resolvedProjects = [];
  AgentBackendId _backend = AgentBackendId.opencode;
  String? _accountId;
  ChatOptions _options = const ChatOptions();
  ChatModel? _model;
  String? _agent;
  final _message = TextEditingController();
  final _messageFocus = FocusNode();
  final _messageTarget = GlobalKey();
  bool _loading = true;
  bool _optionsReady = false;
  bool _creating = false;
  String? _error;
  int _loadGeneration = 0;
  OpencodeSession? _createdSession;
  final _choices =
      <(String, AgentBackendId), ({ChatModel? model, String? agent})>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _messageFocus.addListener(_revealMessage);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ready = _readyBackends;
      if (!ready.contains(_backend) && ready.isNotEmpty) _backend = ready.first;
      unawaited(_load());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _messageFocus.dispose();
    _message.dispose();
    super.dispose();
  }

  @override
  void didChangeMetrics() => _revealMessage();

  void _revealMessage() {
    if (!_messageFocus.hasFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _messageTarget.currentContext;
      if (!mounted || !_messageFocus.hasFocus || target == null) return;
      unawaited(
        Scrollable.ensureVisible(
          target,
          alignment: 1,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  Future<void> _load({bool reconnect = false}) async {
    final generation = ++_loadGeneration;
    final serverId = _serverId;
    final backend = _backend;
    final choice = _choices[(serverId, backend)];
    setState(() {
      _loading = true;
      _error = null;
      _optionsReady = false;
    });
    var step = 'danh sách project';
    try {
      if (reconnect) {
        step = 'kết nối SSH';
        await ref
            .read(connectionManagerProvider.notifier)
            .resync(serverId, force: true);
        if (!mounted || generation != _loadGeneration) return;
        if (ref.read(connectionManagerProvider)[serverId]?.status !=
            ConnectionStatus.ready) {
          setState(() {
            _loading = false;
            _error = 'Chưa kết nối lại được. Kiểm tra máy trong tab Connect.';
          });
          return;
        }
        ref.invalidate(bridgeTransportProvider(serverId));
        step = 'danh sách project';
      }
      if (_readyBackends.contains(backend)) {
        await ref.read(lanesControllerProvider(serverId).notifier).refresh();
      }
      if (!mounted || generation != _loadGeneration) return;
      final state = ref.read(allBackendLanesProvider(serverId));
      final recent = await ref.read(recentProjectProvider.future);
      if (!mounted || generation != _loadGeneration) return;
      step = 'thư mục project';
      var directory =
          _directory ??
          recent[serverId] ??
          state.creationProjects.firstOrNull?.worktree;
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
      if (directory != null && directory.isNotEmpty) {
        final client = ref.read(laneClientProvider(serverId));
        final resolvedProjects = client == null
            ? <OpencodeProject>[]
            : await resolveProjectDirectories(client, [directory]);
        if (!mounted || generation != _loadGeneration) return;
        _resolvedProjects = resolvedProjects;
        final root = state
            .copyWith(projects: [...state.projects, ..._resolvedProjects])
            .normalizeDirectory(directory);
        if (root != directory) {
          _directoryNotice =
              'Sẽ tạo session ở thư mục dự án gốc: $root (đã đổi từ $directory).';
        }
        directory = root;
      }
      if (!_readyBackends.contains(backend)) {
        setState(() {
          _directory = directory;
          _loading = false;
        });
        return;
      }
      if (directory == null || directory.isEmpty) {
        throw StateError('Chưa xác định được thư mục project.');
      }
      _directory = directory;
      step = 'kết nối ${backend.label}';
      final shared = ref.read(laneClientProvider(serverId));
      if (backend == AgentBackendId.codex &&
          (shared is! MultiAgentClient ||
              shared.backends[backend]?.capabilities.prompt != true)) {
        setState(() {
          _loading = false;
          _error = 'Bridge chưa sẵn sàng cho Codex. Hãy thử lại.';
        });
        return;
      }
      final client = shared is MultiAgentClient
          ? shared.forBackend(backend)
          : shared;
      if (client == null) throw StateError('Máy chưa sẵn sàng.');
      step = backend == AgentBackendId.codex
          ? 'danh sách model Codex'
          : 'model và agent của ${backend.label}';
      final options = await client.chatOptions(directory: directory);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _options = options;
        _optionsReady = true;
        _model =
            options.models
                .where((model) => model.id == (choice?.model ?? _model)?.id)
                .firstOrNull ??
            options.defaultModel;
        _agent =
            options.agents
                .where((agent) => agent.name == (choice?.agent ?? _agent))
                .firstOrNull
                ?.name ??
            options.defaultAgent;
        _loading = false;
      });
    } catch (error) {
      if (mounted && generation == _loadGeneration) {
        setState(() {
          _loading = false;
          final failure = error is OpencodeRequestFailure
              ? error
              : OpencodeRequestFailure.from(error, endpoint: step);
          _error = 'Không tải được $step. ${failure.description}.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = ref.watch(sessionReadyBackendsProvider(_serverId));
    if (_backend == AgentBackendId.codex) {
      ref.listen(
        bridgeBackendsProvider(_serverId).select(
          (value) =>
              value
                  .asData
                  ?.value
                  ?.clients[AgentBackendId.codex]
                  ?.capabilities
                  .prompt ==
              true,
        ),
        (previous, next) {
          if (next &&
              !_loading &&
              !_optionsReady &&
              !_creating &&
              _createdSession == null) {
            unawaited(_load());
          }
        },
      );
    }
    final accounts = ref.watch(claudeAccountInfoProvider(_serverId));
    final account = selectedClaudeAccount(
      accounts,
      selectedId: _accountId,
      recentId: ref.watch(recentClaudeAccountProvider).asData?.value[_serverId],
    );
    if (_backend == AgentBackendId.claude) _accountId ??= account?.id;
    ref.listen(sessionReadyBackendsProvider(_serverId), (previous, next) {
      if (next.contains(_backend) && previous?.contains(_backend) != true) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_load());
        });
      }
    });
    final source = ref.watch(allBackendLanesProvider(_serverId));
    final state = source.copyWith(
      projects: [...source.projects, ..._resolvedProjects],
    );
    final projects = state.creationProjects;
    final profile = widget.serverProfiles.firstWhere(
      (item) => item.id == _serverId,
    );
    return RepaintBoundary(
      key: const ValueKey('new-session-capture'),
      child: AppSheet(
        title: 'Session mới',
        heightFactor: .94,
        canCancel: !_creating,
        trailing: CupertinoButton(
          key: const ValueKey('create-session'),
          padding: EdgeInsets.zero,
          onPressed:
              _loading ||
                  _creating ||
                  _directory == null ||
                  !_optionsReady ||
                  (_backend == AgentBackendId.claude &&
                      account == null &&
                      _createdSession == null) ||
                  !ready.contains(_backend)
              ? null
              : _create,
          child: Text(
            _creating
                ? 'Đang tạo…'
                : _createdSession != null
                ? 'Mở chat'
                : 'Tạo',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
        headerBottom: _loading
            ? const LinearProgressIndicator(minHeight: 2)
            : null,
        child: ListView(
          key: const ValueKey('new-session-scroll'),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            _label('Máy'),
            GroupedSection(
              children: [
                for (var i = 0; i < widget.serverProfiles.length; i++) ...[
                  if (i > 0) const SizedBox.shrink(),
                  _selectionRow(
                    widget.serverProfiles[i].name,
                    selected: widget.serverProfiles[i].id == _serverId,
                    subtitle:
                        ref.watch(
                          sessionSshConnectedProvider(
                            widget.serverProfiles[i].id,
                          ),
                        )
                        ? 'Đã kết nối SSH'
                        : 'Chưa kết nối',
                    enabled: true,
                    onTap: () {
                      _rememberChoice();
                      setState(() {
                        _serverId = widget.serverProfiles[i].id;
                        _directory = null;
                        _directoryNotice = null;
                        _resolvedProjects = [];
                        _accountId = null;
                        final ready = _readyBackends;
                        if (!ready.contains(_backend) && ready.isNotEmpty) {
                          _backend = ready.first;
                        }
                      });
                      unawaited(_load());
                    },
                  ),
                ],
              ],
            ),
            _label('CLI'),
            SessionCliPicker(
              key: ValueKey('session-cli-picker-$_serverId'),
              serverId: _serverId,
              selected: _backend,
              enabled: !_creating && _createdSession == null,
              onSelected: (id) {
                _rememberChoice();
                setState(() => _backend = id);
                unawaited(_load());
              },
            ),
            if (_backend == AgentBackendId.claude) ...[
              _label('Tài khoản Claude'),
              ClaudeAccountPicker(
                accounts: accounts,
                selectedId: _accountId,
                enabled: !_creating && _createdSession == null,
                onSelected: (id) => setState(() => _accountId = id),
                onRetry: () =>
                    ref.invalidate(claudeAccountInfoProvider(_serverId)),
                onRestart: () async {
                  await ref.read(restartBridgeProvider)(_serverId);
                  if (mounted) {
                    ref.invalidate(claudeAccountInfoProvider(_serverId));
                  }
                },
              ),
            ],
            _label('Project'),
            GroupedSection(
              children: [
                if (_directory != null &&
                    !projects.any((project) => project.worktree == _directory))
                  _selectionRow(_directory!, selected: true, onTap: () {}),
                for (final project in projects)
                  _selectionRow(
                    sessionProjectLabel(project.worktree),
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
            if (_directoryNotice != null)
              Padding(
                key: const ValueKey('project-directory-notice'),
                padding: const EdgeInsets.fromLTRB(32, 8, 32, 0),
                child: Text(_directoryNotice!, style: IosTypography.caption),
              ),
            _label('Bắt đầu với'),
            GroupedSection(
              children: [
                if (_options.models.isNotEmpty)
                  _choiceRow(
                    'Model',
                    _model?.name ?? _model?.modelId ?? 'Chưa chọn',
                    onTap: () => _chooseModel(),
                  ),
                if (_options.agents.isNotEmpty)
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
                  color: IosColors.resolve(IosColors.secondaryLabel, context),
                ),
              ),
            ),
            Padding(
              key: _messageTarget,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: CupertinoTextField(
                key: const ValueKey('first-session-message'),
                controller: _message,
                focusNode: _messageFocus,
                placeholder: 'Bạn muốn ${_backend.label} làm gì?',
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
                    color: IosColors.resolve(IosColors.destructive, context),
                  ),
                ),
              ),
            if (_error != null &&
                !_optionsReady &&
                !_loading &&
                _createdSession == null)
              CupertinoButton(
                onPressed: () {
                  if (_backend == AgentBackendId.codex) {
                    ref.read(retryBridgeDiscoveryProvider(_serverId))();
                  }
                  unawaited(_load());
                },
                child: const Text('Tải lại cấu hình'),
              ),
            if (_error != null &&
                !_optionsReady &&
                !_loading &&
                _createdSession == null)
              CupertinoButton(
                onPressed: () => _load(reconnect: true),
                child: Text('Kết nối lại ${profile.name}'),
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
                  color: IosColors.resolve(IosColors.secondaryLabel, context),
                ),
              ),
            ),
          ],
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
    onPressed:
        !_creating && !_loading && _optionsReady && _createdSession == null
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
    final serverId = _serverId;
    final value = await Navigator.of(context).push<String>(
      CupertinoPageRoute(
        fullscreenDialog: true,
        builder: (_) => RemoteDirectoryPicker(
          initialPath: _directory,
          executor: () =>
              ref.read(connectionManagerProvider.notifier).sshFor(serverId),
        ),
      ),
    );
    if (value != null && mounted && serverId == _serverId) {
      setState(() {
        _directory = value;
        _directoryNotice = null;
      });
      unawaited(_load());
    }
  }

  Future<void> _chooseModel() async {
    final model = await showPickerSheet<ChatModel>(
      context: context,
      title: 'Chọn model',
      selectedId: _model?.id,
      items: [
        for (final model in _options.models)
          PickerSheetItem(
            id: model.id,
            title: model.name ?? model.modelId,
            subtitle: model.id,
            group: model.providerId,
            value: model,
          ),
      ],
    );
    if (model != null && mounted) {
      setState(() => _model = model);
      _rememberChoice();
    }
  }

  Future<void> _chooseAgent() async {
    final agent = await showPickerSheet<String>(
      context: context,
      title: 'Chọn agent',
      selectedId: _agent,
      items: [
        for (final agent in _options.agents)
          PickerSheetItem(id: agent.name, title: agent.name, value: agent.name),
      ],
    );
    if (agent != null && mounted) {
      setState(() => _agent = agent);
      _rememberChoice();
    }
  }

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
    if (client == null || !_readyBackends.contains(_backend)) {
      setState(() => _error = 'Máy chưa sẵn sàng. Hãy kết nối lại.');
      return;
    }
    final model = _model;
    final agent = _agent;
    final backend = _backend;
    final account = backend == AgentBackendId.claude
        ? selectedClaudeAccount(
            ref.read(claudeAccountInfoProvider(serverId)),
            selectedId: _accountId,
            recentId: ref
                .read(recentClaudeAccountProvider)
                .asData
                ?.value[serverId],
          )
        : null;
    if (backend == AgentBackendId.claude && account == null) {
      setState(
        () =>
            _error = 'Hãy tải và chọn tài khoản Claude sẵn sàng trước khi tạo.',
      );
      return;
    }
    final firstMessage = _message.text.trim();
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      if (account != null) {
        final current = (await ref.refresh(
          claudeAccountInfoProvider(serverId).future,
        )).where((row) => row.id == account.id).firstOrNull;
        if (current == null || claudeAccountUnavailable(current) != null) {
          throw StateError(
            'Tài khoản đã chọn không còn sẵn sàng. Hãy chọn lại.',
          );
        }
      }
      final controller = ref.read(lanesControllerProvider(serverId).notifier);
      final session = await controller.createLane(
        directory,
        backend: backend,
        account: account?.id,
      );
      _createdSession = session;
      if (firstMessage.isNotEmpty) {
        await controller.queueFirstMessage(
          session,
          firstMessage,
          model: model,
          agent: agent,
        );
      }
      if (!mounted) return;
      final preferences = ref.read(
        chatPreferencesProvider((serverId: serverId, sessionId: session.id))
            .notifier,
      );
      if (model != null) preferences.model(model);
      if (agent != null) preferences.agent(agent);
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
              ? error is StateError
                    ? error.message.toString()
                    : '$failure Hãy kiểm tra kết nối rồi thử lại.'
              : 'Session đã tạo. $failure Mở chat để kiểm tra và gửi lại.';
        });
      }
    }
  }

  void _rememberChoice() {
    if (_optionsReady) {
      _choices[(_serverId, _backend)] = (model: _model, agent: _agent);
    }
  }

  Set<AgentBackendId> get _readyBackends =>
      ref.read(sessionReadyBackendsProvider(_serverId));
}
