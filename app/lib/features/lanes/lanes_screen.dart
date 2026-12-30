import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../../core/outbox/outbox_controller.dart';
import '../../core/opencode/models.dart';
import '../../core/opencode/semver.dart';
import '../chat/chat_screen.dart';
import '../servers/server_repository.dart';
import '../onboarding/model_provider_screen.dart';
import '../handoff/handoff_controller.dart';
import '../handoff/handoff_repository.dart';
import 'lane_state.dart';
import 'session_tree.dart';
import 'lanes_controller.dart';
import 'stale_lane_monitor.dart';
import 'cleanup_screen.dart';
import 'bridge_keychain_warning.dart';
import 'opencode_update_banner.dart';
import '../../core/agents/project_label.dart';
import 'backend_lanes.dart';
import 'session_preferences.dart';
import 'project_group_preferences.dart';
import 'claude_accounts.dart';
import 'claude_account_picker.dart';
import 'session_cli_picker.dart';
import '../../shared/delayed_notice.dart';

String relativeUpdatedAt(DateTime updatedAt, DateTime now) {
  final elapsed = now.difference(updatedAt);
  if (updatedAt.millisecondsSinceEpoch == 0) return 'Chưa rõ thời gian';
  if (elapsed.inMinutes < 1) return 'Vừa xong';
  if (elapsed.inHours < 1) return '${elapsed.inMinutes} phút trước';
  if (elapsed.inDays < 1) return '${elapsed.inHours} giờ trước';
  return '${elapsed.inDays} ngày trước';
}

class LanesScreen extends ConsumerStatefulWidget {
  const LanesScreen({
    super.key,
    required this.serverId,
    this.selectedSessionId,
    this.autoFocusInput = false,
  });

  final String serverId;
  final String? selectedSessionId;
  final bool autoFocusInput;

  @override
  ConsumerState<LanesScreen> createState() => _LanesScreenState();
}

class _LanesScreenState extends ConsumerState<LanesScreen> {
  Timer? _clock;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(minutes: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  String get _serverPath => '/servers/${Uri.encodeComponent(widget.serverId)}';

  String get _chatPath =>
      '/chat?serverId=${Uri.encodeComponent(widget.serverId)}';

  @override
  Widget build(BuildContext context) {
    ref.listen(handoffControllerProvider(widget.serverId), (before, next) {
      final id = widget.selectedSessionId;
      final link = next[id]?.link;
      if (link != null && before?[id]?.link == null) {
        context.go('$_serverPath/lanes/${Uri.encodeComponent(link.newId)}');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Đã tóm tắt và chuyển sang lane mới. ${link.reason}'),
          ),
        );
      }
    });
    final state = ref.watch(allBackendLanesProvider(widget.serverId));
    final recovering = ref.watch(laneRecoveryNoticeProvider(widget.serverId));
    final connection = ref.watch(
      connectionManagerProvider.select(
        (connections) =>
            connections[widget.serverId] ?? const ServerConnection(),
      ),
    );
    final profiles = ref.watch(serverRepositoryProvider).asData?.value;
    final profile = profiles
        ?.where((profile) => profile.id == widget.serverId)
        .firstOrNull;
    final selected = state.lanes[widget.selectedSessionId];
    final wide = MediaQuery.sizeOf(context).width >= 900;
    final chatOnly = !wide && widget.selectedSessionId != null;
    if (chatOnly && selected != null) {
      return ChatScreen(
        key: ValueKey('${widget.serverId}/${selected.id}'),
        serverId: widget.serverId,
        lane: selected,
        autoFocusInput: widget.autoFocusInput,
        onBack: () => context.go(_chatPath),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(
          chatOnly && selected != null
              ? selected.title
              : profile?.name ?? 'Danh sách lane',
        ),
        leading: IconButton(
          tooltip: widget.selectedSessionId == null
              ? 'Về danh sách server'
              : 'Về danh sách lane',
          onPressed: () =>
              context.go(widget.selectedSessionId == null ? '/' : _chatPath),
          icon: const Icon(Icons.arrow_back),
        ),
        actions: [
          IconButton(
            key: const ValueKey('open-ports-screen'),
            tooltip: 'Cổng preview',
            onPressed: () => context.push('$_serverPath/ports'),
            icon: const Icon(Icons.language),
          ),
          IconButton(
            tooltip: 'Dọn dẹp',
            onPressed: () => openCleanup(context, serverId: widget.serverId),
            icon: const Icon(Icons.cleaning_services_outlined),
          ),
          IconButton(
            tooltip: 'Sửa server',
            onPressed: () => context.push('$_serverPath/edit'),
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            tooltip: 'Ngắt kết nối',
            onPressed: () => ref
                .read(connectionManagerProvider.notifier)
                .disconnect(widget.serverId),
            icon: const Icon(Icons.link_off),
          ),
          PopupMenuButton<String>(
            tooltip: 'Model & provider',
            onSelected: (action) {
              if (action == 'models') {
                context.push('$_serverPath/models');
                return;
              }
              final query = <String, String>{
                'serverId': widget.serverId,
                if (action == 'install' || action == 'remove') 'action': action,
              };
              context.push(
                Uri(path: '/providers', queryParameters: query).toString(),
              );
            },
            itemBuilder: (context) => const [
              PopupMenuItem(value: 'models', child: Text('Model & provider')),
              PopupMenuItem(value: 'install', child: Text('Cài provider…')),
              PopupMenuItem(value: 'remove', child: Text('Gỡ provider…')),
              PopupMenuItem(value: 'profiles', child: Text('Hồ sơ provider')),
            ],
          ),
        ],
      ),
      floatingActionButton: chatOnly
          ? null
          : FloatingActionButton.extended(
              onPressed: state.creationProjects.isEmpty
                  ? null
                  : () => _newLane(state.creationProjects),
              icon: const Icon(Icons.add),
              label: const Text('Lane mới'),
            ),
      floatingActionButtonLocation: wide
          ? FloatingActionButtonLocation.startFloat
          : FloatingActionButtonLocation.endFloat,
      body: SafeArea(
        child: Column(
          children: [
            if (!chatOnly) BridgeKeychainWarning(serverId: widget.serverId),
            if (!chatOnly) BridgeUnresponsiveWarning(serverId: widget.serverId),
            if (!chatOnly) OpencodeUpdateBanner(serverId: widget.serverId),
            if (!chatOnly)
              FreeModelBanner(
                key: ValueKey('models-${widget.serverId}'),
                serverId: widget.serverId,
                onOpen: () => context.push('$_serverPath/models'),
              ),
            if (_needsUpgrade(connection.version))
              _UpgradeBanner(
                version: connection.version!,
                busy: connection.operationBusy,
                onUpdate: () => _updateOpencode(),
              ),
            if (connection.operationError case final error?)
              _StatusBanner(icon: Icons.error_outline, message: error),
            if (connection.operationLog.isNotEmpty)
              ExpansionTile(
                title: Text(
                  connection.operationBusy ? 'Log đang chạy' : 'Log thao tác',
                ),
                children: [
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 220),
                    padding: const EdgeInsets.all(12),
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest,
                    child: SingleChildScrollView(
                      child: SelectableText(
                        connection.operationLog,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(fontFamily: 'monospace'),
                      ),
                    ),
                  ),
                ],
              ),
            SlowNetworkNotice(connection: connection),
            if (recovering &&
                state.error != null &&
                connection.status != ConnectionStatus.reconnecting)
              const DelayedNotice(
                child: _StatusBanner(
                  icon: Icons.sync,
                  message: 'Đang nối lại…',
                ),
              ),
            if (connection.status == ConnectionStatus.reconnecting)
              ReconnectingBanner(
                connection: connection,
                onRetry: () => ref
                    .read(connectionManagerProvider.notifier)
                    .retryNow(widget.serverId),
              ),
            if (!(recovering && state.error != null) &&
                state.reconnecting &&
                connection.status != ConnectionStatus.reconnecting)
              const _StatusBanner(
                icon: Icons.sync,
                message: 'Đang kết nối lại luồng cập nhật…',
              ),
            if (!recovering && state.sessionTreeStale)
              const _StatusBanner(
                icon: Icons.account_tree_outlined,
                message: 'Cây phiên có thể đã cũ (chưa đồng bộ được).',
              ),
            if (!recovering && state.error != null)
              _StatusBanner(
                icon: Icons.error_outline,
                message: state.error!,
                onRetry: () => ref
                    .read(lanesControllerProvider(widget.serverId).notifier)
                    .refresh(),
              ),
            if (state.isLoading && !_refreshing)
              const LinearProgressIndicator(),
            Expanded(
              child: wide
                  ? Row(
                      children: [
                        SizedBox(width: 360, child: _laneList(state)),
                        const VerticalDivider(width: 1),
                        Expanded(child: _chat(selected)),
                      ],
                    )
                  : chatOnly
                  ? _chat(selected)
                  : _laneList(state),
            ),
          ],
        ),
      ),
    );
  }

  Widget _chat(Lane? lane) => lane == null
      ? ChatPlaceholder(selected: widget.selectedSessionId != null)
      : ChatScreen(
          key: ValueKey('${widget.serverId}/${lane.id}'),
          serverId: widget.serverId,
          lane: lane,
          autoFocusInput: widget.autoFocusInput,
        );

  Widget _laneList(LaneState state) {
    final recovering = ref.watch(laneRecoveryNoticeProvider(widget.serverId));
    final preferences = ref.watch(sessionPreferencesProvider).asData?.value;
    bool pinned(Lane lane) =>
        preferences?.flags((
          serverId: widget.serverId,
          sessionId: lane.key,
        )).pinned ??
        false;
    final collapsed =
        ref.watch(projectGroupPreferencesProvider).asData?.value ??
        const <String>{};
    final data = ref.watch(handoffRepositoryProvider).asData?.value;
    bool transferred(Lane lane) =>
        data?.outgoing(widget.serverId, lane.id) != null;
    final byKey = visibleSessionTree(
      state,
      state.lanes.values.where(
        (lane) =>
            !(data?.settings.hideTransferred ?? true) || !transferred(lane),
      ),
      archived: (lane) => isSessionArchived(
        lane,
        preferences?.flags((serverId: widget.serverId, sessionId: lane.key)) ??
            const SessionFlags(),
      ),
    );
    final byProject = <String, List<Lane>>{};
    void add(SessionNode node, String project) {
      (byProject[project] ??= []).add(node.lane);
      for (final child in node.children) {
        add(child, project);
      }
    }

    for (final root in byKey.roots) {
      add(root, state.projectDirectory(root.lane));
    }
    final groups =
        [
          for (final entry in byProject.entries)
            LaneGroup(
              OpencodeProject(id: entry.key, worktree: entry.key),
              entry.value,
            ),
        ]..sort((a, b) {
          final order = compareProjectGroups(a.lanes, b.lanes);
          return order != 0 ? order : a.project.id.compareTo(b.project.id);
        });
    final pins = groups.expand((group) => group.lanes).where(pinned).toList()
      ..sort(compareLanes);
    return RefreshIndicator(
      onRefresh: () async {
        if (_refreshing) return;
        setState(() => _refreshing = true);
        try {
          await ref
              .read(lanesControllerProvider(widget.serverId).notifier)
              .scanAndRefresh();
        } finally {
          if (mounted) setState(() => _refreshing = false);
        }
      },
      child: CustomScrollView(
        key: const ValueKey('lane-list'),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          if (groups.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.forum_outlined, size: 48),
                      const SizedBox(height: 12),
                      Text(
                        recovering
                            ? 'Đang tải lane…'
                            : state.isLoading
                            ? 'Đang tải lane…'
                            : state.lanes.isEmpty && state.error != null
                            ? 'Không tải được danh sách lane'
                            : state.lanes.isEmpty
                            ? 'Chưa có lane nào'
                            : 'Không có lane hiển thị',
                      ),
                      const SizedBox(height: 8),
                      Text(
                        state.projects.isEmpty
                            ? 'Kéo xuống để tải lại danh sách project.'
                            : 'Bấm ＋ Lane mới để bắt đầu.',
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (pins.isNotEmpty) ...[
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                child: Text(
                  'Session ghim',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
            SliverList.builder(
              itemCount: pins.length,
              itemBuilder: (context, index) => _laneTile(
                state,
                pins[index],
                transferred(pins[index]),
                pinned: true,
              ),
            ),
          ],
          for (final group in groups) ...[
            SliverToBoxAdapter(
              child: Row(
                children: [
                  Expanded(
                    child: TextButton(
                      key: ValueKey('project-toggle-${group.project.worktree}'),
                      onPressed: () async {
                        final key = (
                          serverId: widget.serverId,
                          directory: group.project.worktree,
                        );
                        try {
                          await ref
                              .read(projectGroupPreferencesProvider.notifier)
                              .setCollapsed(
                                key,
                                !collapsed.contains(
                                  projectGroupStorageKey(key),
                                ),
                              );
                        } catch (_) {
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Không lưu được trạng thái thu gọn. Hãy thử lại.',
                                ),
                              ),
                            );
                          }
                        }
                      },
                      child: Row(
                        children: [
                          Icon(
                            collapsed.contains(
                                  projectGroupStorageKey((
                                    serverId: widget.serverId,
                                    directory: group.project.worktree,
                                  )),
                                )
                                ? Icons.chevron_right
                                : Icons.expand_more,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  group.project.name,
                                  key: ValueKey('project-${group.project.id}'),
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium,
                                ),
                                if (groups.any(
                                  (other) =>
                                      other.project.name ==
                                          group.project.name &&
                                      other.project.worktree !=
                                          group.project.worktree,
                                ))
                                  Text(group.project.worktree),
                                Text(
                                  '${group.lanes.length} session · ${group.runningCount} đang chạy · ${group.waitingCount} chờ bạn',
                                  style: Theme.of(context).textTheme.labelSmall,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    key: ValueKey('project-create-${group.project.worktree}'),
                    tooltip: 'Session mới trong dự án',
                    onPressed: group.project.worktree.isEmpty
                        ? null
                        : () => _newLane(
                            state.creationProjects,
                            initialDirectory: group.project.worktree,
                          ),
                    icon: const Icon(Icons.add),
                  ),
                ],
              ),
            ),
            SliverList.builder(
              itemCount: group.lanes.length,
              itemBuilder: (context, index) {
                final lane = group.lanes[index];
                if (pinned(lane) ||
                    collapsed.contains(
                      projectGroupStorageKey((
                        serverId: widget.serverId,
                        directory: group.project.worktree,
                      )),
                    )) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: EdgeInsets.only(
                    left:
                        (byKey[laneRelationId(lane)]?.depth ?? 0).clamp(0, 3) *
                        16.0,
                  ),
                  child: _laneTile(state, lane, transferred(lane)),
                );
              },
            ),
          ],
          const SliverToBoxAdapter(child: SizedBox(height: 96)),
        ],
      ),
    );
  }

  Widget _laneTile(
    LaneState state,
    Lane lane,
    bool transferred, {
    bool pinned = false,
  }) => Opacity(
    opacity: transferred ? .5 : 1,
    child: ListTile(
      key: ValueKey('lane-${lane.key}'),
      selected: lane.key == widget.selectedSessionId,
      leading: CliLogo(lane.backend),
      title: Text(lane.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (pinned) const Text('Đã ghim'),
            if (lane.accountLabel != null) Text(lane.accountLabel!),
            Text(relativeUpdatedAt(lane.updatedAt, DateTime.now().toUtc())),
            const SizedBox(height: 4),
            LaneBadges(lane: lane, serverId: widget.serverId),
            if (transferred) const Text('Đã chuyển ›'),
            if (lane.lastError case final error?)
              Text(error, maxLines: 2, overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () =>
          context.go('$_serverPath/lanes/${Uri.encodeComponent(lane.key)}'),
    ),
  );

  Future<void> _newLane(
    List<OpencodeProject> projects, {
    String? initialDirectory,
  }) => showDialog<void>(
    context: context,
    builder: (context) => _NewLaneDialog(
      serverId: widget.serverId,
      projects: projects,
      initialDirectory: initialDirectory,
      onCreate: (directory, title, backend, account) => ref
          .read(lanesControllerProvider(widget.serverId).notifier)
          .createLane(
            directory,
            title: title,
            backend: backend,
            account: account,
          ),
    ),
  );

  bool _needsUpgrade(String? version) {
    if (version == null) return false;
    try {
      return compareSemver(version, minSupportedOpencode) < 0;
    } on FormatException {
      return false;
    }
  }

  Future<void> _updateOpencode() async {
    try {
      await ref
          .read(connectionManagerProvider.notifier)
          .updateOpencode(widget.serverId);
    } catch (_) {
      // The connection state shows the Vietnamese error and the final log lines.
    }
  }
}

class _UpgradeBanner extends StatelessWidget {
  const _UpgradeBanner({
    required this.version,
    required this.busy,
    required this.onUpdate,
  });

  final String version;
  final bool busy;
  final VoidCallback onUpdate;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.errorContainer,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.system_update_alt, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text('opencode $version cũ, cần ≥ $minSupportedOpencode'),
          ),
          FilledButton(
            onPressed: busy ? null : onUpdate,
            child: Text(busy ? 'Đang cập nhật…' : 'Cập nhật'),
          ),
        ],
      ),
    ),
  );
}

class LaneBadges extends ConsumerWidget {
  const LaneBadges({super.key, required this.lane, this.serverId});

  final Lane lane;
  final String? serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Wrap(
    spacing: 8,
    runSpacing: 4,
    children: [
      if (lane.terminalActive) const Text('● Đang chạy ở terminal'),
      if (serverId != null)
        if (ref.watch(outboxControllerProvider(serverId!)).label(lane.id)
            case final label?)
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: label == 'Gửi lỗi' ? Colors.red : Colors.blue,
            ),
          ),
      if (lane.pendingPermission > 0)
        Text('⚠️ Chờ duyệt (${lane.pendingPermission})'),
      if (lane.pendingQuestion > 0)
        Text('❓ Chờ trả lời (${lane.pendingQuestion})'),
      if (lane.backgroundWork.active)
        Text(
          '⏳ Chạy nền: ${lane.backgroundWork.summaryLabel}',
          style: TextStyle(fontSize: 12, color: Colors.blueGrey.shade600),
        ),
      if (staleLaneLabel(lane, ref.read(staleLaneClockProvider)())
          case final label?)
        Text(
          label,
          style: TextStyle(
            color: Colors.amber.shade800,
            fontWeight: FontWeight.w600,
          ),
        ),
      if (!lane.needsAttention && !lane.terminalActive)
        Text(switch (lane.status) {
          LaneStatus.busy => '⏳ Đang chạy',
          LaneStatus.idle => '✅ Rảnh',
          LaneStatus.error => '❌ Lỗi',
        }),
    ],
  );
}

class ChatPlaceholder extends StatelessWidget {
  const ChatPlaceholder({
    super.key,
    this.title,
    this.selected = false,
    this.transcriptMissing = false,
  });

  final String? title;
  final bool selected;
  final bool transcriptMissing;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null)
            Text(
              title!,
              style: Theme.of(context).textTheme.titleLarge,
              textAlign: TextAlign.center,
            ),
          const SizedBox(height: 12),
          if (!selected && !transcriptMissing)
            const Text(
              'Chọn một lane để xem cuộc trò chuyện.',
              textAlign: TextAlign.center,
            ),
          if (selected && title == null)
            const Text('Lane đang tải hoặc không còn tồn tại.'),
        ],
      ),
    ),
  );
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.icon,
    required this.message,
    this.onRetry,
  });

  final IconData icon;
  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.secondaryContainer,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(message)),
          if (onRetry != null)
            TextButton(onPressed: onRetry, child: const Text('Thử lại')),
        ],
      ),
    ),
  );
}

class _NewLaneDialog extends ConsumerStatefulWidget {
  const _NewLaneDialog({
    required this.projects,
    required this.onCreate,
    required this.serverId,
    this.initialDirectory,
  });

  final List<OpencodeProject> projects;
  final String? initialDirectory;
  final String serverId;
  final Future<OpencodeSession> Function(
    String directory,
    String? title,
    AgentBackendId backend,
    String? account,
  )
  onCreate;

  @override
  ConsumerState<_NewLaneDialog> createState() => _NewLaneDialogState();
}

class _NewLaneDialogState extends ConsumerState<_NewLaneDialog> {
  final _title = TextEditingController();
  late String _directory =
      widget.initialDirectory ?? widget.projects.first.rootDirectory;
  bool _saving = false;
  String? _error;
  AgentBackendId? _backend;
  String? _accountId;

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = ref.watch(sessionReadyBackendsProvider(widget.serverId));
    final backend =
        _backend ??
        (ready.contains(AgentBackendId.opencode)
            ? AgentBackendId.opencode
            : ready.firstOrNull ?? AgentBackendId.opencode);
    final accounts = ref.watch(claudeAccountInfoProvider(widget.serverId));
    final account = selectedClaudeAccount(
      accounts,
      selectedId: _accountId,
      recentId: ref
          .watch(recentClaudeAccountProvider)
          .asData
          ?.value[widget.serverId],
    );
    if (backend == AgentBackendId.claude) _accountId ??= account?.id;
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: const Text('Lane mới'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (ready.isNotEmpty)
                SessionCliPicker(
                  serverId: widget.serverId,
                  selected: backend,
                  enabled: !_saving,
                  onSelected: (value) => setState(() => _backend = value),
                ),
              if (backend == AgentBackendId.claude) ...[
                const Text('Tài khoản Claude'),
                ClaudeAccountPicker(
                  accounts: accounts,
                  selectedId: _accountId,
                  enabled: !_saving,
                  onSelected: (id) => setState(() => _accountId = id),
                  onRetry: () => ref.invalidate(
                    claudeAccountInfoProvider(widget.serverId),
                  ),
                  onRestart: () async {
                    await ref.read(restartBridgeProvider)(widget.serverId);
                    if (mounted) {
                      ref.invalidate(
                        claudeAccountInfoProvider(widget.serverId),
                      );
                    }
                  },
                ),
              ],
              DropdownButtonFormField<String>(
                key: const ValueKey('new-lane-project'),
                initialValue: _directory,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Project'),
                items: [
                  for (final project in widget.projects)
                    DropdownMenuItem(
                      value: project.rootDirectory,
                      child: Text(
                        widget.projects
                                    .where(
                                      (other) => other.name == project.name,
                                    )
                                    .length >
                                1
                            ? '${project.name} · ${project.rootDirectory}'
                            : sessionProjectLabel(project.rootDirectory),
                      ),
                    ),
                ],
                onChanged: _saving
                    ? null
                    : (value) => setState(() => _directory = value!),
              ),
              const SizedBox(height: 16),
              TextField(
                key: const ValueKey('new-lane-title'),
                controller: _title,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: 'Tiêu đề (tuỳ chọn)',
                ),
                textCapitalization: TextCapitalization.sentences,
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(_error!),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed:
                _saving || backend == AgentBackendId.claude && account == null
                ? null
                : () => _create(backend, account?.id),
            child: Text(_saving ? 'Đang tạo…' : 'Tạo lane'),
          ),
        ],
      ),
    );
  }

  Future<void> _create(AgentBackendId backend, String? account) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (backend == AgentBackendId.claude) {
        final current = (await ref.refresh(
          claudeAccountInfoProvider(widget.serverId).future,
        )).where((row) => row.id == account).firstOrNull;
        if (current == null || claudeAccountUnavailable(current) != null) {
          throw StateError(
            'Tài khoản đã chọn không còn sẵn sàng. Hãy chọn lại.',
          );
        }
      }
      await widget.onCreate(
        _directory,
        _title.text.trim().isEmpty ? null : _title.text.trim(),
        backend,
        account,
      );
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = backend == AgentBackendId.claude && error is StateError
              ? error.message.toString()
              : 'Không tạo được lane. Vui lòng thử lại.';
        });
      }
    }
  }
}
