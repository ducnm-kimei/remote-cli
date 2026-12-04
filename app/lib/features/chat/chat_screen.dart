import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/semver.dart';
import '../lanes/lane_state.dart';
import '../handoff/handoff_controller.dart';
import '../handoff/handoff_policy.dart';
import '../handoff/handoff_repository.dart';
import '../handoff/handoff_transcript.dart';
import '../handoff/handoff_widgets.dart';
import 'chat_controller.dart';
import 'chat_state.dart';
import 'message_view.dart';
import 'request_cards.dart';

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({
    super.key,
    required this.serverId,
    required this.lane,
    this.onBack,
  });
  final String serverId;
  final Lane lane;
  final VoidCallback? onBack;
  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  bool _atBottom = true;
  bool _newMessages = false;
  bool _bottomScheduled = false;
  ChatKey get _key => (serverId: widget.serverId, sessionId: widget.lane.id);
  ChatController get _controller =>
      ref.read(chatControllerProvider(_key).notifier);

  @override
  void initState() {
    super.initState();
    _text.text = ref.read(chatPreferencesProvider(_key)).draft;
    _scroll.addListener(_onScroll);
    scheduleMicrotask(() {
      if (mounted) {
        unawaited(
          ref
              .read(handoffControllerProvider(widget.serverId).notifier)
              .inspect(widget.lane.id)
              .catchError((Object _) => const HandoffDecision()),
        );
      }
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    _atBottom = _scroll.position.maxScrollExtent - _scroll.offset < 72;
    if (_atBottom && _newMessages) setState(() => _newMessages = false);
  }

  void _bottom() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(_scroll.position.maxScrollExtent);
    _atBottom = true;
    if (_newMessages) setState(() => _newMessages = false);
  }

  void _scheduleBottom() {
    if (_bottomScheduled) return;
    _bottomScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomScheduled = false;
      if (mounted && _atBottom) _bottom();
    });
  }

  Future<void> _perform(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Không gửi được yêu cầu. Vui lòng thử lại.'),
          ),
        );
      }
    }
  }

  Future<void> _send() async {
    final text = _text.text;
    if (text.trim().isEmpty) return;
    _atBottom = true;
    _text.clear();
    final sent = await _controller.send(text);
    if (!sent && mounted) {
      _text.text = text;
      ref.read(chatPreferencesProvider(_key).notifier).draft(text);
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Không gửi được tin nhắn. Bấm Gửi lại dưới tin để thử lại.',
          ),
        ),
      );
    }
  }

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
      // Shared connection state displays the error and final log lines.
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(chatControllerProvider(_key));
    final preferences = ref.watch(chatPreferencesProvider(_key));
    final handoff = ref.watch(
      handoffControllerProvider(widget.serverId),
    )[widget.lane.id];
    final handoffData = ref.watch(handoffRepositoryProvider).asData?.value;
    final outgoing = handoffData?.outgoing(widget.serverId, widget.lane.id);
    final incoming = handoffData?.incoming(widget.serverId, widget.lane.id);
    final transferring =
        (handoff?.transferring ?? false) || incoming?.accepted == false;
    final decision =
        handoff?.decision ??
        const HandoffPolicy().evaluate(
          contextTokens: state.lastAssistant?.contextTokens ?? 0,
          turns: 0,
          busy: state.busy,
        );
    void openLane(String id) => context.go(
      '/servers/${Uri.encodeComponent(widget.serverId)}/lanes/${Uri.encodeComponent(id)}',
    );
    final serverConnection = ref.watch(
      connectionManagerProvider.select(
        (connections) =>
            connections[widget.serverId] ?? const ServerConnection(),
      ),
    );
    final model =
        preferences.model ??
        state.lastAssistant?.model ??
        state.options.defaultModel;
    final agent =
        preferences.agent ??
        state.lastAssistant?.agent ??
        state.options.defaultAgent;
    ref.listen(chatControllerProvider(_key), (before, next) {
      if (before?.revision == next.revision) return;
      if (_atBottom) {
        _scheduleBottom();
      } else if (!_newMessages) {
        setState(() => _newMessages = true);
      }
    });
    ref.listen(handoffControllerProvider(widget.serverId), (before, next) {
      final old = before?[widget.lane.id]?.decision;
      final current = next[widget.lane.id]?.decision;
      if (current?.canTransfer == true && current?.reason != old?.reason) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${current!.reason} Sẽ tóm tắt khi gửi tin tiếp theo.',
            ),
          ),
        );
      }
    });
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 78,
        automaticallyImplyLeading: false,
        leading: widget.onBack == null
            ? null
            : IconButton(
                tooltip: 'Về danh sách lane',
                onPressed: widget.onBack,
                icon: const Icon(Icons.arrow_back),
              ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.lane.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              state.busy
                  ? '⏳ Đang chạy'
                  : state.status == 'error'
                  ? '❌ Lỗi'
                  : '✅ Rảnh',
              style: Theme.of(context).textTheme.labelSmall,
            ),
            ContextMeter(
              decision: decision,
              budget: handoffData?.settings.budget ?? 150000,
              onTap: () => showDialog<void>(
                context: context,
                builder: (dialogContext) => AlertDialog(
                  title: const Text('Context của lane'),
                  content: Text(
                    '${decision.reason.isEmpty ? 'Theo dõi input + cache đọc/ghi của lượt gần nhất.' : decision.reason}\n'
                    'Tự chuyển sau khi lane rảnh và bạn gửi tin tiếp theo. Không ngắt agent đang chạy.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext),
                      child: const Text('Đóng'),
                    ),
                    FilledButton(
                      onPressed:
                          state.busy ||
                              transferring ||
                              outgoing != null ||
                              !state.connected
                          ? null
                          : () {
                              Navigator.pop(dialogContext);
                              unawaited(
                                _perform(() async {
                                  await ref
                                      .read(
                                        handoffControllerProvider(
                                          widget.serverId,
                                        ).notifier,
                                      )
                                      .transfer(
                                        widget.lane.id,
                                        model: model,
                                        agent: agent,
                                        manual: true,
                                      );
                                }),
                              );
                            },
                      child: const Text('Tóm tắt & chuyển lane ngay'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        actions: [
          PopupMenuButton<ChatModel>(
            tooltip: 'Chọn model',
            icon: const Icon(Icons.memory),
            onSelected: ref.read(chatPreferencesProvider(_key).notifier).model,
            itemBuilder: (_) => [
              for (final item in {
                ?model?.id: ?model,
                for (final item in state.options.models) item.id: item,
              }.values)
                PopupMenuItem(
                  value: item,
                  child: Text('${item.id == model?.id ? '✓ ' : ''}${item.id}'),
                ),
            ],
          ),
          PopupMenuButton<String>(
            tooltip: 'Chọn agent',
            icon: const Icon(Icons.smart_toy_outlined),
            onSelected: ref.read(chatPreferencesProvider(_key).notifier).agent,
            itemBuilder: (_) => [
              for (final item in state.options.agents)
                PopupMenuItem(
                  value: item.name,
                  child: Text('${item.name == agent ? '✓ ' : ''}${item.name}'),
                ),
            ],
          ),
          IconButton(
            tooltip: 'Tải lại chat',
            onPressed: state.loading ? null : () => _controller.reload(),
            icon: const Icon(Icons.refresh),
          ),
          PopupMenuButton<String>(
            tooltip: 'Provider server',
            onSelected: (action) {
              final query = <String, String>{
                'serverId': widget.serverId,
                if (action == 'install' || action == 'remove') 'action': action,
              };
              context.push(
                Uri(path: '/providers', queryParameters: query).toString(),
              );
            },
            itemBuilder: (context) => const [
              PopupMenuItem(value: 'install', child: Text('Cài provider…')),
              PopupMenuItem(value: 'remove', child: Text('Gỡ provider…')),
              PopupMenuItem(value: 'profiles', child: Text('Hồ sơ provider')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) => Column(
            children: [
              if (outgoing != null)
                LaneLinkBanner(
                  link: outgoing,
                  outgoing: true,
                  onOpen: () => openLane(outgoing.newId),
                ),
              if (incoming != null)
                LaneLinkBanner(
                  link: incoming,
                  outgoing: false,
                  onOpen: () => openLane(incoming.oldId),
                ),
              if (transferring) const HandoffProgress(),
              if (handoff?.error case final error?)
                Padding(padding: const EdgeInsets.all(8), child: Text(error)),
              if (_needsUpgrade(serverConnection.version))
                _ChatUpgradeBanner(
                  version: serverConnection.version!,
                  busy: serverConnection.operationBusy,
                  onUpdate: _updateOpencode,
                ),
              if (serverConnection.operationError case final error?)
                Padding(padding: const EdgeInsets.all(8), child: Text(error)),
              if (serverConnection.operationLog.isNotEmpty)
                ExpansionTile(
                  title: Text(
                    serverConnection.operationBusy
                        ? 'Log đang chạy'
                        : 'Log thao tác',
                  ),
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: SelectableText(serverConnection.operationLog),
                    ),
                  ],
                ),
              if (serverConnection.status == ConnectionStatus.reconnecting)
                ReconnectingBanner(
                  connection: serverConnection,
                  onRetry: () => ref
                      .read(connectionManagerProvider.notifier)
                      .retryNow(widget.serverId),
                ),
              if (!state.connected)
                const Padding(
                  padding: EdgeInsets.all(6),
                  child: Text('Đang chờ kết nối với server…'),
                ),
              if (state.loading) const LinearProgressIndicator(),
              if (state.error case final error?)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text(error),
                ),
              if (state.sessionError case final error?)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: ErrorBox(message: error),
                ),
              if (state.statusMessage case final message?)
                Padding(padding: const EdgeInsets.all(6), child: Text(message)),
              if (state.todos.isNotEmpty)
                ExpansionTile(
                  title: Text(
                    'Công việc (${state.todos.where((todo) => todo['status'] == 'completed').length}/${state.todos.length})',
                  ),
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: constraints.maxHeight * .22,
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            for (final todo in state.todos)
                              ListTile(
                                dense: true,
                                leading: Icon(
                                  todo['status'] == 'completed'
                                      ? Icons.check_box_outlined
                                      : Icons.check_box_outline_blank,
                                ),
                                title: Text('${todo['content'] ?? ''}'),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: NotificationListener<ScrollMetricsNotification>(
                        onNotification: (notification) {
                          if (_atBottom &&
                              notification.depth == 0 &&
                              notification.metrics.axis == Axis.vertical) {
                            _scheduleBottom();
                          }
                          return false;
                        },
                        child: ListView.builder(
                          key: const ValueKey('chat-messages'),
                          controller: _scroll,
                          itemCount: state.messages.length,
                          itemBuilder: (context, index) {
                            final message = state.messages[index];
                            if (isHandoffMessage(message)) {
                              return HandoffContextCard(
                                key: ValueKey(message.info.id),
                                text: message.text,
                              );
                            }
                            return MessageView(
                              key: ValueKey(message.info.id),
                              message: message,
                              busy: state.busy,
                              onRetry:
                                  state.connected &&
                                      !transferring &&
                                      outgoing == null
                                  ? () async {
                                      final sent = await _controller.retry(
                                        message.info.id,
                                      );
                                      if (!sent && context.mounted) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                              const SnackBar(
                                                content: Text(
                                                  'Gửi lại thất bại. Vui lòng thử lại.',
                                                ),
                                              ),
                                            );
                                      }
                                    }
                                  : null,
                            );
                          },
                        ),
                      ),
                    ),
                    if (state.messages.isEmpty && !state.loading)
                      const Center(child: Text('Nhắn opencode để bắt đầu.')),
                    if (_newMessages)
                      Positioned(
                        bottom: 12,
                        right: 16,
                        child: FilledButton.tonal(
                          key: const ValueKey('new-messages'),
                          onPressed: _bottom,
                          child: const Text('↓ Tin mới'),
                        ),
                      ),
                  ],
                ),
              ),
              if (state.requests.isNotEmpty)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: constraints.maxHeight * .48,
                  ),
                  child: SingleChildScrollView(
                    reverse: true,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final request in state.requests.reversed)
                          switch (request) {
                            PermissionRequest() => PermissionCard(
                              key: ValueKey(request.id),
                              request: request,
                              replying: state.replying[request.id],
                              onReply: (reply) => unawaited(
                                _perform(
                                  () => _controller.replyPermission(
                                    request,
                                    reply,
                                  ),
                                ),
                              ),
                            ),
                            QuestionRequest() => QuestionCard(
                              key: ValueKey(request.id),
                              request: request,
                              replying: state.replying[request.id],
                              onReply: (answers) => unawaited(
                                _perform(
                                  () => _controller.replyQuestion(
                                    request,
                                    answers,
                                  ),
                                ),
                              ),
                              onReject: () => unawaited(
                                _perform(
                                  () => _controller.rejectQuestion(request),
                                ),
                              ),
                            ),
                          },
                      ],
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('chat-input'),
                        controller: _text,
                        enabled: !transferring && outgoing == null,
                        minLines: 1,
                        maxLines: constraints.maxHeight < 400 ? 2 : 6,
                        decoration: const InputDecoration(
                          hintText: 'Nhắn opencode…',
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (value) {
                          ref
                              .read(chatPreferencesProvider(_key).notifier)
                              .draft(value);
                          setState(() {});
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (state.busy && _text.text.trim().isNotEmpty)
                      IconButton(
                        key: const ValueKey('chat-send-busy'),
                        tooltip: 'Gửi tin nhắn',
                        onPressed:
                            state.connected && !transferring && outgoing == null
                            ? _send
                            : null,
                        icon: const Icon(Icons.send),
                      ),
                    if (state.busy)
                      FilledButton.icon(
                        key: const ValueKey('chat-stop'),
                        onPressed: !state.connected || state.stopping
                            ? null
                            : () => unawaited(_perform(_controller.stop)),
                        icon: state.stopping
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.stop),
                        label: const Text('Dừng'),
                      )
                    else
                      FilledButton.icon(
                        key: const ValueKey('chat-send'),
                        onPressed:
                            state.connected &&
                                !transferring &&
                                outgoing == null &&
                                _text.text.trim().isNotEmpty
                            ? _send
                            : null,
                        icon: const Icon(Icons.send),
                        label: const Text('Gửi'),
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

class _ChatUpgradeBanner extends StatelessWidget {
  const _ChatUpgradeBanner({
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
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text('opencode $version cũ, cần ≥ $minSupportedOpencode'),
          ),
          TextButton(
            onPressed: busy ? null : onUpdate,
            child: Text(busy ? 'Đang cập nhật…' : 'Cập nhật'),
          ),
        ],
      ),
    ),
  );
}
