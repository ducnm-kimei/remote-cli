import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/semver.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/shell/session_selection.dart';
import '../servers/server_repository.dart';
import '../lanes/lane_state.dart';
import '../lanes/stale_lane_monitor.dart';
import '../handoff/handoff_controller.dart';
import '../handoff/handoff_policy.dart';
import '../handoff/handoff_repository.dart';
import '../handoff/handoff_transcript.dart';
import '../handoff/handoff_widgets.dart';
import '../progress/progress_state.dart';
import '../progress/progress_widgets.dart';
import 'chat_controller.dart';
import 'chat_controls.dart';
import 'chat_state.dart';
import 'message_view.dart';
import 'model_picker.dart';
import 'request_cards.dart';

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({
    super.key,
    required this.serverId,
    required this.lane,
    this.onBack,
    this.autoFocusInput = false,
  });
  final String serverId;
  final Lane lane;
  final VoidCallback? onBack;
  final bool autoFocusInput;
  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  final _inputFocus = FocusNode(debugLabel: 'chat-input');
  Timer? _clock;
  bool _atBottom = true;
  bool _newMessages = false;
  ChatKey get _key => (serverId: widget.serverId, sessionId: widget.lane.id);
  ChatController get _controller =>
      ref.read(chatControllerProvider(_key).notifier);

  @override
  void initState() {
    super.initState();
    _text.text = ref.read(chatPreferencesProvider(_key)).draft;
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
    _scroll.addListener(_onScroll);
    if (widget.autoFocusInput) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _inputFocus.requestFocus();
        ref.read(autoFocusSessionProvider.notifier).clear((
          serverId: widget.serverId,
          sessionId: widget.lane.id,
        ));
      });
    }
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
    _clock?.cancel();
    _scroll.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final atBottom = _scroll.offset <= 48;
    if (atBottom == _atBottom && (!atBottom || !_newMessages)) return;
    setState(() {
      _atBottom = atBottom;
      if (atBottom) _newMessages = false;
    });
  }

  void _bottom() {
    if (!_scroll.hasClients) return;
    _atBottom = true;
    if (_newMessages) setState(() => _newMessages = false);
    unawaited(
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ),
    );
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
    final priorIds = ref
        .read(chatControllerProvider(_key))
        .messages
        .map((message) => message.info.id)
        .toSet();
    _text.clear();
    final sending = _controller.send(text);
    _atBottom = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bottom();
    });
    final sent = await sending;
    if (!sent && mounted) {
      final retained = ref
          .read(chatControllerProvider(_key))
          .messages
          .any(
            (message) =>
                !priorIds.contains(message.info.id) &&
                message.info.role == 'user' &&
                message.text == text.trim(),
          );
      if (!retained) {
        _text.text = text;
        ref.read(chatPreferencesProvider(_key).notifier).draft(text);
        setState(() {});
      }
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

  Future<void> _chooseModel(ChatState state, ChatModel? model) async {
    final chosen = await showChatModelPicker(
      context: context,
      serverId: widget.serverId,
      models: state.options.models,
      selected: model,
    );
    if (chosen != null && mounted) {
      ref.read(chatPreferencesProvider(_key).notifier).model(chosen);
    }
  }

  void _chooseAgent(ChatState state, String? agent) =>
      showCupertinoModalPopup<void>(
        context: context,
        builder: (context) => CupertinoActionSheet(
          title: const Text('Chọn agent'),
          actions: [
            for (final name in {
              ?agent,
              ...state.options.agents.map((item) => item.name),
            })
              CupertinoActionSheetAction(
                isDefaultAction: name == agent,
                onPressed: () {
                  ref.read(chatPreferencesProvider(_key).notifier).agent(name);
                  Navigator.pop(context);
                },
                child: Text(name),
              ),
          ],
          cancelButton: CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
        ),
      );

  Future<void> _more() async {
    final action = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Thao tác với chat'),
        actions: [
          for (final entry in const [
            ('reload', 'Tải lại chat'),
            ('install', 'Cài provider…'),
            ('remove', 'Gỡ provider…'),
            ('profiles', 'Hồ sơ provider'),
          ])
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, entry.$1),
              child: Text(entry.$2),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'reload') {
      await _controller.reload();
    } else {
      context.push(
        Uri(
          path: '/providers',
          queryParameters: {
            'serverId': widget.serverId,
            if (action == 'install' || action == 'remove') 'action': action,
          },
        ).toString(),
      );
    }
  }

  Future<void> _addText() async {
    final paste = await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Thêm nội dung'),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Dán văn bản'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (paste != true) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || data?.text == null) return;
    final selection = _text.selection;
    final start = selection.isValid ? selection.start : _text.text.length;
    final end = selection.isValid ? selection.end : start;
    final value = _text.text.replaceRange(start, end, data!.text!);
    setState(
      () => _text.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: start + data.text!.length),
      ),
    );
    ref.read(chatPreferencesProvider(_key).notifier).draft(value);
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(chatControllerProvider(_key));
    final timeline = state.timeline;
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
        preferences.model ?? state.lastModel ?? state.options.defaultModel;
    final agent =
        preferences.agent ?? state.lastAgent ?? state.options.defaultAgent;
    final serverName =
        ref
            .watch(serverRepositoryProvider)
            .asData
            ?.value
            .where((server) => server.id == widget.serverId)
            .firstOrNull
            ?.name ??
        widget.serverId;
    final projectName =
        widget.lane.directory
            .split('/')
            .where((part) => part.isNotEmpty)
            .lastOrNull ??
        widget.lane.projectId;
    final unresponsive = staleLaneLabel(widget.lane, DateTime.now().toUtc());
    ref.listen(chatControllerProvider(_key), (before, next) {
      if (before?.revision == next.revision) return;
      if (!_atBottom && !_newMessages) {
        setState(() => _newMessages = true);
      } else if (_atBottom && _newMessages) {
        setState(() => _newMessages = false);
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
      body: CupertinoPageScaffold(
        backgroundColor: IosColors.resolve(
          IosColors.groupedBackground,
          context,
        ),
        navigationBar: CupertinoNavigationBar(
          backgroundColor: IosColors.resolve(IosColors.cell, context),
          automaticallyImplyLeading: false,
          leading: Tooltip(
            message: 'Về danh sách lane',
            child: CupertinoButton(
              padding: EdgeInsets.zero,
              minimumSize: const Size(44, 44),
              onPressed:
                  widget.onBack ?? () => Navigator.of(context).maybePop(),
              child: const Icon(
                Icons.arrow_back_ios_new_rounded,
                semanticLabel: 'Về danh sách lane',
              ),
            ),
          ),
          middle: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                widget.lane.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: IosTypography.navigationTitle,
              ),
              if (unresponsive != null)
                Text(
                  unresponsive,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: CupertinoColors.systemYellow,
                  ),
                ),
              Text(
                '$projectName · $serverName',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: IosColors.resolve(IosColors.secondaryLabel, context),
                ),
              ),
            ],
          ),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            minimumSize: const Size(44, 44),
            onPressed: _more,
            child: const Icon(
              Icons.more_horiz_rounded,
              semanticLabel: 'Thêm thao tác',
            ),
          ),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: IosColors.resolve(IosColors.cell, context),
                  border: Border(
                    bottom: BorderSide(
                      color: IosColors.resolve(IosColors.separator, context),
                      width: .5,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Flexible(
                      flex: 4,
                      child: ChatControl(
                        label: model?.name ?? model?.modelId ?? 'Model',
                        tooltip: 'Chọn model',
                        dropdown: true,
                        onPressed: () => _chooseModel(state, model),
                      ),
                    ),
                    Flexible(
                      flex: 3,
                      child: ChatControl(
                        label: 'Agent: ${agent ?? 'mặc định'}',
                        tooltip: 'Chọn agent',
                        dropdown: true,
                        onPressed: () => _chooseAgent(state, agent),
                      ),
                    ),
                    Flexible(
                      flex: 2,
                      child: ChatContextControl(
                        decision: decision,
                        budget: handoffData?.settings.budget ?? 150000,
                        onTap: () => showCupertinoDialog<void>(
                          context: context,
                          builder: (dialogContext) => CupertinoAlertDialog(
                            title: const Text('Context của lane'),
                            content: Text(
                              '${decision.reason.isEmpty ? 'Theo dõi input + cache đọc/ghi của lượt gần nhất.' : decision.reason}\n'
                              'Tự chuyển sau khi lane rảnh và bạn gửi tin tiếp theo. Không ngắt agent đang chạy.',
                            ),
                            actions: [
                              CupertinoDialogAction(
                                onPressed: () => Navigator.pop(dialogContext),
                                child: const Text('Đóng'),
                              ),
                              CupertinoDialogAction(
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
                    ),
                  ],
                ),
              ),
              ProgressCard(
                progress: state.progress,
                busy: state.busy,
                activity: runningToolActivity(state.messages),
              ),
              Expanded(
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
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Text(error),
                        ),
                      if (_needsUpgrade(serverConnection.version))
                        _ChatUpgradeBanner(
                          version: serverConnection.version!,
                          busy: serverConnection.operationBusy,
                          onUpdate: _updateOpencode,
                        ),
                      if (serverConnection.operationError case final error?)
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Text(error),
                        ),
                      if (serverConnection.operationLog.isNotEmpty)
                        Material(
                          type: MaterialType.transparency,
                          child: ExpansionTile(
                            title: Text(
                              serverConnection.operationBusy
                                  ? 'Log đang chạy'
                                  : 'Log thao tác',
                            ),
                            children: [
                              Padding(
                                padding: const EdgeInsets.all(12),
                                child: SelectableText(
                                  serverConnection.operationLog,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (serverConnection.status ==
                          ConnectionStatus.reconnecting)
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
                          child: Column(
                            children: [
                              Text(error),
                              TextButton(
                                key: const ValueKey('chat-reload'),
                                onPressed: state.loading
                                    ? null
                                    : _controller.reload,
                                child: const Text('Tải lại'),
                              ),
                            ],
                          ),
                        ),
                      if (state.sessionError case final error?)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: ErrorBox(message: error),
                        ),
                      if (state.statusMessage case final message?)
                        Padding(
                          padding: const EdgeInsets.all(6),
                          child: Text(message),
                        ),
                      Expanded(
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child:
                                  NotificationListener<UserScrollNotification>(
                                    onNotification: (notification) {
                                      if (notification.direction !=
                                          ScrollDirection.idle) {
                                        _onScroll();
                                      }
                                      return false;
                                    },
                                    child: ListView.builder(
                                      key: const ValueKey('chat-messages'),
                                      reverse: true,
                                      keyboardDismissBehavior:
                                          ScrollViewKeyboardDismissBehavior
                                              .onDrag,
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 9,
                                      ),
                                      controller: _scroll,
                                      itemCount:
                                          timeline.length +
                                          (state.hasOlderMessages ||
                                                  state.loadingOlder
                                              ? 1
                                              : 0),
                                      findChildIndexCallback: (key) {
                                        if (key is! ValueKey<String>) {
                                          return null;
                                        }
                                        final timelineIndex = timeline
                                            .indexWhere(
                                              (item) =>
                                                  item is ChatMessage &&
                                                  item.info.id == key.value,
                                            );
                                        return timelineIndex < 0
                                            ? null
                                            : timeline.length -
                                                  timelineIndex -
                                                  1;
                                      },
                                      itemBuilder: (context, index) {
                                        if (index == timeline.length) {
                                          return SizedBox(
                                            key: const ValueKey('chat-older'),
                                            height: 48,
                                            child: TextButton(
                                              onPressed:
                                                  state.loadingOlder ||
                                                      !state.connected
                                                  ? null
                                                  : _controller.loadOlder,
                                              child: Text(
                                                state.loadingOlder
                                                    ? 'Đang tải tin cũ…'
                                                    : 'Tải tin nhắn cũ hơn',
                                              ),
                                            ),
                                          );
                                        }
                                        final item =
                                            timeline[timeline.length -
                                                index -
                                                1];
                                        if (item is ProgressEntry) {
                                          return ProgressSystemLine(
                                            entry: item,
                                          );
                                        }
                                        final message = item as ChatMessage;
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
                                                  final sent = await _controller
                                                      .retry(message.info.id);
                                                  if (!sent &&
                                                      context.mounted) {
                                                    ScaffoldMessenger.of(
                                                      context,
                                                    ).showSnackBar(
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
                            if (timeline.isEmpty &&
                                !state.loading &&
                                !state.thinking)
                              const Center(
                                child: Text('Nhắn opencode để bắt đầu.'),
                              ),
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
                      if (state.thinking)
                        Semantics(
                          key: const ValueKey('chat-thinking'),
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                'Đang suy nghĩ…',
                                style: TextStyle(
                                  fontSize: 14,
                                  color: IosColors.resolve(
                                    IosColors.secondaryLabel,
                                    context,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (state.requests.isNotEmpty)
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: constraints.maxHeight * .66,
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
                                          () => _controller.rejectQuestion(
                                            request,
                                          ),
                                        ),
                                      ),
                                    ),
                                  },
                              ],
                            ),
                          ),
                        ),
                      Container(
                        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                        decoration: BoxDecoration(
                          color: IosColors.resolve(IosColors.cell, context),
                          border: Border(
                            top: BorderSide(
                              color: IosColors.resolve(
                                IosColors.separator,
                                context,
                              ),
                              width: .5,
                            ),
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            ChatComposerButton(
                              label: 'Thêm nội dung',
                              icon: Icons.add_rounded,
                              onPressed: transferring || outgoing != null
                                  ? null
                                  : _addText,
                            ),
                            Expanded(
                              child: TextField(
                                key: const ValueKey('chat-input'),
                                focusNode: _inputFocus,
                                controller: _text,
                                enabled: !transferring && outgoing == null,
                                minLines: 1,
                                maxLines: constraints.maxHeight < 400 ? 2 : 6,
                                style: const TextStyle(fontSize: 16),
                                decoration: InputDecoration(
                                  hintText: 'Nhắn opencode…',
                                  hintStyle: TextStyle(
                                    color: IosColors.resolve(
                                      IosColors.secondaryLabel,
                                      context,
                                    ),
                                  ),
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 11,
                                  ),
                                  filled: true,
                                  fillColor: IosColors.resolve(
                                    IosColors.cell,
                                    context,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(22),
                                    borderSide: BorderSide(
                                      color: IosColors.resolve(
                                        IosColors.separator,
                                        context,
                                      ),
                                    ),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(22),
                                    borderSide: BorderSide(
                                      color: IosColors.resolve(
                                        IosColors.separator,
                                        context,
                                      ),
                                    ),
                                  ),
                                ),
                                onChanged: (value) {
                                  ref
                                      .read(
                                        chatPreferencesProvider(_key).notifier,
                                      )
                                      .draft(value);
                                  setState(() {});
                                },
                              ),
                            ),
                            const SizedBox(width: 4),
                            if (state.busy && _text.text.trim().isNotEmpty)
                              ChatComposerButton(
                                key: const ValueKey('chat-send-busy'),
                                label: 'Gửi tin nhắn',
                                primary: true,
                                onPressed:
                                    state.connected &&
                                        !transferring &&
                                        outgoing == null
                                    ? _send
                                    : null,
                                icon: Icons.arrow_upward_rounded,
                              ),
                            if (state.busy)
                              ChatComposerButton(
                                key: const ValueKey('chat-stop'),
                                onPressed: !state.connected || state.stopping
                                    ? null
                                    : () =>
                                          unawaited(_perform(_controller.stop)),
                                busy: state.stopping,
                                icon: Icons.stop_rounded,
                                label: 'Dừng agent',
                              )
                            else
                              ChatComposerButton(
                                key: const ValueKey('chat-send'),
                                onPressed:
                                    state.connected &&
                                        !transferring &&
                                        outgoing == null &&
                                        _text.text.trim().isNotEmpty
                                    ? _send
                                    : null,
                                primary: true,
                                icon: Icons.arrow_upward_rounded,
                                label: 'Gửi tin nhắn',
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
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
