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

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/opencode_client.dart';
import '../../ui/shell/session_selection.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_page.dart';
import '../../ui/widgets/grouped_section.dart';
import '../../ui/widgets/pill.dart';
import '../../ui/widgets/status_dot.dart';
import '../handoff/handoff_controller.dart';
import '../progress/progress_prompt.dart';
import '../lanes/lane_state.dart';
import '../servers/server_profile.dart';
import '../servers/server_repository.dart';
import 'lanes_controller.dart';
import 'session_actions.dart';
import 'session_preferences.dart';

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
  final Set<String> _autoOpenedServers = {};

  @override
  void initState() {
    super.initState();
    _filter = widget.initialServerId;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _connectFilteredServer(),
    );
  }

  @override
  void didUpdateWidget(covariant GlobalLanesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialServerId != widget.initialServerId) {
      _filter = widget.initialServerId;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _connectFilteredServer(),
      );
    }
  }

  @override
  void dispose() {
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
      if (connection.status != ConnectionStatus.ready &&
          connection.status != ConnectionStatus.reconnecting) {
        continue;
      }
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
    if (selectedFilter != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_autoOpenServer(selectedFilter));
      });
    }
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
      final pinned = (b.flags.pinned ? 1 : 0).compareTo(a.flags.pinned ? 1 : 0);
      if (pinned != 0) return pinned;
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
            onPressed: servers.isEmpty ? null : _newSession,
            child: const Icon(
              Icons.edit_outlined,
              semanticLabel: 'Session mới',
            ),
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
        if (servers.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              'Kết nối với một máy ở tab Connect để xem session.',
              textAlign: TextAlign.center,
            ),
          ),
        for (final server in servers)
          if ((selectedFilter == null || selectedFilter == server.profile.id) &&
              visible.any(
                (entry) => entry.server.profile.id == server.profile.id,
              ))
            _serverGroup(
              server,
              visible
                  .where(
                    (entry) => entry.server.profile.id == server.profile.id,
                  )
                  .toList(),
            ),
        if (active.isEmpty && archived.isEmpty && servers.isNotEmpty)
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
      color: selected ? CupertinoColors.white : CupertinoColors.systemGrey5,
      borderRadius: BorderRadius.circular(8),
      onPressed: () => setState(() => _filter = id),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 13,
          fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
          color: IosColors.resolve(IosColors.label, context),
        ),
      ),
    ),
  );

  Widget _serverGroup(_ServerLanes server, List<_SessionEntry> entries) {
    final directories = entries
        .map((entry) => _projectName(server.state, entry.lane))
        .toSet()
        .join(', ');
    final reconnecting =
        server.connection.status == ConnectionStatus.reconnecting;
    final statusColor = reconnecting
        ? IosColors.warning
        : IosColors.statusGreen;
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
                  label: reconnecting ? 'Đang kết nối lại' : 'Sẵn sàng',
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    server.profile.name.toUpperCase(),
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
                const SizedBox(width: 8),
                Text(
                  '${entries.length} session',
                  style: IosTypography.caption.copyWith(
                    color: IosColors.resolve(IosColors.secondaryLabel, context),
                  ),
                ),
              ],
            ),
          ),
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
                            height: 1 / MediaQuery.devicePixelRatioOf(context),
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
    final activity = lane.needsAttention
        ? lane.pendingQuestion > 0
              ? 'Agent hỏi cần bạn trả lời'
              : 'Xin quyền cần bạn duyệt'
        : lane.activity ??
              switch (lane.status) {
                LaneStatus.busy => 'Đang chạy',
                LaneStatus.idle => 'Vừa xong',
                LaneStatus.error => lane.lastError ?? 'Có lỗi',
              };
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
                                  : lane.status == LaneStatus.busy
                                  ? Icons.autorenew
                                  : lane.status == LaneStatus.error
                                  ? Icons.error_outline
                                  : Icons.check_circle_outline,
                              size: 15,
                              color: IosColors.resolve(
                                lane.needsAttention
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
                  else if (lane.status == LaneStatus.busy && !_editing)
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

  Future<void> _open(_SessionEntry entry) async {
    unawaited(
      ref
          .read(recentProjectProvider.notifier)
          .remember(entry.server.profile.id, entry.lane.directory)
          .catchError((Object _) {}),
    );
    openSession(context, ref, entry.key);
  }

  Future<void> _autoOpenServer(String serverId) async {
    if (!mounted || _autoOpenedServers.contains(serverId)) return;
    final connection = ref.read(connectionManagerProvider)[serverId];
    final laneState = ref.read(visibleLanesProvider(serverId));
    if (connection?.status != ConnectionStatus.ready ||
        !laneState.hasSnapshot ||
        laneState.isLoading) {
      return;
    }
    _autoOpenedServers.add(serverId);
    try {
      final preferences = await ref.read(sessionPreferencesProvider.future);
      if (!mounted) return;
      final sessions = laneState.lanes.values
          .where(
            (lane) =>
                !laneState.childSessionIds.contains(lane.id) &&
                lane.archivedAt == null &&
                !preferences.flags((
                  serverId: serverId,
                  sessionId: lane.id,
                )).archived,
          )
          .toList();
      if (sessions.isEmpty) {
        final recent = await ref.read(recentProjectProvider.future);
        var directory =
            recent[serverId] ?? laneState.projects.firstOrNull?.worktree;
        if (directory == null || directory.isEmpty) {
          final ssh = ref
              .read(connectionManagerProvider.notifier)
              .sshFor(serverId);
          if (ssh != null) {
            final home = await ssh.exec(r'printf %s "$HOME"');
            if (home.exitCode == 0 && home.stdout.trim().startsWith('/')) {
              directory = home.stdout.trim();
            }
          }
        }
        if (directory == null || directory.isEmpty) {
          _showAutoOpenError('Không xác định được thư mục để tạo session.');
          return;
        }
        final session = await ref
            .read(lanesControllerProvider(serverId).notifier)
            .createLane(directory);
        await ref
            .read(recentProjectProvider.notifier)
            .remember(serverId, directory);
        if (mounted) {
          openSession(context, ref, (
            serverId: serverId,
            sessionId: session.id,
          ), focusInput: true);
        }
        return;
      }
      final waitingOrRunning = sessions
          .where(
            (lane) => lane.status == LaneStatus.busy || lane.needsAttention,
          )
          .toList();
      if (waitingOrRunning.length == 1 && mounted) {
        unawaited(
          ref
              .read(recentProjectProvider.notifier)
              .remember(serverId, waitingOrRunning.single.directory)
              .catchError((Object _) {}),
        );
        openSession(context, ref, (
          serverId: serverId,
          sessionId: waitingOrRunning.single.id,
        ));
      }
    } catch (_) {
      _showAutoOpenError('Không thể mở session tự động. Hãy thử lại từ Chat.');
    }
  }

  void _showAutoOpenError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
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
      return status == ConnectionStatus.ready ||
          status == ConnectionStatus.reconnecting;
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
    openSession(context, ref, created);
  }

  void _connectFilteredServer() {
    final id = _filter;
    if (!mounted || id == null) return;
    final connection = ref.read(connectionManagerProvider)[id];
    if (connection == null || connection.status == ConnectionStatus.idle) {
      unawaited(ref.read(connectionManagerProvider.notifier).connect(id));
    }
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
  bool _creating = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _message.dispose();
    _directoryInput.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final state = ref.read(visibleLanesProvider(_serverId));
      final client = ref.read(laneClientProvider(_serverId));
      if (client == null) throw StateError('Máy chưa sẵn sàng.');
      final directory =
          _directory ?? state.projects.firstOrNull?.worktree ?? '';
      final options = await client.chatOptions(directory: directory);
      if (!mounted) return;
      setState(() {
        _directory ??= state.projects.firstOrNull?.worktree;
        _options = options;
        _model = options.defaultModel;
        _agent = options.defaultAgent;
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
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
                      color: CupertinoColors.systemGrey3,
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
                                _loading || _creating || _directory == null
                                ? null
                                : _create,
                            child: Text(
                              _creating ? 'Đang tạo…' : 'Tạo',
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
    onPressed: enabled ? onTap : null,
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
                  color: CupertinoColors.systemGrey3,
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
    final directory = _directory;
    if (directory == null) {
      setState(() => _error = 'Hãy chọn project trước.');
      return;
    }
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      final controller = ref.read(lanesControllerProvider(_serverId).notifier);
      final session = await controller.createLane(directory);
      final firstMessage = _message.text.trim();
      if (firstMessage.isNotEmpty) {
        final client = ref.read(laneClientProvider(_serverId));
        await client?.promptAsync(
          session.id,
          directory: directory,
          text: firstMessage,
          model: _model,
          agent: _agent,
          system: await ref.read(progressPromptProvider.future),
        );
      }
      if (mounted) {
        Navigator.pop(context, (serverId: _serverId, sessionId: session.id));
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _creating = false;
          _error = 'Không tạo được session. Hãy kiểm tra kết nối rồi thử lại.';
        });
      }
    }
  }
}
