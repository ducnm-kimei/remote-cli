import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/chat_models.dart';
import '../chat/chat_controller.dart';
import '../chat/chat_state.dart';
import '../lanes/lanes_controller.dart';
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
      builder: (_) => FractionallySizedBox(
        heightFactor: .85,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: AccountHandoffChoices(chatKey: key, manual: true),
        ),
      ),
    );

class HandoffAccountIdentity extends ConsumerWidget {
  const HandoffAccountIdentity({super.key, required this.chatKey});
  final ChatKey chatKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (backendForSession(chatKey.sessionId) != AgentBackendId.claude) {
      return const SizedBox.shrink();
    }
    final snapshot = ref.watch(accountHandoffProvider(chatKey));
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
    if (!snapshot.limited &&
        !snapshot.resumeFailed &&
        acknowledgement == null &&
        resume == null &&
        outgoing?.accepted != false) {
      return const SizedBox.shrink();
    }
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .35,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if ((snapshot.limited || snapshot.resumeFailed || resume != null) &&
                outgoing == null)
              AccountHandoffChoices(chatKey: chatKey),
            if (outgoing?.accepted == false)
              TextButton(
                onPressed: () => ref
                    .read(handoffControllerProvider(chatKey.serverId).notifier)
                    .recoverPending(),
                child: const Text('Thử lại bàn giao đã lưu'),
              ),
            if (outgoing?.accepted == false &&
                outgoing!.newId.isEmpty &&
                !outgoing.createAttempted)
              TextButton(
                onPressed: () async {
                  try {
                    await ref
                        .read(
                          handoffControllerProvider(chatKey.serverId).notifier,
                        )
                        .discardAccountDraft(chatKey.sessionId);
                  } catch (_) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Chưa thể đổi đích. Hãy thử lại bàn giao để đối chiếu phiên đã tạo.',
                          ),
                        ),
                      );
                    }
                  }
                },
                child: const Text('Chọn đích khác'),
              ),
            if (acknowledgement != null)
              HandoffAcknowledgementCard(
                text: acknowledgement,
                onStop: chat.connected
                    ? () => unawaited(
                        ref
                            .read(chatControllerProvider(chatKey).notifier)
                            .stop(),
                      )
                    : null,
              ),
          ],
        ),
      ),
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
    final waiting =
        chat.requests.isNotEmpty ||
        lane?.isWaiting == true ||
        snapshot.source?.waitingFor != null;
    final busy = snapshot.source == null
        ? chat.busy || lane?.isRunning == true
        : const {
            BridgeSessionStatus.busy,
            BridgeSessionStatus.active,
          }.contains(snapshot.source?.status);
    final disabled =
        _working ||
        transfer?.transferring == true ||
        waiting ||
        busy ||
        snapshot.loading ||
        (snapshot.error != null && !snapshot.resumeFailed) ||
        !chat.connected ||
        resume != null;
    final depth =
        _depth ??
        (snapshot.limited ? HandoffDepth.standard : HandoffDepth.lite);
    final sourceBackend = lane?.backend;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              snapshot.limited
                  ? '${snapshot.source?.accountLabel ?? snapshot.source?.account ?? 'Tài khoản'} đang bị khoá'
                  : 'Chuyển tài khoản/CLI…',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (snapshot.limited)
              Text(
                snapshot.resetsAt == null
                    ? 'Chưa rõ giờ reset'
                    : 'Reset lúc ${handoffTime(snapshot.resetsAt!)} (giờ địa phương)',
              ),
            if (snapshot.allClaudeBlocked)
              Text(
                'Tất cả tài khoản Claude đã hết limit.'
                '${snapshot.earliestReset == null ? '' : ' Reset sớm nhất ${handoffTime(snapshot.earliestReset!)}.'}',
              ),
            if (snapshot.loading) const LinearProgressIndicator(),
            if (snapshot.error != null) Text(snapshot.error!),
            if (_error != null) Text(_error!),
            if (waiting)
              const Text(
                'Đang chờ quyền/câu hỏi. Hãy trả lời trước khi chuyển.',
              ),
            if (busy && !waiting) ...[
              const Text(
                'Phiên đang chạy. Cần dừng (interrupt) trước khi chuyển.',
              ),
              TextButton(
                onPressed: _working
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
            if (resume != null) ...[
              Text(
                'Sẽ tiếp tục lúc ${handoffTime(snapshot.resetsAt?.isAfter(resume.at) == true ? snapshot.resetsAt! : resume.at)}'
                '${resume.state == 'scheduling' ? ' · đang đối chiếu lịch hẹn' : ''}',
              ),
              const Text(
                'Bridge tự kiểm tra reset khi app đóng; tối đa 3 lần hẹn lại.',
              ),
              TextButton(
                onPressed: _working || controller.bridge == null
                    ? null
                    : () => _perform(
                        () => ref
                            .read(handoffResumeProvider(key).notifier)
                            .cancel(controller.bridge!),
                      ),
                child: const Text('Huỷ chờ reset'),
              ),
            ] else ...[
              DropdownButton<HandoffDepth>(
                value: depth,
                isExpanded: true,
                items: [
                  for (final value in HandoffDepth.values)
                    DropdownMenuItem(
                      value: value,
                      child: Text(
                        value.description,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                ],
                onChanged: _working
                    ? null
                    : (value) => setState(() => _depth = value),
              ),
              for (final target in snapshot.targets) ...[
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  key: ValueKey('handoff-target-${target.identity}'),
                  enabled: target.enabled && !disabled,
                  title: Text(target.label),
                  subtitle: Text(
                    'Đã đăng nhập${target.plan == null ? '' : ' · ${target.plan}'}\n'
                    '${target.withModel(_models[target.identity] ?? target.model).modelLabel}\n'
                    '${target.disabledReason == null ? '' : '${target.disabledReason}\n'}${depth.description}'
                    '${sourceBackend != target.backend ? '\nNgữ cảnh code sẽ gửi sang ${target.backend == AgentBackendId.claude
                              ? 'Anthropic'
                              : target.backend == AgentBackendId.antigravity
                              ? 'Google'
                              : 'nhà cung cấp của model đã chọn'} qua server của bạn.' : ''}',
                  ),
                  trailing: const Icon(Icons.arrow_forward),
                  onTap: !target.enabled || disabled
                      ? null
                      : () => _perform(() async {
                          final link = await ref
                              .read(
                                handoffControllerProvider(key.serverId)
                                    .notifier,
                              )
                              .transferAccount(
                                key.sessionId,
                                target: target.withModel(
                                  _models[target.identity] ?? target.model,
                                ),
                                depth: depth,
                                limited:
                                    snapshot.limited || snapshot.resumeFailed,
                              );
                          if (!context.mounted ||
                              link == null ||
                              !link.accepted) {
                            return;
                          }
                          if (widget.manual) Navigator.of(context).pop();
                          context.go(
                            '/servers/${Uri.encodeComponent(key.serverId)}/lanes/${Uri.encodeComponent(link.newId)}',
                          );
                        }),
                ),
                if (target.models.isNotEmpty)
                  DropdownButton<String>(
                    isExpanded: true,
                    value: (_models[target.identity] ?? target.model)?.id,
                    hint: const Text('Model đích'),
                    items:
                        {
                              for (final m in [?target.model, ...target.models])
                                m.id: m,
                            }.values
                            .map(
                              (m) => DropdownMenuItem(
                                value: m.id,
                                child: Text(
                                  m.id,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                    onChanged: disabled || !target.enabled
                        ? null
                        : (id) => setState(() {
                            _models[target.identity] =
                                [?target.model, ...target.models]
                                    .whereType<ChatModel>()
                                    .where((m) => m.id == id)
                                    .firstOrNull;
                          }),
                  ),
                if (target.backend != AgentBackendId.claude &&
                    target.models.isEmpty)
                  TextButton(
                    onPressed: disabled || !target.enabled
                        ? null
                        : () async {
                            var value =
                                (_models[target.identity] ?? target.model)
                                    ?.modelId ??
                                '';
                            final model = await showDialog<String>(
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
                            if (mounted && model != null && model.isNotEmpty) {
                              setState(
                                () => _models[target.identity] = ChatModel(
                                  providerId: target.backend.name,
                                  modelId: model,
                                ),
                              );
                            }
                          },
                    child: const Text('Đổi model đích'),
                  ),
              ],
              if (snapshot.limited && controller.bridge != null)
                TextButton(
                  onPressed: _working || busy || waiting
                      ? null
                      : () => _perform(() async {
                          await ref
                              .read(handoffResumeProvider(key).notifier)
                              .schedule(
                                controller.bridge!,
                                snapshot.resetsAt ??
                                    DateTime.now().add(
                                      const Duration(minutes: 1),
                                    ),
                              );
                        }),
                  child: const Text('Chờ reset rồi tự tiếp tục'),
                ),
            ],
            TextButton(
              onPressed: _working ? null : controller.refresh,
              child: const Text('Làm mới danh sách đích'),
            ),
            if (_working || transfer?.transferring == true)
              const LinearProgressIndicator(),
          ],
        ),
      ),
    );
  }
}
