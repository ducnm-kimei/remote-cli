import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/chat_models.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_row.dart';
import '../../ui/widgets/grouped_section.dart';
import '../chat/chat_controller.dart';
import '../chat/chat_state.dart';
import '../lanes/lanes_controller.dart';
import '../servers/connection_screen.dart';
import 'account_handoff_controller.dart';
import 'account_handoff_models.dart';
import 'handoff_controller.dart';
import 'handoff_repository.dart';
import 'handoff_transcript.dart';

Future<void> showAccountHandoff(BuildContext context, ChatKey key) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: IosColors.resolve(IosColors.groupedBackground, context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      clipBehavior: Clip.antiAlias,
      builder: (context) => FractionallySizedBox(
        heightFactor: .9,
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Chuyển tài khoản/CLI…',
                        style: IosTypography.navigationTitle,
                      ),
                    ),
                    CupertinoButton(
                      padding: const EdgeInsets.all(12),
                      onPressed: () => Navigator.pop(context),
                      child: const Icon(
                        CupertinoIcons.xmark_circle_fill,
                        semanticLabel: 'Đóng',
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(bottom: 24),
                  child: AccountHandoffChoices(chatKey: key, manual: true),
                ),
              ),
            ],
          ),
        ),
      ),
    );

Future<bool> _confirmHandoffForceClose(BuildContext context) async =>
    await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Đóng phiên rồi chuyển?'),
        message: const Text(
          'Tiến trình terminal của phiên sẽ bị dừng. Lịch sử trò chuyện vẫn được giữ, sau đó app tạo phiên mới ở tài khoản đích.',
        ),
        actions: [
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Đóng phiên rồi chuyển'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    ) ==
    true;

Future<bool> _confirmHandoffContinueAfterWarning(BuildContext context) async =>
    await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Chưa xác định được tiến trình'),
        message: const Text(
          'Bridge không xác định được tiến trình terminal, nên nó có thể vẫn đang chạy. Vẫn tiếp tục chuyển phiên?',
        ),
        actions: [
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Vẫn chuyển'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    ) ==
    true;

class HandoffAccountIdentity extends ConsumerWidget {
  const HandoffAccountIdentity({super.key, required this.chatKey});
  final ChatKey chatKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (backendForSession(chatKey.sessionId) != AgentBackendId.claude) {
      return const SizedBox.shrink();
    }
    final snapshot = ref.watch(accountHandoffProvider(chatKey));
    if (snapshot.limited ||
        snapshot.resumeFailed ||
        ref.watch(handoffResumeProvider(chatKey)) != null) {
      return const SizedBox.shrink();
    }
    final lane = ref
        .watch(lanesControllerProvider(chatKey.serverId))
        .lanes[chatKey.sessionId];
    final id = snapshot.source?.account ?? lane?.accountId;
    final account = snapshot.accounts.where((a) => a.id == id).firstOrNull;
    final label =
        account?.label ??
        snapshot.source?.accountLabel ??
        lane?.accountLabel ??
        id;
    return TextButton.icon(
      key: const ValueKey('chat-claude-account'),
      onPressed: () => showAccountHandoff(context, chatKey),
      icon: const Icon(Icons.account_circle_outlined, size: 16),
      label: Text(
        'Claude · ${label ?? (snapshot.loading ? 'Đang tải tài khoản…' : 'Chưa xác định tài khoản · thử lại')}'
        '${account?.email == null ? '' : ' · ${account!.email}'}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

class HandoffAcknowledgementCard extends StatelessWidget {
  const HandoffAcknowledgementCard({
    super.key,
    required this.text,
    required this.onStop,
  });
  final String text;
  final VoidCallback? onStop;
  @override
  Widget build(BuildContext context) => Card(
    key: const ValueKey('handoff-acknowledgement'),
    color: Theme.of(context).colorScheme.secondaryContainer,
    child: ExpansionTile(
      initiallyExpanded: true,
      title: const Text('XÁC NHẬN HIỂU'),
      trailing: TextButton(onPressed: onStop, child: const Text('Dừng')),
      children: [
        Padding(padding: const EdgeInsets.all(12), child: SelectableText(text)),
      ],
    ),
  );
}

class HandoffChatPanel extends ConsumerWidget {
  const HandoffChatPanel({super.key, required this.chatKey});
  final ChatKey chatKey;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot =
        backendForSession(chatKey.sessionId) == AgentBackendId.opencode
        ? const AccountHandoffSnapshot()
        : ref.watch(accountHandoffProvider(chatKey));
    final chat = ref.watch(chatControllerProvider(chatKey));
    final data = ref.watch(handoffRepositoryProvider).asData?.value;
    final incoming = data?.incoming(chatKey.serverId, chatKey.sessionId);
    final outgoing = data?.outgoing(
      chatKey.serverId,
      chatKey.sessionId,
      includePending: true,
    );
    final acknowledgement = handoffAcknowledgement(
      chat.messages,
      afterId: incoming?.messageId,
    );
    final resume = ref.watch(handoffResumeProvider(chatKey));
    final showBanner =
        snapshot.limited ||
        snapshot.resumeFailed ||
        resume != null ||
        outgoing?.accepted == false;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showBanner && outgoing?.accepted != true)
          Container(
            key: const ValueKey('handoff-limit-banner'),
            color: IosColors.resolve(IosColors.warningBackground, context),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    outgoing?.accepted == false
                        ? 'Bàn giao chưa hoàn tất'
                        : resume != null
                        ? 'Chờ reset · ${handoffTime(resume.at)}'
                        : snapshot.limited
                        ? 'Hết limit · ${snapshot.resetsAt == null ? 'chưa rõ giờ reset' : 'reset ${handoffTime(snapshot.resetsAt!)}'}'
                        : 'Chưa tự tiếp tục được',
                    style: IosTypography.caption,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                CupertinoButton(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 8,
                  ),
                  onPressed: () => showAccountHandoff(context, chatKey),
                  child: Text(
                    outgoing?.accepted == false ? 'Tiếp tục' : 'Chuyển',
                    style: IosTypography.caption,
                  ),
                ),
              ],
            ),
          ),
        if (acknowledgement != null)
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .3,
            ),
            child: SingleChildScrollView(
              child: HandoffAcknowledgementCard(
                text: acknowledgement,
                onStop: chat.connected
                    ? () => unawaited(
                        ref
                            .read(chatControllerProvider(chatKey).notifier)
                            .stop(),
                      )
                    : null,
              ),
            ),
          ),
      ],
    );
  }
}

class AccountHandoffChoices extends ConsumerStatefulWidget {
  const AccountHandoffChoices({
    super.key,
    required this.chatKey,
    this.manual = false,
  });
  final ChatKey chatKey;
  final bool manual;
  @override
  ConsumerState<AccountHandoffChoices> createState() =>
      _AccountHandoffChoicesState();
}

class _AccountHandoffChoicesState extends ConsumerState<AccountHandoffChoices> {
  HandoffDepth? _depth;
  String? _selected;
  final _models = <String, ChatModel?>{};
  bool _working = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    scheduleMicrotask(() {
      if (mounted) {
        unawaited(
          ref.read(accountHandoffProvider(widget.chatKey).notifier).refresh(),
        );
      }
    });
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (_working) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is StateError
              ? error.message.toString()
              : error is RcBridgeException
              ? error.message
              : 'Không hoàn tất yêu cầu. Hãy kiểm tra kết nối và thử lại.',
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _manageAccount() async {
    // Keep management above the sheet and the session's root navigator route.
    await Navigator.of(context, rootNavigator: true).push<void>(
      CupertinoPageRoute(
        builder: (_) => ConnectionScreen(
          serverId: widget.chatKey.serverId,
          autoLeaveOnReady: false,
        ),
      ),
    );
    if (mounted) {
      await ref
          .read(accountHandoffProvider(widget.chatKey).notifier)
          .refreshGroup(AgentBackendId.claude);
    }
  }

  Future<void> _openDestination(String id) async {
    if (!mounted) return;
    final router = GoRouter.of(context);
    if (widget.manual) Navigator.of(context).pop();
    router.go(
      '/servers/${Uri.encodeComponent(widget.chatKey.serverId)}/lanes/${Uri.encodeComponent(id)}',
    );
  }

  Widget _targetRow(
    HandoffTarget target, {
    required bool disabled,
    required bool failed,
  }) {
    final enabled = target.enabled && !disabled && !failed;
    final row = GroupedRow(
      key: ValueKey('handoff-target-${target.identity}'),
      title: Text(target.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        target.disabledReason ??
            (failed
                ? 'Chưa tải được trạng thái'
                : 'Sẵn sàng${target.plan == null ? '' : ' · ${target.plan}'}'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Icon(
        _selected == target.identity
            ? CupertinoIcons.check_mark_circled_solid
            : CupertinoIcons.circle,
        size: 22,
        color: IosColors.resolve(
          enabled ? IosColors.accent : IosColors.secondaryLabel,
          context,
        ),
      ),
      onTap: enabled ? () => setState(() => _selected = target.identity) : null,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          enabled: enabled,
          selected: _selected == target.identity,
          child: Opacity(
            opacity: target.enabled && !failed ? 1 : .5,
            child: row,
          ),
        ),
        if (target.recoveryAction != null)
          Align(
            alignment: Alignment.centerLeft,
            child: CupertinoButton(
              key: ValueKey('handoff-recover-${target.identity}'),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              onPressed: _working ? null : _manageAccount,
              child: Text(target.recoveryAction!),
            ),
          ),
      ],
    );
  }

  Widget _groupStatus(AgentBackendId backend, AccountHandoffSnapshot snapshot) {
    final controller = ref.read(
      accountHandoffProvider(widget.chatKey).notifier,
    );
    if (snapshot.loadingGroups.contains(backend)) {
      return GroupedRow(
        title: Text(
          'Đang tải ${backend == AgentBackendId.claude ? 'tài khoản' : backend.label}…',
        ),
        trailing: const CupertinoActivityIndicator(),
      );
    }
    final error = snapshot.groupErrors[backend];
    if (error == null) return const SizedBox.shrink();
    return Padding(
      key: ValueKey('handoff-group-error-${backend.name}'),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(error, style: IosTypography.caption),
          CupertinoButton(
            key: ValueKey('handoff-retry-${backend.name}'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            onPressed: _working ? null : () => controller.refreshGroup(backend),
            child: Text(
              'Thử lại ${backend == AgentBackendId.claude ? 'tài khoản Claude' : backend.label}',
            ),
          ),
        ],
      ),
    );
  }

  Widget _modelPicker(HandoffTarget target, bool disabled) {
    final model = _models[target.identity] ?? target.model;
    final models = {
      for (final m in [?model, ...target.models]) m.id: m,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Model', style: IosTypography.caption),
          if (models.isNotEmpty)
            DropdownButton<String>(
              key: const ValueKey('handoff-model'),
              isExpanded: true,
              value: model?.id,
              items: [
                for (final m in models.values)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text(
                      m.id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: disabled
                  ? null
                  : (id) =>
                        setState(() => _models[target.identity] = models[id]),
            )
          else
            Text(target.modelLabel),
          if (target.backend != AgentBackendId.claude && target.models.isEmpty)
            TextButton(
              onPressed: disabled
                  ? null
                  : () async {
                      var value = model?.modelId ?? '';
                      final name = await showDialog<String>(
                        context: context,
                        builder: (dialog) => AlertDialog(
                          title: Text('Model ${target.backend.label}'),
                          content: TextFormField(
                            initialValue: value,
                            onChanged: (text) => value = text,
                            decoration: const InputDecoration(
                              labelText: 'Tên model',
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialog),
                              child: const Text('Huỷ'),
                            ),
                            TextButton(
                              onPressed: () =>
                                  Navigator.pop(dialog, value.trim()),
                              child: const Text('Chọn'),
                            ),
                          ],
                        ),
                      );
                      if (mounted && name != null && name.isNotEmpty) {
                        setState(
                          () => _models[target.identity] = ChatModel(
                            providerId: target.backend.name,
                            modelId: name,
                          ),
                        );
                      }
                    },
              child: const Text('Đổi model đích'),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final key = widget.chatKey;
    final snapshot = ref.watch(accountHandoffProvider(key));
    final controller = ref.read(accountHandoffProvider(key).notifier);
    final resume = ref.watch(handoffResumeProvider(key));
    final chat = ref.watch(chatControllerProvider(key));
    final lane = ref
        .watch(lanesControllerProvider(key.serverId))
        .lanes[key.sessionId];
    final transfer = ref.watch(
      handoffControllerProvider(key.serverId),
    )[key.sessionId];
    final outgoing = ref
        .watch(handoffRepositoryProvider)
        .asData
        ?.value
        .outgoing(key.serverId, key.sessionId, includePending: true);
    final pending = outgoing?.accepted == false;
    final waiting =
        !snapshot.limited &&
        (chat.requests.isNotEmpty ||
            lane?.isWaiting == true ||
            snapshot.source?.waitingFor != null ||
            snapshot.source?.state == AgentSessionState.waiting);
    final running =
        !snapshot.limited &&
        (chat.busy ||
            lane?.isRunning == true ||
            snapshot.source?.state == AgentSessionState.running ||
            const {
              BridgeSessionStatus.busy,
              BridgeSessionStatus.active,
            }.contains(snapshot.source?.status));
    final forceableHeld =
        !waiting &&
        !running &&
        (snapshot.source?.liveOnTerminal == true ||
            snapshot.source?.liveKind != null);
    final busy = running;
    final working = _working || transfer?.transferring == true;
    final disabled =
        working ||
        waiting ||
        busy ||
        pending ||
        resume != null && !snapshot.limited;
    final depth =
        _depth ??
        (snapshot.limited ? HandoffDepth.standard : HandoffDepth.lite);
    final sourceId = snapshot.source?.account ?? lane?.accountId;
    final account = snapshot.accounts
        .where((a) => a.id == sourceId)
        .firstOrNull;
    final sourceLabel =
        account?.label ??
        snapshot.source?.accountLabel ??
        lane?.accountLabel ??
        sourceId ??
        lane?.backend.label ??
        'Phiên hiện tại';
    final selected = snapshot.targets
        .where((t) => t.identity == _selected)
        .firstOrNull;
    final claude = snapshot.targets
        .where((t) => t.backend == AgentBackendId.claude)
        .toList();
    final others = snapshot.targets
        .where((t) => t.backend != AgentBackendId.claude)
        .toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GroupedSection(
          title: 'Hiện tại',
          children: [
            GroupedRow(
              icon: CupertinoIcons.person_crop_circle,
              title: Text(sourceLabel),
              subtitle: Text(
                snapshot.limited
                    ? 'Hết limit · ${snapshot.resetsAt == null ? 'chưa rõ giờ reset' : 'reset ${handoffTime(snapshot.resetsAt!)}'}'
                    : lane?.backend.label ?? 'Phiên hiện tại',
              ),
            ),
          ],
        ),
        if (snapshot.error != null ||
            _error != null ||
            waiting ||
            busy ||
            forceableHeld ||
            pending ||
            resume != null)
          GroupedSection(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (snapshot.error != null) ...[
                      Text(snapshot.error!),
                      TextButton(
                        onPressed: working ? null : controller.refresh,
                        child: const Text('Thử lại trạng thái phiên'),
                      ),
                    ],
                    if (_error != null)
                      Text(
                        _error!,
                        key: const ValueKey('handoff-action-error'),
                      ),
                    if (waiting)
                      const Text(
                        'Đang chờ quyền/câu hỏi. Hãy trả lời trước khi chuyển.',
                      ),
                    if (busy && !waiting) ...[
                      const Text(
                        'Phiên đang chạy. Cần dừng (interrupt) trước khi chuyển.',
                      ),
                      TextButton(
                        onPressed: working
                            ? null
                            : () => _perform(() async {
                                final client = sessionClient(
                                  ref.read(laneClientProvider(key.serverId)),
                                  key.sessionId,
                                );
                                if (client == null || lane == null) {
                                  throw StateError('Chưa kết nối CLI.');
                                }
                                await client.abort(
                                  key.sessionId,
                                  directory: lane.directory,
                                );
                                await controller.refresh();
                              }),
                        child: const Text('Dừng trước khi chuyển'),
                      ),
                    ],
                    if (forceableHeld)
                      const Text(
                        'Phiên đang mở ở terminal nhưng không chạy lượt nào. Khi chuyển, tiến trình terminal của phiên sẽ bị dừng; lịch sử vẫn được giữ.',
                      ),
                    if (pending) ...[
                      const Text(
                        'Bàn giao đã được lưu. Tiếp tục để đối chiếu phiên đích.',
                      ),
                      TextButton(
                        onPressed: working
                            ? null
                            : () => _perform(() async {
                                await ref
                                    .read(
                                      handoffControllerProvider(key.serverId)
                                          .notifier,
                                    )
                                    .recoverPending();
                                if (!mounted) return;
                                final link =
                                    (await ref.read(
                                      handoffRepositoryProvider.future,
                                    )).outgoing(
                                      key.serverId,
                                      key.sessionId,
                                      includePending: true,
                                    );
                                if (link?.accepted == true) {
                                  await _openDestination(link!.newId);
                                }
                              }),
                        child: const Text('Thử lại bàn giao đã lưu'),
                      ),
                      if (outgoing!.newId.isEmpty && !outgoing.createAttempted)
                        TextButton(
                          onPressed: working
                              ? null
                              : () => _perform(
                                  () => ref
                                      .read(
                                        handoffControllerProvider(key.serverId)
                                            .notifier,
                                      )
                                      .discardAccountDraft(key.sessionId),
                                ),
                          child: const Text('Chọn đích khác'),
                        ),
                    ],
                    if (resume != null) ...[
                      Text(
                        'Sẽ tiếp tục lúc ${handoffTime(snapshot.resetsAt?.isAfter(resume.at) == true ? snapshot.resetsAt! : resume.at)}',
                      ),
                      const Text(
                        'Bridge tự kiểm tra reset khi app đóng; tối đa 3 lần hẹn lại.',
                      ),
                      TextButton(
                        onPressed: working || controller.bridge == null
                            ? null
                            : () => _perform(
                                () => ref
                                    .read(handoffResumeProvider(key).notifier)
                                    .cancel(controller.bridge!),
                              ),
                        child: const Text('Huỷ chờ reset'),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        GroupedSection(
          title: 'Tài khoản Claude',
          footer: snapshot.allClaudeBlocked
              ? Text(
                  'Tất cả tài khoản Claude đã hết limit.${snapshot.earliestReset == null ? '' : ' Reset sớm nhất ${handoffTime(snapshot.earliestReset!)}.'}',
                )
              : null,
          children: [
            for (final target in claude)
              _targetRow(
                target,
                disabled: disabled,
                failed: snapshot.groupErrors.containsKey(target.backend),
              ),
            _groupStatus(AgentBackendId.claude, snapshot),
            if (claude.isEmpty &&
                !snapshot.loadingGroups.contains(AgentBackendId.claude) &&
                !snapshot.groupErrors.containsKey(AgentBackendId.claude))
              const GroupedRow(title: Text('Chưa có tài khoản khác')),
            GroupedRow(
              title: const Text('Quản lý tài khoản'),
              chevron: true,
              onTap: working ? null : _manageAccount,
            ),
          ],
        ),
        GroupedSection(
          title: 'CLI khác',
          children: [
            for (final target in others)
              _targetRow(
                target,
                disabled: disabled,
                failed: snapshot.groupErrors.containsKey(target.backend),
              ),
            _groupStatus(AgentBackendId.antigravity, snapshot),
            _groupStatus(AgentBackendId.opencode, snapshot),
            if (others.isEmpty &&
                snapshot.loadingGroups.difference({
                  AgentBackendId.claude,
                }).isEmpty &&
                snapshot.groupErrors.keys.every(
                  (b) => b == AgentBackendId.claude,
                ))
              const GroupedRow(title: Text('Chưa có CLI khác sẵn sàng')),
          ],
        ),
        if (selected != null && selected.enabled) ...[
          GroupedSection(
            title: 'Tuỳ chọn chuyển',
            children: [
              _modelPicker(selected, disabled),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text('Độ sâu', style: IosTypography.caption),
                    DropdownButton<HandoffDepth>(
                      isExpanded: true,
                      value: depth,
                      items: [
                        for (final value in HandoffDepth.values)
                          DropdownMenuItem(
                            value: value,
                            child: Text(
                              value == HandoffDepth.lite ? 'Gọn' : 'Đầy đủ',
                            ),
                          ),
                      ],
                      onChanged: disabled
                          ? null
                          : (value) => setState(() => _depth = value),
                    ),
                    Text(depth.description, style: IosTypography.caption),
                  ],
                ),
              ),
            ],
          ),
          if (lane?.backend != selected.backend)
            Padding(
              padding: const EdgeInsets.fromLTRB(32, 12, 32, 0),
              child: Text(
                'Ngữ cảnh code sẽ gửi sang ${selected.backend == AgentBackendId.claude
                    ? 'Anthropic'
                    : selected.backend == AgentBackendId.antigravity
                    ? 'Google'
                    : 'nhà cung cấp của model đã chọn'} qua server của bạn.',
                style: IosTypography.caption.copyWith(
                  color: IosColors.resolve(IosColors.warningLabel, context),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
            child: CupertinoButton.filled(
              key: const ValueKey('handoff-transfer'),
              onPressed:
                  disabled || snapshot.groupErrors.containsKey(selected.backend)
                  ? null
                  : () => _perform(() async {
                      if (ref.read(handoffResumeProvider(key)) != null) {
                        final daemon = controller.bridge;
                        if (daemon == null) {
                          throw StateError('Chưa kết nối bridge.');
                        }
                        await ref
                            .read(handoffResumeProvider(key).notifier)
                            .cancel(daemon);
                      }
                      final link = await ref
                          .read(
                            handoffControllerProvider(key.serverId).notifier,
                          )
                          .transferAccount(
                            key.sessionId,
                            target: selected.withModel(
                              _models[selected.identity] ?? selected.model,
                            ),
                            depth: depth,
                            limited: snapshot.limited || snapshot.resumeFailed,
                            confirmForceClose: forceableHeld
                                ? () => _confirmHandoffForceClose(context)
                                : null,
                            confirmContinueAfterWarning: forceableHeld
                                ? (_) => _confirmHandoffContinueAfterWarning(
                                    context,
                                  )
                                : null,
                          );
                      if (link?.accepted == true) {
                        await _openDestination(link!.newId);
                      }
                    }),
              child: Text(forceableHeld ? 'Đóng phiên rồi chuyển' : 'Chuyển'),
            ),
          ),
        ],
        if (snapshot.limited &&
            resume == null &&
            controller.bridge != null &&
            !pending)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: CupertinoButton(
              onPressed: working
                  ? null
                  : () => _perform(
                      () => ref
                          .read(handoffResumeProvider(key).notifier)
                          .schedule(
                            controller.bridge!,
                            snapshot.resetsAt ??
                                DateTime.now().add(const Duration(minutes: 1)),
                          ),
                    ),
              child: const Text(
                'Chờ reset rồi tự tiếp tục',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: CupertinoButton(
            onPressed: working ? null : controller.refresh,
            child: const Text(
              'Làm mới danh sách đích',
              textAlign: TextAlign.center,
            ),
          ),
        ),
        if (working)
          const Padding(
            padding: EdgeInsets.all(16),
            child: CupertinoActivityIndicator(),
          ),
      ],
    );
  }
}
