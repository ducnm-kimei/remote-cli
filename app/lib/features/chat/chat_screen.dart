import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart' show XFile;

import '../../core/connection/connection_manager.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/agents/cli_login.dart';
import '../../core/bridge/bridge_session_client.dart'
    show BridgeSessionClient, maxClaudeImageBytes, terminalBusyMessage;
import '../../core/bridge/models.dart'
    show
        RcBridgeException,
        TerminalQueueItem,
        TerminalQueueItemState,
        TerminalQueueMode;
import '../../core/outbox/outbox_controller.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/opencode_client.dart' show ContextCompactionOutcome;
import '../../core/storage/chat_image_store.dart';
import '../../core/opencode/semver.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/shell/session_selection.dart';
import '../servers/server_repository.dart';
import '../servers/cli_login_steps.dart';
import '../lanes/lane_state.dart';
import '../lanes/bridge_keychain_warning.dart';
import '../lanes/lanes_controller.dart';
import '../lanes/backend_lanes.dart';
import '../lanes/session_actions.dart';
import '../lanes/session_cleanup.dart';
import '../lanes/stale_lane_monitor.dart';
import '../lanes/session_polling.dart';
import '../handoff/handoff_controller.dart';
import '../handoff/handoff_policy.dart';
import '../handoff/handoff_repository.dart';
import '../handoff/handoff_transcript.dart';
import '../handoff/handoff_widgets.dart';
import '../handoff/account_handoff_widgets.dart';
import '../handoff/account_handoff_controller.dart';
import '../progress/progress_widgets.dart';
import 'bg_attach_control.dart';
import 'worker_task_card.dart';
import 'chat_commands.dart';
import 'chat_controller.dart';
import 'chat_image_picker.dart';
import 'agent_timeline.dart';
import 'chat_controls.dart';
import 'chat_state.dart';
import 'message_time.dart';
import 'message_view.dart';
import 'model_picker.dart';
import 'request_cards.dart';
import 'session_automation.dart';
import 'session_automation_controls.dart';
import 'permission_automation_policy.dart';
import 'session_view_heartbeat.dart';
import 'terminal_queue_controller.dart';
import 'terminal_queue_panel.dart';

class _AutoApprovalProgress extends ConsumerWidget {
  const _AutoApprovalProgress({required this.chatKey});
  final ChatKey chatKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(autoApprovalProgressProvider(chatKey));
    final running = ref.watch(
      chatControllerProvider(chatKey).select((chat) => chat.thinking),
    );
    if (!running) return const SizedBox.shrink();
    // Reserve one line for the whole run so the first approval and subsequent
    // counts cannot resize the transcript's viewport or move its scroll anchor.
    return SizedBox(
      key: const ValueKey('chat-auto-approval-slot'),
      height: 22,
      child: count == 0
          ? null
          : Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Đã tự duyệt $count yêu cầu',
                  key: const ValueKey('chat-auto-approval-indicator'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: IosColors.resolve(IosColors.secondaryLabel, context),
                  ),
                ),
              ),
            ),
    );
  }
}

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({
    super.key,
    required this.serverId,
    required this.lane,
    this.onBack,
    this.autoFocusInput = false,
    this.now,
    this.timeZoneOffset,
  });
  final String serverId;
  final Lane lane;
  final VoidCallback? onBack;
  final bool autoFocusInput;

  /// Fixed clock and timezone for deterministic tests and goldens. Production
  /// leaves both null so labels follow the device clock.
  final DateTime? now;
  final Duration? timeZoneOffset;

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
  bool _pickingImage = false;
  bool _sendNow = false;
  final _requestKeys = <String, GlobalKey>{};
  List<ChatMessage>? _timestampMessages;
  int? _timestampToken;
  Duration? _timestampOffset;
  ChatTimestampIndex? _timestampIndex;
  ChatKey get _key => (serverId: widget.serverId, sessionId: widget.lane.id);
  TerminalQueueKey get _queueKey =>
      (serverId: widget.serverId, sessionId: widget.lane.id);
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

  Future<void> _compactNow() async {
    try {
      final outcome = await _controller.compact();
      if (outcome == ContextCompactionOutcome.queued) {
        _showComposerMessage('Đã xếp lệnh nén, terminal sẽ chạy khi rảnh.');
      }
    } catch (error) {
      _showCompactError(error);
    }
  }

  void _showCompactError(Object error) {
    // Bridge errors are already user-facing Vietnamese; the handoff suggestion
    // only fits native CLI context-limit failures.
    final detail = error is RcBridgeException
        ? error.message
        : error is StateError
        ? error.message
        : '$error';
    _showComposerMessage(
      error is RcBridgeException
          ? detail
          : 'Không nén được context: $detail '
                'Hãy dùng “Đóng phiên” nếu CLI từ chối vì context đã quá đầy.',
    );
  }

  void _showComposerMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _clearComposer() {
    _text.clear();
    ref.read(chatPreferencesProvider(_key).notifier).draft('');
    if (mounted) setState(() {});
  }

  Future<void> _runChatCommand(ParsedChatCommand command) async {
    final capabilities = capabilitiesFor(
      ref.read(laneClientProvider(widget.serverId)),
      widget.lane.id,
    );
    switch (command.command) {
      case ChatCommand.compact:
        if (!capabilities.compact) {
          _showComposerMessage(
            capabilities.compactReason ?? 'CLI chưa hỗ trợ nén context.',
          );
          return;
        }
        final ContextCompactionOutcome outcome;
        try {
          outcome = await _controller.compact();
        } catch (error) {
          _showCompactError(error);
          return;
        }
        if (!mounted) return;
        _clearComposer();
        _showComposerMessage(
          outcome == ContextCompactionOutcome.queued
              ? 'Đã xếp lệnh nén, terminal sẽ chạy khi rảnh.'
              : 'Đã nén context phiên hiện tại.',
        );
        return;
      case ChatCommand.clear:
        await _startFreshSession(capabilities);
        return;
    }
  }

  Future<void> _startFreshSession(BackendCapabilities capabilities) async {
    if (!capabilities.sessions) {
      _showComposerMessage(
        'CLI này chưa hỗ trợ tạo phiên mới nên không dùng được /clear.',
      );
      return;
    }
    final state = ref.read(chatControllerProvider(_key));
    if (state.busy ||
        state.requests.isNotEmpty ||
        state.compacting ||
        !state.canReply) {
      _showComposerMessage(
        'Phiên đang bận; hãy chờ trước khi tạo phiên mới bằng /clear.',
      );
      return;
    }
    final preferences = ref.read(chatPreferencesProvider(_key));
    final model =
        preferences.model ?? state.lastModel ?? state.options.defaultModel;
    final agent =
        preferences.agent ?? state.lastAgent ?? state.options.defaultAgent;
    await ref.read(sessionAutomationProvider(_key).notifier).restored;
    if (!mounted) return;
    final policy = ref.read(sessionAutomationProvider(_key)).policy;
    final lane = widget.lane;
    try {
      final session = await ref
          .read(lanesControllerProvider(widget.serverId).notifier)
          .createLane(
            lane.directory,
            backend: lane.backend,
            account: lane.accountId,
          );
      if (!mounted) return;
      final key = (serverId: widget.serverId, sessionId: session.id);
      final next = ref.read(chatPreferencesProvider(key).notifier);
      if (model != null) next.model(model);
      if (agent != null) next.agent(agent);
      final automation = ref.read(sessionAutomationProvider(key).notifier);
      await automation.restored;
      await automation.setAutoAccess(policy.autoAccess);
      await automation.setAutoMerge(policy.autoMerge);
      if (!mounted) return;
      _clearComposer();
      openSession(context, ref, key, focusInput: true);
    } catch (error) {
      final detail = error is StateError ? error.message : '$error';
      _showComposerMessage('Không tạo được phiên mới: $detail');
    }
  }

  bool get _queueMode {
    final state = ref.read(chatControllerProvider(_key));
    final capabilities = capabilitiesFor(
      ref.read(laneClientProvider(widget.serverId)),
      widget.lane.id,
    );
    final queue = ref.read(terminalQueueControllerProvider(_queueKey));
    return terminalQueueActive(
      capability: capabilities.terminalQueue,
      liveOnTerminal: state.liveOnTerminal,
      injectable: queue.injectable,
    );
  }

  Future<void> _send() async {
    final text = _text.text;
    final attachments = ref.read(chatPreferencesProvider(_key)).attachments;
    final state = ref.read(chatControllerProvider(_key));
    final command = parseChatCommand(
      text,
      hasAttachments: attachments.isNotEmpty,
    );
    if (command != null) {
      await _runChatCommand(command);
      return;
    }
    if (_queueMode) {
      if (attachments.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Hàng đợi terminal chỉ nhận tin nhắn văn bản.'),
          ),
        );
        return;
      }
      if (text.trim().isEmpty) return;
      final mode = _sendNow ? TerminalQueueMode.now : TerminalQueueMode.idle;
      if (!mounted) return;
      _text.clear();
      ref.read(chatPreferencesProvider(_key).notifier).draft('');
      final sent = await ref
          .read(terminalQueueControllerProvider(_queueKey).notifier)
          .enqueue(text, mode: mode);
      if (!mounted) return;
      if (!sent) {
        _text.text = text;
        ref.read(chatPreferencesProvider(_key).notifier).draft(text);
        setState(() {});
        final error = ref
            .read(terminalQueueControllerProvider(_queueKey))
            .error;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error ?? 'Không đưa được tin vào hàng đợi terminal.'),
          ),
        );
      } else {
        _atBottom = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _bottom();
        });
      }
      return;
    }
    if (state.terminalBusy) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text(terminalBusyMessage)));
      return;
    }
    if (text.trim().isEmpty && attachments.isEmpty) return;
    final priorIds = ref
        .read(chatControllerProvider(_key))
        .messages
        .map((message) => message.info.id)
        .toSet();
    _text.clear();
    final sending = _controller.send(text, attachments: attachments);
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
                (message.text == text.trim() ||
                    message.text == promptWithAutoMerge(text, enabled: true)),
          );
      if (!retained || ref.read(chatPreferencesProvider(_key)).draft == text) {
        _text.text = text;
        ref.read(chatPreferencesProvider(_key).notifier).draft(text);
        setState(() {});
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ref.read(chatControllerProvider(_key)).error == terminalBusyMessage
                ? terminalBusyMessage
                : 'Không gửi được tin nhắn. Bấm Gửi lại dưới tin để thử lại.',
          ),
        ),
      );
    }
  }

  Future<void> _cancelQueueItem(TerminalQueueItem item) async {
    if (item.state == TerminalQueueItemState.unknown &&
        !await confirmCancelUncertainQueueItem(context)) {
      return;
    }
    if (!mounted) return;
    final ok = await ref
        .read(terminalQueueControllerProvider(_queueKey).notifier)
        .cancel(item.id);
    if (!ok && mounted) {
      final error = ref.read(terminalQueueControllerProvider(_queueKey)).error;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error ?? 'Không huỷ được tin đang chờ.')),
      );
    }
  }

  Future<void> _pickImages() async {
    final source = await showCupertinoModalPopup<_ImagePickSource>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Đính kèm ảnh'),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, _ImagePickSource.gallery),
            child: const Text('Chọn từ thư viện ảnh'),
          ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, _ImagePickSource.camera),
            child: const Text('Chụp ảnh'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (source == null || !mounted) return;
    setState(() => _pickingImage = true);
    try {
      final picker = ref.read(chatImagePickerProvider);
      final picked = source == _ImagePickSource.gallery
          ? await picker.pickGallery()
          : await _cameraImage(picker);
      if (!mounted || picked.isEmpty) return;
      final existing = ref.read(chatPreferencesProvider(_key)).attachments;
      if (existing.length + picked.length > maxChatImageCount) {
        _showImageError('Có thể gửi tối đa $maxChatImageCount ảnh mỗi tin.');
        return;
      }
      final additions =
          <({XFile file, String filename, String mime, int size})>[];
      for (final image in picked) {
        final size = await image.length();
        final filename = imageFileName(image);
        final mime = imageMimeType(filename);
        if (mime == null) {
          _showImageError(
            'Định dạng ảnh chưa hỗ trợ. Hãy chọn JPEG, PNG, WebP hoặc GIF.',
          );
          return;
        }
        final claude = widget.lane.backend == AgentBackendId.claude;
        if (size <= 0 ||
            size > (claude ? maxClaudeImageBytes : maxChatImageBytes)) {
          _showImageError(
            claude
                ? 'Claude Code chỉ nhận ảnh tối đa 5 MB mỗi ảnh.'
                : 'Mỗi ảnh phải có dung lượng tối đa 20 MB.',
          );
          return;
        }
        additions.add((
          file: image,
          filename: filename,
          mime: mime,
          size: size,
        ));
      }
      final total = [
        ...existing.map((image) => image.sizeBytes),
        ...additions.map((image) => image.size),
      ].fold<int>(0, (sum, size) => sum + size);
      if (total > maxChatImageTotalBytes) {
        _showImageError('Tổng dung lượng ảnh trong một tin tối đa 30 MB.');
        return;
      }
      final store = ref.read(chatImageStoreProvider);
      final durable = <ChatImageAttachment>[];
      try {
        for (final image in additions) {
          durable.add(
            ChatImageAttachment(
              localPath: await store.persist(
                await image.file.readAsBytes(),
                filename: image.filename,
              ),
              filename: image.filename,
              mimeType: image.mime,
              sizeBytes: image.size,
            ),
          );
        }
      } catch (_) {
        for (final image in durable) {
          await store.delete(image.localPath);
        }
        rethrow;
      }
      ref.read(chatPreferencesProvider(_key).notifier).attachments([
        ...existing,
        ...durable,
      ]);
      setState(() {});
    } catch (_) {
      if (mounted) _showImageError('Không mở được ảnh. Hãy thử lại.');
    } finally {
      if (mounted) setState(() => _pickingImage = false);
    }
  }

  void _showImageError(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<List<XFile>> _cameraImage(ChatImagePicker picker) async {
    final image = await picker.pickCamera();
    return image == null ? const [] : [image];
  }

  void _removeImage(ChatImageAttachment attachment) {
    final preferences = ref.read(chatPreferencesProvider(_key));
    ref.read(chatPreferencesProvider(_key).notifier).attachments([
      for (final image in preferences.attachments)
        if (!identical(image, attachment)) image,
    ]);
    unawaited(
      ref
          .read(chatImageStoreProvider)
          .delete(attachment.localPath)
          .catchError((Object _) {}),
    );
    setState(() {});
  }

  bool _needsUpgrade(String? version) {
    if (version == null) return false;
    try {
      return compareSemver(version, minSupportedOpencode) < 0;
    } on FormatException {
      return false;
    }
  }

  Future<void> _editFailed(String id) async {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    await _perform(() => _controller.editFailed(id));
    if (mounted) _inputFocus.requestFocus();
  }

  Future<void> _login() async {
    final flow = ref
        .read(cliAuthProvider(widget.serverId).notifier)
        .flowFor(widget.lane.backend);
    if (flow == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Hãy kết nối lại SSH để đăng nhập CLI.')),
      );
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          16,
          16,
          16,
          MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CliLoginCard(
              flow: flow,
              openBrowser: ref.read(cliBrowserOpenerProvider),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Quay lại chat'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _retryAfterLogin() async {
    final failed = ref
        .read(outboxControllerProvider(widget.serverId))
        .items
        .where(
          (item) =>
              item.sessionId == widget.lane.id &&
              item.status == OutboxStatus.failed,
        )
        .toList();
    for (final item in failed) {
      if (!await _controller.retry(item.messageId)) break;
    }
  }

  Future<void> _discardFailed(String id) async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Xoá tin nhắn chưa gửi?'),
        content: const Text('Nội dung tin nhắn này sẽ bị xoá khỏi hàng đợi.'),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xoá'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _perform(() => _controller.discardFailed(id));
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
      sessionId: widget.lane.id,
      selected: model,
    );
    if (chosen != null && mounted) {
      await _perform(() => _controller.selectModel(chosen));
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
                  unawaited(_perform(() => _controller.selectAgent(name)));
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
    final lane =
        ref
            .read(allBackendLanesProvider(widget.serverId))
            .lanes[widget.lane.key] ??
        widget.lane;
    final capabilities = capabilitiesFor(
      ref.read(laneClientProvider(widget.serverId)),
      lane.id,
    );
    final canForceClose =
        capabilities.forceArchive &&
        (lane.isRunning || lane.isWaiting || lane.status == LaneStatus.error);
    final action = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Thao tác với chat'),
        actions: [
          SessionAutomationControls(chatKey: _key),
          if (canForceClose)
            CupertinoActionSheetAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, 'force-close'),
              child: const Text('Đóng phiên'),
            ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, 'account-handoff'),
            child: const Text('Chuyển tài khoản/CLI…'),
          ),
          for (final entry in const [
            ('reload', 'Tải lại chat'),
            ('install', 'Cài provider…'),
            ('remove', 'Gỡ provider…'),
            ('profiles', 'Hồ sơ provider'),
          ].where((entry) => entry.$1 == 'reload' || _supportsProviderLogin))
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
    } else if (action == 'force-close') {
      if (!await confirmForceArchive(context) || !mounted) return;
      await _forceClose(lane);
    } else if (action == 'account-handoff') {
      await showAccountHandoff(context, _key);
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

  Future<void> _forceClose(Lane lane) async {
    try {
      final warning = await ref
          .read(sessionCleanupProvider)
          .forceArchive(_key, lane);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            warning == null ? 'Đã đóng phiên. Lịch sử vẫn được giữ.' : 'Đã lưu trữ phiên nhưng chưa xác định được tiến trình để dừng. Hãy kiểm tra terminal.',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            error is StateError
                ? error.message
                : 'Không đóng được phiên. Hãy thử lại.',
          ),
        ),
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

  bool get _supportsProviderLogin =>
      widget.lane.backend == AgentBackendId.opencode &&
      (ref.read(laneClientProvider(widget.serverId))?.supportsProviderLogin ??
          false);

  Widget _backgroundWorkRow(int count) => Padding(
    key: const ValueKey('background-work'),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 8),
        Text(
          count > 1 ? 'Đang xử lý nền… ($count)' : 'Đang xử lý nền…',
          style: TextStyle(
            fontSize: 12,
            fontStyle: FontStyle.italic,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );

  // The worker is not in the session list; open its chat from the card with
  // the opener's workspace (a worker always shares it).
  void _openWorker(WorkerTask task) {
    final backend = task.backend ?? widget.lane.backend;
    final lane = Lane(
      id: task.sessionId!,
      title: task.title,
      directory: widget.lane.directory,
      projectId: widget.lane.projectId,
      projectRoot: widget.lane.projectRoot,
      updatedAt: DateTime.now(),
      backend: backend,
      accountId: backend == widget.lane.backend ? widget.lane.accountId : null,
    );
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (context) => ChatScreen(
          serverId: widget.serverId,
          lane: lane,
          onBack: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  int _timestampMinute(DateTime now) {
    final local = widget.timeZoneOffset == null
        ? now.toLocal()
        : now.toUtc().add(widget.timeZoneOffset!);
    return (((local.year * 13 + local.month) * 32 + local.day) * 24 +
                local.hour) *
            60 +
        local.minute;
  }

  /// Reuses the timestamp projection until the message list or the minute
  /// changes, so unrelated rebuilds do not rescan the transcript.
  ChatTimestampIndex _timestampsFor(ChatState state) {
    final now = widget.now ?? DateTime.now();
    final token = _timestampMinute(now);
    final cached = _timestampIndex;
    if (cached != null &&
        identical(_timestampMessages, state.messages) &&
        _timestampToken == token &&
        _timestampOffset == widget.timeZoneOffset) {
      return cached;
    }
    _timestampMessages = state.messages;
    _timestampToken = token;
    _timestampOffset = widget.timeZoneOffset;
    return _timestampIndex = ChatTimestampIndex.fromMessages(
      state.messages,
      now: now,
      timeZoneOffset: widget.timeZoneOffset,
    );
  }

  Widget _timelineItem(
    AgentTimelineItem item,
    ChatState state,
    bool canRetry,
    AgentTimeline transcript,
    ChatTimestampIndex timestamps,
  ) => switch (item) {
    UserTimelineItem(:final message)
        when WorkerTask.fromMessage(message) != null =>
      WorkerTaskCard(
        key: ValueKey(message.info.id),
        task: WorkerTask.fromMessage(message)!,
        timeLabel: timestamps.labelFor(message.info.id),
        onOpen: () => openWorkerTask(
          context,
          WorkerTask.fromMessage(message)!,
          _openWorker,
        ),
      ),
    UserTimelineItem(:final message) =>
      widget.lane.backend == AgentBackendId.codex &&
              message.info.role == 'system'
          ? Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(message.text, style: IosTypography.caption),
            )
          : isHandoffMessage(message)
          ? HandoffContextCard(text: message.text)
          : MessageView(
              message: message,
              busy: state.active,
              streaming:
                  state.active && identical(item, transcript.items.lastOrNull),
              showTime: timestamps.shows(message.info.id),
              now: widget.now,
              timeZoneOffset: widget.timeZoneOffset,
              onEdit: () => unawaited(_editFailed(message.info.id)),
              onDiscard: () => unawaited(_discardFailed(message.info.id)),
              onRetry: canRetry
                  ? () async {
                      final sent = await _controller.retry(message.info.id);
                      if (!sent && mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Gửi lại thất bại. Vui lòng thử lại.',
                            ),
                          ),
                        );
                      }
                    }
                  : null,
            ),
    SpeechBlock() => SpeechBlockView(block: item),
    ActivityBlock() => ActivityBlockView(
      key: PageStorageKey(item.id),
      block: item,
      timeLabel: timestamps.visibleLabel(item.parts.last.messageId),
      active:
          state.thinking &&
          transcript.activeBlockIndex == transcript.indices[item.id],
    ),
    ErrorTimelineItem() => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: ErrorBox(message: item.error),
    ),
    SystemTimelineItem() => ProgressSystemLine(entry: item.entry),
    TurnFooter() => TurnFooterView(
      footer: item,
      busy: state.active && identical(item, transcript.items.lastOrNull),
      thinking:
          state.thinking &&
          identical(item, transcript.items.lastOrNull) &&
          transcript.activeBlockIndex == null,
      timeLabel: timestamps.visibleLabel(item.messages.last.id),
    ),
    RequestTimelineItem(:final request) => RequestTimelineView(
      key: _requestKeys.putIfAbsent(request.id, GlobalKey.new),
      child: switch (request) {
        PermissionRequest() => PermissionCard(
          key: ValueKey(request.id),
          request: request,
          replying: state.replying[request.id],
          enabled: state.canReply,
          disabledReason: state.connected
              ? 'Đang đồng bộ yêu cầu quyền với server…'
              : 'Mất kết nối — không thể duyệt. Đang kết nối lại…',
          onReply: (reply) => unawaited(
            _perform(() => _controller.replyPermission(request, reply)),
          ),
        ),
        QuestionRequest() => QuestionCard(
          key: ValueKey(request.id),
          request: request,
          replying: state.replying[request.id],
          onReply: (answers) => unawaited(
            _perform(() => _controller.replyQuestion(request, answers)),
          ),
          onReject: () =>
              unawaited(_perform(() => _controller.rejectQuestion(request))),
        ),
      },
    ),
  };

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(chatControllerProvider(_key));
    final accountLimited =
        widget.lane.backend != AgentBackendId.opencode &&
        ref.watch(accountHandoffProvider(_key)).limited;
    final automationError = ref.watch(
      sessionAutomationProvider(_key).select((automation) => automation.error),
    );
    final permissionNotices = [?state.requestNotice, ?automationError];
    final login = state.authRequired
        ? ref.watch(cliAuthProvider(widget.serverId))[widget.lane.backend]
        : null;
    final laneClient = ref.watch(laneClientProvider(widget.serverId));
    final capabilities = capabilitiesFor(laneClient, widget.lane.id);
    final selectedClient = sessionClient(laneClient, widget.lane.id);
    final bgClient = selectedClient is BridgeSessionClient
        ? selectedClient
        : null;
    final queueState = ref.watch(terminalQueueControllerProvider(_queueKey));
    final backend = widget.lane.backend;
    final canAttach =
        capabilities.bgAttach &&
        (backend == AgentBackendId.opencode
            ? selectedClient != null
            : bgClient != null &&
                  (backend != AgentBackendId.claude ||
                      shouldOfferBgAttach(
                        supported: true,
                        liveKind: state.liveKind,
                        terminalSynced: queueState.synced,
                        injectable: queueState.injectable,
                      )));
    final queueItems = queueState.items;
    final queueMode = terminalQueueActive(
      capability: capabilities.terminalQueue,
      liveOnTerminal: state.liveOnTerminal,
      injectable: queueState.injectable,
    );
    final permissions = state.requests.whereType<PermissionRequest>().toList();
    // Excluding permissions before grouping also keeps activity blocks stable
    // when a request is anchored between two tool calls.
    final transcript = permissions.isEmpty
        ? state.agentTimeline
        : AgentTimeline.build(
            state.messages,
            requests: state.requests.whereType<QuestionRequest>().toList(),
            progressEntries: state.progressEntries,
            requestAnchors: state.requestAnchors,
            progressAnchors: state.progressAnchors,
          );
    final timeline = transcript.items;
    final timestamps = _timestampsFor(state);
    final pendingIndicator =
        state.thinking && timeline.lastOrNull is! TurnFooter ? 1 : 0;
    final backgroundIndicator = widget.lane.backgroundWork.active ? 1 : 0;
    final preferences = ref.watch(chatPreferencesProvider(_key));
    ref.listen(chatPreferencesProvider(_key), (before, next) {
      if (before?.draft == next.draft || _text.text == next.draft) return;
      _text.value = TextEditingValue(
        text: next.draft,
        selection: TextSelection.collapsed(offset: next.draft.length),
      );
      setState(() {});
    });
    final handoff = ref.watch(
      handoffControllerProvider(widget.serverId),
    )[widget.lane.id];
    final handoffData = ref.watch(handoffRepositoryProvider).asData?.value;
    final outgoing = handoffData?.outgoing(
      widget.serverId,
      widget.lane.id,
      includePending: true,
    );
    final incoming = handoffData?.incoming(widget.serverId, widget.lane.id);
    final transferring =
        (handoff?.transferring ?? false) || incoming?.accepted == false;
    final decision =
        (widget.lane.backend == AgentBackendId.opencode
            ? handoff?.decision
            : null) ??
        const HandoffPolicy().evaluate(
          contextTokens: lastUsage(state.messages)?.contextTokens ?? 0,
          turns: 0,
          busy: state.busy,
          settings: handoffData?.settings ?? const HandoffSettings(),
        );
    final serverConnection = ref.watch(
      connectionManagerProvider.select(
        (connections) =>
            connections[widget.serverId] ?? const ServerConnection(),
      ),
    );
    final model =
        preferences.model ??
        state.lastModel ??
        state.sessionChatModel ??
        state.options.defaultModel;
    final catalogModel = state.options.models
        .where((option) => option.id == model?.id)
        .firstOrNull;
    final modelImageInput =
        widget.lane.backend != AgentBackendId.codex ||
        catalogModel?.imageInput == true;
    final canAttachImage =
        capabilities.imageInput && modelImageInput && !queueMode;
    final imageInputReason = queueMode
        ? 'Hàng đợi terminal chỉ nhận văn bản.'
        : capabilities.imageInput && !modelImageInput
        ? 'Model Codex đã chọn không hỗ trợ nhận ảnh.'
        : capabilities.imageInputReason ?? 'Backend này chưa hỗ trợ nhận ảnh';
    final agent =
        preferences.agent ?? state.lastAgent ?? state.options.defaultAgent;
    final contextActionBlocked =
        state.busy ||
        state.compacting ||
        !state.canReply ||
        state.requests.isNotEmpty ||
        state.resumeBlocked ||
        state.liveOnTerminal ||
        state.liveKind != null ||
        transferring ||
        outgoing != null;
    // Compaction only needs an idle session with no pending prompt. A session
    // held by a terminal or waiting for recovery can still try; the CLI/bridge
    // rejects it with a concrete reason when it cannot compact.
    final compactBlocked =
        state.busy ||
        state.compacting ||
        !state.canReply ||
        state.requests.isNotEmpty ||
        transferring ||
        outgoing != null;
    void handoffNow() {
      if (widget.lane.backend != AgentBackendId.opencode) {
        unawaited(showAccountHandoff(context, _key));
        return;
      }
      unawaited(
        _perform(() async {
          await ref
              .read(handoffControllerProvider(widget.serverId).notifier)
              .transfer(
                widget.lane.id,
                model: model,
                agent: agent,
                manual: true,
              );
        }),
      );
    }

    void compactNow() => unawaited(_compactNow());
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
    final unresponsive = staleLaneLabel(
      widget.lane,
      ref.read(staleLaneClockProvider)(),
    );
    ref.listen(chatControllerProvider(_key), (before, next) {
      if (before?.revision == next.revision) return;
      final messagesChanged =
          before == null ||
          before.messages.length != next.messages.length ||
          next.messages.indexed.any(
            (entry) => !identical(entry.$2, before.messages[entry.$1]),
          );
      final progressChanged =
          before == null ||
          before.progressEntries.length != next.progressEntries.length ||
          next.progressEntries.indexed.any(
            (entry) => !identical(entry.$2, before.progressEntries[entry.$1]),
          );
      final oldQuestions =
          before?.requests.whereType<QuestionRequest>().toList() ?? [];
      final questions = next.requests.whereType<QuestionRequest>().toList();
      final questionsChanged =
          oldQuestions.length != questions.length ||
          questions.indexed.any(
            (entry) => oldQuestions[entry.$1].id != entry.$2.id,
          );
      if (!messagesChanged && !progressChanged && !questionsChanged) return;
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
              '${current!.reason} ${widget.lane.backend == AgentBackendId.opencode ? 'Sẽ tóm tắt khi gửi tin tiếp theo.' : 'Chọn chuyển tài khoản/CLI để bàn giao.'}',
            ),
          ),
        );
      }
    });
    final page = Scaffold(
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
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CliLogo(widget.lane.backend, size: 18),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      widget.lane.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: IosTypography.navigationTitle,
                    ),
                  ),
                ],
              ),
              Text(
                unresponsive ?? '$projectName · $serverName',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: IosColors.resolve(
                    unresponsive == null
                        ? IosColors.secondaryLabel
                        : IosColors.warningLabel,
                    context,
                  ),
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
              if (state.liveOnTerminal &&
                  !accountLimited &&
                  !(widget.lane.backend == AgentBackendId.claude &&
                      !state.externalReadOnly &&
                      !queueMode &&
                      state.terminalBusy))
                Padding(
                  key: const ValueKey('terminal-live-banner'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Text(
                    state.externalReadOnly
                        ? 'Phiên Codex đang mở ở terminal — chỉ xem. Hãy đóng phiên terminal để tiếp tục.'
                        : widget.lane.backend != AgentBackendId.claude
                        ? 'Phiên đang mở ở terminal.'
                        : queueMode
                        ? 'Phiên mở qua rcc — tin nhắn vào hàng đợi terminal, gửi khi rảnh hoặc chọn gửi ngay.'
                        : 'Phiên đang mở ở terminal. Gửi tin sẽ tiếp quản phiên; terminal cũ có thể lệch trạng thái.',
                  ),
                ),
              if (state.liveKind == 'headless' && !accountLimited)
                const Padding(
                  key: ValueKey('workflow-live-banner'),
                  padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Text('Phiên đang do workflow điều khiển — chỉ xem'),
                ),
              if (state.waitingFor != null && !accountLimited)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Text('Chờ bạn: ${state.waitingFor}'),
                ),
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
                  children: [
                    Expanded(
                      child: Row(
                        mainAxisAlignment: canAttach
                            ? MainAxisAlignment.start
                            : MainAxisAlignment.center,
                        children: [
                          if (capabilities.models)
                            Flexible(
                              flex: 4,
                              child: ChatControl(
                                label: model?.name ?? model?.modelId ?? 'Model',
                                tooltip: 'Chọn model',
                                dropdown: true,
                                onPressed: () => _chooseModel(state, model),
                              ),
                            ),
                          if (capabilities.agents)
                            Flexible(
                              flex: 3,
                              child: ChatControl(
                                label: 'Agent: ${agent ?? 'mặc định'}',
                                tooltip: 'Chọn agent',
                                dropdown: true,
                                onPressed: () => _chooseAgent(state, agent),
                              ),
                            ),
                          if (capabilities.compact ||
                              (capabilities.handoff &&
                                  (widget.lane.backend ==
                                          AgentBackendId.opencode ||
                                      lastUsage(state.messages) != null)) ||
                              decision.needed ||
                              decision.warning)
                            Flexible(
                              flex: 2,
                              child: ChatContextControl(
                                decision: decision,
                                compacting: state.compacting,
                                usageKnown:
                                    widget.lane.backend ==
                                        AgentBackendId.opencode ||
                                    lastUsage(state.messages) != null,
                                budget: handoffData?.settings.budget ?? 150000,
                                onTap: () => showCupertinoDialog<void>(
                                  context: context,
                                  builder: (dialogContext) => CupertinoAlertDialog(
                                    title: const Text('Context của lane'),
                                    content: Text(
                                      '${decision.reason.isEmpty ? 'Theo dõi input + cache đọc/ghi của lượt gần nhất.' : decision.reason}\n'
                                      '${widget.lane.backend == AgentBackendId.opencode ? 'Tự chuyển sau khi lane rảnh và bạn gửi tin tiếp theo.' : 'Chọn tài khoản/CLI đích để bàn giao khi phiên rảnh.'} Không ngắt agent đang chạy.'
                                      '${capabilities.compact ? '\nNén context trong phiên hiện tại khi bạn bấm Nén.' : '\n${capabilities.compactReason ?? 'CLI chưa hỗ trợ nén context.'}'}',
                                    ),
                                    actions: [
                                      CupertinoDialogAction(
                                        onPressed: () =>
                                            Navigator.pop(dialogContext),
                                        child: const Text('Đóng'),
                                      ),
                                      if (capabilities.compact)
                                        CupertinoDialogAction(
                                          key: const ValueKey(
                                            'compact-context',
                                          ),
                                          onPressed: compactBlocked
                                              ? null
                                              : () {
                                                  Navigator.pop(dialogContext);
                                                  compactNow();
                                                },
                                          child: Text(
                                            state.compacting
                                                ? 'Đang nén…'
                                                : 'Nén',
                                          ),
                                        ),
                                      if (capabilities.handoff)
                                        CupertinoDialogAction(
                                          onPressed: contextActionBlocked
                                              ? null
                                              : () {
                                                  Navigator.pop(dialogContext);
                                                  handoffNow();
                                                },
                                          child: Text(
                                            widget.lane.backend ==
                                                    AgentBackendId.opencode
                                                ? 'Tóm tắt & chuyển lane ngay'
                                                : 'Chuyển tài khoản/CLI…',
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (canAttach)
                      BgAttachControl(
                        key: ValueKey((widget.serverId, widget.lane.id)),
                        background: backend == AgentBackendId.claude,
                        attach: () => backend == AgentBackendId.opencode
                            ? selectedClient!.attachSharedSession(
                                widget.lane.id,
                                directory: widget.lane.directory,
                              )
                            : bgClient!.attachControl(widget.lane.id),
                      ),
                  ],
                ),
              ),
              if (state.todos.isNotEmpty)
                ProgressCard(progress: state.progress, busy: state.active),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) => Column(
                    children: [
                      if (widget.lane.backend != AgentBackendId.opencode)
                        BridgeKeychainWarning(serverId: widget.serverId),
                      if (widget.lane.backend != AgentBackendId.opencode)
                        BridgeUnresponsiveWarning(serverId: widget.serverId),
                      if (transferring) const HandoffProgress(),
                      HandoffAccountIdentity(chatKey: _key),
                      HandoffChatPanel(chatKey: _key),
                      if (handoff?.error case final error?)
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Text(error),
                        ),
                      if (widget.lane.backend == AgentBackendId.opencode &&
                          _needsUpgrade(serverConnection.version))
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
                      SlowNetworkNotice(connection: serverConnection),
                      if (serverConnection.status ==
                          ConnectionStatus.reconnecting)
                        ReconnectingBanner(
                          connection: serverConnection,
                          onRetry: () => ref
                              .read(connectionManagerProvider.notifier)
                              .retryNow(widget.serverId),
                        ),
                      if (!state.connected &&
                          serverConnection.status !=
                              ConnectionStatus.reconnecting)
                        Padding(
                          key: const ValueKey('chat-disconnected'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          child: Column(
                            children: [
                              Text(
                                'Mất kết nối ${widget.lane.backend.label}. Hãy thử kết nối lại.',
                              ),
                              TextButton(
                                onPressed: _controller.reconnect,
                                child: const Text('Kết nối lại'),
                              ),
                            ],
                          ),
                        ),
                      if (state.connected &&
                          state.synchronizing &&
                          state.error == null)
                        const Text('Đang đồng bộ lại với server…'),
                      if (state.resumeBlocked)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Column(
                            children: [
                              const Text(
                                'Lượt chờ quyền bị gián đoạn. Lịch sử vẫn được giữ. Tiếp tục sẽ bỏ lượt công cụ đó và dùng nội dung hội thoại làm ngữ cảnh.',
                              ),
                              TextButton(
                                key: const ValueKey('chat-recover-session'),
                                onPressed: state.canReply
                                    ? () => _perform(_controller.recoverSession)
                                    : null,
                                child: const Text(
                                  'Tiếp tục phiên (bỏ lượt chờ quyền)',
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (state.loading) const LinearProgressIndicator(),
                      if (state.error case final error?
                          when !state.authRequired)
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
                                child: const Text('Thử lại'),
                              ),
                            ],
                          ),
                        ),
                      if (state.authRequired)
                        Padding(
                          key: const ValueKey('chat-auth-required'),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Column(
                            children: [
                              Text(
                                login?.phase == CliLoginPhase.loggedIn
                                    ? 'Đã đăng nhập. Bạn có thể gửi lại tin nhắn.'
                                    : '${widget.lane.backend.label} trên server chưa đăng nhập',
                              ),
                              TextButton(
                                key: const ValueKey('chat-auth-action'),
                                onPressed:
                                    login?.phase == CliLoginPhase.loggedIn
                                    ? _retryAfterLogin
                                    : _login,
                                child: Text(
                                  login?.phase == CliLoginPhase.loggedIn
                                      ? 'Gửi lại'
                                      : 'Đăng nhập',
                                ),
                              ),
                            ],
                          ),
                        )
                      else if (state.sessionError case final error?)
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
                                          pendingIndicator +
                                          backgroundIndicator +
                                          (state.hasOlderMessages ||
                                                  state.loadingOlder
                                              ? 1
                                              : 0),
                                      findChildIndexCallback: (key) {
                                        if (key is! ValueKey<String>) {
                                          return null;
                                        }
                                        final timelineIndex =
                                            transcript.indices[key.value];
                                        return timelineIndex == null
                                            ? null
                                            : timeline.length -
                                                  timelineIndex -
                                                  1 +
                                                  pendingIndicator +
                                                  backgroundIndicator;
                                      },
                                      itemBuilder: (context, index) {
                                        if (backgroundIndicator == 1 &&
                                            index == 0) {
                                          return _backgroundWorkRow(
                                            widget.lane.backgroundWork.count,
                                          );
                                        }
                                        if (pendingIndicator == 1 &&
                                            index == backgroundIndicator) {
                                          return const ActivityIndicatorRow(
                                            key: ValueKey('pending-activity'),
                                          );
                                        }
                                        index -=
                                            pendingIndicator +
                                            backgroundIndicator;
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
                                        return KeyedSubtree(
                                          key: ValueKey(item.id),
                                          child: _timelineItem(
                                            item,
                                            state,
                                            state.connected &&
                                                !transferring &&
                                                outgoing == null,
                                            transcript,
                                            timestamps,
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                            ),
                            if (timeline.isEmpty &&
                                !state.loading &&
                                !state.thinking)
                              Center(
                                child: Text(
                                  'Nhắn ${widget.lane.backend.label} để bắt đầu.',
                                ),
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
                            if (permissions.isEmpty &&
                                permissionNotices.isNotEmpty)
                              Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  color: IosColors.resolve(
                                    IosColors.groupedBackground,
                                    context,
                                  ),
                                  child: Column(
                                    children: [
                                      for (final notice in permissionNotices)
                                        Text(notice),
                                    ],
                                  ),
                                ),
                              ),
                            if (permissions.isNotEmpty)
                              Positioned.fill(
                                child: PendingPermissionPanel(
                                  requests: permissions,
                                  notices: permissionNotices,
                                  replying: state.replying,
                                  enabled: state.canReply,
                                  disabledReason: state.connected
                                      ? 'Đang đồng bộ yêu cầu quyền với server…'
                                      : 'Mất kết nối — không thể duyệt. Đang kết nối lại…',
                                  onReply: (request, reply) => unawaited(
                                    _perform(
                                      () => _controller.replyPermission(
                                        request,
                                        reply,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      _AutoApprovalProgress(chatKey: _key),
                      TerminalQueuePanel(
                        items: queueItems,
                        reason: (item) => terminalQueueReason(
                          item,
                          liveOnTerminal: state.liveOnTerminal,
                          sessionState: state.sessionState,
                          waitingForPermission: state.requests.isNotEmpty,
                        ),
                        onCancel: _cancelQueueItem,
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
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (queueMode)
                              Padding(
                                key: const ValueKey('queue-mode'),
                                padding: const EdgeInsets.only(bottom: 6),
                                child: SizedBox(
                                  width: double.infinity,
                                  child: CupertinoSlidingSegmentedControl<bool>(
                                    groupValue: _sendNow,
                                    onValueChanged: (value) {
                                      if (value != null) {
                                        setState(() => _sendNow = value);
                                      }
                                    },
                                    children: const {
                                      false: Padding(
                                        padding: EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 4,
                                        ),
                                        child: Text(
                                          'Gửi khi rảnh',
                                          style: TextStyle(fontSize: 12),
                                        ),
                                      ),
                                      true: Padding(
                                        padding: EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 4,
                                        ),
                                        child: Text(
                                          'Dừng và gửi ngay',
                                          style: TextStyle(fontSize: 12),
                                        ),
                                      ),
                                    },
                                  ),
                                ),
                              ),
                            if (preferences.attachments.isNotEmpty)
                              SizedBox(
                                height: 76,
                                child: ListView.separated(
                                  key: const ValueKey('chat-image-previews'),
                                  scrollDirection: Axis.horizontal,
                                  itemCount: preferences.attachments.length,
                                  separatorBuilder: (_, _) =>
                                      const SizedBox(width: 8),
                                  itemBuilder: (context, index) {
                                    final image =
                                        preferences.attachments[index];
                                    return SizedBox(
                                      width: 68,
                                      child: Stack(
                                        children: [
                                          Positioned.fill(
                                            child: ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(9),
                                              child: Image.file(
                                                File(image.localPath),
                                                fit: BoxFit.cover,
                                                errorBuilder: (_, _, _) =>
                                                    Container(
                                                      color: IosColors.resolve(
                                                        IosColors
                                                            .groupedBackground,
                                                        context,
                                                      ),
                                                      alignment:
                                                          Alignment.center,
                                                      child: const Icon(
                                                        Icons.image_outlined,
                                                      ),
                                                    ),
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            top: 0,
                                            right: 0,
                                            child: CupertinoButton(
                                              key: ValueKey(
                                                'remove-image-$index',
                                              ),
                                              padding: EdgeInsets.zero,
                                              minimumSize: const Size(30, 30),
                                              onPressed: () =>
                                                  _removeImage(image),
                                              child: const Icon(
                                                Icons.cancel,
                                                size: 21,
                                                color: Colors.white,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ),
                            if (preferences.attachments.isEmpty &&
                                _text.text.trimLeft().startsWith('/') &&
                                !_text.text.contains('\n'))
                              Padding(
                                key: const ValueKey('chat-command-hints'),
                                padding: const EdgeInsets.only(bottom: 6),
                                child: SizedBox(
                                  width: double.infinity,
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 4,
                                    children: [
                                      for (final hint in chatCommandHints)
                                        ActionChip(
                                          key: ValueKey(
                                            'chat-command-${hint.command}',
                                          ),
                                          label: Text(
                                            '${hint.command} · ${hint.description}',
                                            style: const TextStyle(
                                              fontSize: 12,
                                            ),
                                          ),
                                          onPressed: () {
                                            _text.text = hint.command;
                                            _text.selection =
                                                TextSelection.collapsed(
                                                  offset: hint.command.length,
                                                );
                                            ref
                                                .read(
                                                  chatPreferencesProvider(_key)
                                                      .notifier,
                                                )
                                                .draft(hint.command);
                                            _inputFocus.requestFocus();
                                            setState(() {});
                                          },
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                ChatComposerButton(
                                  label: 'Thêm nội dung',
                                  icon: Icons.add_rounded,
                                  onPressed: transferring || outgoing != null
                                      ? null
                                      : _addText,
                                ),
                                ChatComposerButton(
                                  key: const ValueKey('chat-attach-image'),
                                  label: canAttachImage
                                      ? 'Đính kèm ảnh'
                                      : imageInputReason,
                                  icon: Icons.image_outlined,
                                  busy: _pickingImage,
                                  onPressed:
                                      !canAttachImage ||
                                          transferring ||
                                          outgoing != null ||
                                          _pickingImage
                                      ? null
                                      : _pickImages,
                                ),
                                Expanded(
                                  child: TextField(
                                    key: const ValueKey('chat-input'),
                                    focusNode: _inputFocus,
                                    controller: _text,
                                    enabled:
                                        capabilities.prompt &&
                                        !state.externalReadOnly &&
                                        !transferring &&
                                        outgoing == null,
                                    minLines: 1,
                                    maxLines: constraints.maxHeight < 400
                                        ? 2
                                        : 6,
                                    style: const TextStyle(fontSize: 16),
                                    decoration: InputDecoration(
                                      hintText:
                                          'Nhắn ${widget.lane.backend.label}…',
                                      hintStyle: TextStyle(
                                        color: IosColors.resolve(
                                          IosColors.secondaryLabel,
                                          context,
                                        ),
                                      ),
                                      isDense: true,
                                      contentPadding:
                                          const EdgeInsets.symmetric(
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
                                            chatPreferencesProvider(_key)
                                                .notifier,
                                          )
                                          .draft(value);
                                      setState(() {});
                                    },
                                  ),
                                ),
                                const SizedBox(width: 4),
                                if (!queueMode &&
                                    capabilities.prompt &&
                                    (capabilities.handoff || state.stopping) &&
                                    state.busy &&
                                    (_text.text.trim().isNotEmpty ||
                                        preferences.attachments.isNotEmpty))
                                  ChatComposerButton(
                                    key: const ValueKey('chat-send-busy'),
                                    label: 'Gửi tin nhắn',
                                    primary: true,
                                    onPressed:
                                        !transferring &&
                                            outgoing == null &&
                                            (widget.lane.backend !=
                                                    AgentBackendId.codex ||
                                                preferences
                                                    .attachments
                                                    .isEmpty ||
                                                canAttachImage)
                                        ? _send
                                        : null,
                                    icon: Icons.arrow_upward_rounded,
                                  ),
                                if (state.busy && capabilities.interrupt)
                                  ChatComposerButton(
                                    key: const ValueKey('chat-stop'),
                                    onPressed:
                                        !state.connected ||
                                            state.stopping ||
                                            state.externalReadOnly
                                        ? null
                                        : () => unawaited(
                                            _perform(_controller.stop),
                                          ),
                                    busy: state.stopping,
                                    icon: Icons.stop_rounded,
                                    label: 'Dừng agent',
                                  ),
                                if (queueMode)
                                  ChatComposerButton(
                                    key: const ValueKey('queue-send'),
                                    label: _sendNow
                                        ? 'Dừng và gửi ngay'
                                        : 'Gửi khi rảnh',
                                    primary: true,
                                    onPressed:
                                        !transferring &&
                                            outgoing == null &&
                                            _text.text.trim().isNotEmpty
                                        ? _send
                                        : null,
                                    icon: _sendNow
                                        ? Icons.bolt_rounded
                                        : Icons.schedule_rounded,
                                  )
                                else if (!(state.busy &&
                                    capabilities.interrupt))
                                  ChatComposerButton(
                                    key: const ValueKey('chat-send'),
                                    onPressed:
                                        capabilities.prompt &&
                                            !state.externalReadOnly &&
                                            !transferring &&
                                            outgoing == null &&
                                            (widget.lane.backend !=
                                                    AgentBackendId.codex ||
                                                preferences
                                                    .attachments
                                                    .isEmpty ||
                                                canAttachImage) &&
                                            (_text.text.trim().isNotEmpty ||
                                                preferences
                                                    .attachments
                                                    .isNotEmpty)
                                        ? _send
                                        : null,
                                    primary: true,
                                    icon: Icons.arrow_upward_rounded,
                                    label: 'Gửi tin nhắn',
                                  ),
                              ],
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
    final queuePolling =
        capabilities.terminalQueue &&
        (state.liveOnTerminal ||
            queueItems.any(
              (item) =>
                  item.state.pending ||
                  item.state == TerminalQueueItemState.unknown,
            ));
    return SessionPolling(
      interval: const Duration(seconds: 3),
      enabled: queuePolling,
      onPoll: () async {
        await ref
            .read(terminalQueueControllerProvider(_queueKey).notifier)
            .refresh(silent: true);
        return mounted &&
            ref.read(terminalQueueControllerProvider(_queueKey)).error == null;
      },
      child: SessionPolling(
        interval: const Duration(seconds: 4),
        enabled: state.liveOnTerminal || state.liveKind == 'headless',
        onPoll: () async {
          await _controller.refresh(silent: true);
          return mounted &&
              ref.read(chatControllerProvider(_key)).error == null;
        },
        child: SessionViewHeartbeat(
          serverId: widget.serverId,
          sessionId: widget.lane.id,
          child: page,
        ),
      ),
    );
  }
}

enum _ImagePickSource { gallery, camera }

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
