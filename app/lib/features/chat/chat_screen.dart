import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart' show Geolocator;
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart' show XFile;

import '../../core/clipboard/clipboard_image_service.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/agents/cli_login.dart';
import '../../core/bridge/bridge_session_client.dart'
    show maxClaudeImageBytes, terminalBusyMessage;
import '../../core/bridge/models.dart'
    show
        BackgroundWork,
        RcBridgeException,
        TerminalQueueItem,
        TerminalQueueItemState;
import '../../core/outbox/outbox_controller.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/orphan_question.dart';
import '../../core/opencode/onboarding_models.dart' show ProviderModelInfo;
import '../../core/opencode/opencode_client.dart' show ContextCompactionOutcome;
import '../../core/preview/port_parser.dart';
import '../../core/preview/port_preview_manager.dart';
import '../../core/speech/speech_service.dart';
import '../../core/speech/speech_transcript.dart';
import '../../core/storage/chat_image_store.dart';
import '../../core/opencode/semver.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/shell/session_selection.dart';
import '../servers/server_repository.dart';
import '../servers/cli_login_steps.dart';
import '../settings/app_settings.dart' show ContextMeterMode;
import '../settings/settings_controller.dart';
import '../lanes/lane_state.dart';
import '../lanes/bridge_connection_provider.dart';
import '../lanes/bridge_keychain_warning.dart';
import '../lanes/lanes_controller.dart';
import '../lanes/backend_lanes.dart';
import '../../core/connection/recovery_notice.dart';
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
import 'worker_task_card.dart';
import 'chat_commands.dart';
import 'chat_controller.dart';
import 'chat_image_picker.dart';
import 'image_markup_screen.dart';
import 'voice_listening_bar.dart';
import 'agent_timeline.dart';
import 'chat_controls.dart';
import 'chat_state.dart';
import 'message_time.dart';
import 'message_view.dart';
import 'model_picker.dart';
import 'pending_reply_controller.dart';
import 'queued_message_bubble.dart';
import 'request_cards.dart';
import 'session_automation.dart';
import 'session_automation_controls.dart';
import 'permission_automation_policy.dart';
import 'session_view_heartbeat.dart';
import 'terminal_queue_controller.dart';
import '../terminal/terminal_controller.dart' show terminalLocation;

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

typedef _SlashCommandsKey = ({
  String serverId,
  String backend,
  String directory,
});

final _slashCommandsProvider =
    FutureProvider.family<List<SlashCommandItem>, _SlashCommandsKey>((
      ref,
      key,
    ) async {
      final defaults = defaultSlashCommandsFor(key.backend);
      final shared = ref.watch(laneClientProvider(key.serverId));
      final bridge = shared is MultiAgentClient ? shared.bridge : null;
      if (bridge == null) return defaults;
      try {
        final rows = await bridge.commands(
          backend: key.backend,
          directory: key.directory,
        );
        if (rows.isEmpty) return defaults;
        final parsed = [
          for (final row in rows)
            if ((row['command'] as String? ?? '').startsWith('/'))
              SlashCommandItem.fromJson(row),
        ];
        return parsed.isEmpty ? defaults : parsed;
      } catch (_) {
        return defaults;
      }
    });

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
  late final _ChatQueueHost _queueHost = _ChatQueueHost(this);
  late final TerminalQueueController _queue;
  String? _lastScannedMessageId;
  int _lastScannedPartCount = 0;
  late final PortPreviewManager _portPreview;
  late final SpeechSessionController _speech;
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
    _portPreview = ref.read(portPreviewProvider(widget.serverId).notifier);
    _speech = SpeechSessionController(ref.read(speechEngineProvider));
    _speech.addListener(_onSpeechChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _portPreview.addWatcher();
    });
    _queue = ref.read(terminalQueueControllerProvider(_queueKey).notifier);
    _queue.attachHost(_queueHost);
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
    _queue.detachHost(_queueHost);
    _speech.removeListener(_onSpeechChanged);
    _speech.dispose();
    _portPreview.removeWatcher();
    _text.dispose();
    _clock?.cancel();
    _scroll.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onSpeechChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _applySpeechResult(TextInsertionResult result) {
    if (!mounted) return;
    _text.value = TextEditingValue(
      text: result.text,
      selection: TextSelection.collapsed(
        offset: result.cursorOffset.clamp(0, result.text.length),
      ),
    );
    ref.read(chatPreferencesProvider(_key).notifier).draft(result.text);
    setState(() {});
  }

  Future<void> _toggleVoice() async {
    if (_speech.state.isListening) {
      await _speech.stop();
      return;
    }
    if (_speech.state.permissionDenied) {
      await _showSpeechPermissionGuide();
      return;
    }
    final settings = ref.read(settingsControllerProvider).asData?.value;
    final locale = settings?.speechLocale ?? defaultSpeechLocale;
    final silenceSeconds =
        settings?.speechSilenceSeconds ?? defaultSpeechSilenceSeconds;
    final selection = _text.selection;
    final ok = await _speech.start(
      localeId: locale,
      silenceTimeout: Duration(seconds: silenceSeconds),
      initialText: _text.text,
      selectionStart: selection.isValid
          ? selection.baseOffset
          : _text.text.length,
      selectionEnd: selection.isValid
          ? selection.extentOffset
          : _text.text.length,
      onTextChanged: _applySpeechResult,
      onCancelled: _applySpeechResult,
    );
    if (!ok && mounted && _speech.state.permissionDenied) {
      await _showSpeechPermissionGuide();
    }
  }

  Future<void> _showSpeechPermissionGuide() async {
    await showCupertinoDialog<void>(
      context: context,
      builder: (dialogContext) => CupertinoAlertDialog(
        title: const Text('Cần quyền micro và nhận dạng giọng nói'),
        content: const Text(
          'Hãy bật quyền Micro và Nhận dạng giọng nói cho Remote CLI trong Cài đặt của điện thoại để nhập bằng giọng nói.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Đóng'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () {
              Navigator.pop(dialogContext);
              _speech.clearPermissionDenied();
              unawaited(Geolocator.openAppSettings());
            },
            child: const Text('Mở Cài đặt'),
          ),
        ],
      ),
    );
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

  bool get _bridgeSupportsAutomationRules {
    final conn = ref
        .read(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value;
    if (conn == null) return false;
    return conn.info.automationRules ||
        conn.info.backends.any((b) => b.capabilities?.automationRules == true);
  }

  Future<void> _alwaysAllowCommand(
    PermissionRequest request,
    String pattern,
  ) async {
    final conn = ref
        .read(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value;
    if (conn == null) return;
    await _perform(() async {
      await conn.client.createAutomationRule(
        kind: 'allow',
        target: 'command',
        pattern: pattern,
        scope: 'server',
      );
      await _controller.replyPermission(request, PermissionReply.once);
    });
  }

  PendingReplyState get _pendingReplies =>
      ref.read(pendingReplyControllerProvider(_key));

  Future<void> _retryPendingReply(String requestId) async {
    await ref
        .read(pendingReplyControllerProvider(_key).notifier)
        .retry(requestId);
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

  /// True when Send should queue the message instead of sending it directly.
  bool get _routeToQueue {
    final state = ref.read(chatControllerProvider(_key));
    final capabilities = capabilitiesFor(
      ref.read(laneClientProvider(widget.serverId)),
      widget.lane.id,
    );
    final queue = ref.read(terminalQueueControllerProvider(_queueKey));
    return routeThroughQueue(
      local: widget.lane.backend == AgentBackendId.opencode,
      messageQueue: capabilities.messageQueue,
      terminalQueue: capabilities.terminalQueue,
      busy: state.busy || state.thinking,
      sessionState: state.sessionState,
      hasRequests: state.requests.isNotEmpty,
      liveOnTerminal: state.liveOnTerminal,
      liveKind: state.liveKind,
      injectable: queue.injectable,
      hasWaitingItems: queue.items.any((item) => item.state.pending),
    );
  }

  /// Task 187: a question nobody holds any more is answered by a message that
  /// quotes it, through the normal send path (which queues while busy).
  Future<void> _answerOrphan(
    OrphanQuestionRequest request,
    List<List<String>> answers,
  ) async {
    final text = orphanAnswerMessage(request.questions, answers);
    final preferences = ref.read(chatPreferencesProvider(_key).notifier);
    final draft = _text.text;
    _controller.setOrphanAnswered(request.id, true);
    _text.text = text;
    await _send();
    if (!mounted) return;
    final stuck = _text.text == text;
    if (stuck) _controller.setOrphanAnswered(request.id, false);
    _text.text = draft;
    preferences.draft(draft);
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
    final local = widget.lane.backend == AgentBackendId.opencode;
    if (_routeToQueue) {
      // Images go through the app-local queue (opencode). The bridge queue is
      // text-only for now: a terminal refuses images, other backends send them
      // on the normal path, which waits for the session itself.
      final bridgeTextOnly = !local && attachments.isNotEmpty;
      if (bridgeTextOnly && state.liveOnTerminal) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Hàng đợi terminal chỉ nhận tin nhắn văn bản.'),
          ),
        );
        return;
      }
      if (!bridgeTextOnly) {
        if (text.trim().isEmpty && attachments.isEmpty) return;
        final pickedModel = ref.read(chatPreferencesProvider(_key)).model;
        final queueModel =
            pickedModel != null &&
                pickedModel.providerId == widget.lane.backend.name
            ? pickedModel.modelId
            : null;
        if (!mounted) return;
        _text.clear();
        final preferences = ref.read(chatPreferencesProvider(_key).notifier);
        preferences.draft('');
        final sent = await _queue.enqueue(
          text,
          model: queueModel,
          attachments: [for (final image in attachments) image.toJson()],
        );
        if (!mounted) return;
        if (!sent) {
          _text.text = text;
          preferences.draft(text);
          setState(() {});
          final error = ref
              .read(terminalQueueControllerProvider(_queueKey))
              .error;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(error ?? 'Không đưa được tin vào hàng đợi.'),
            ),
          );
        } else {
          preferences.clearSentAttachments(attachments);
          _atBottom = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _bottom();
          });
        }
        return;
      }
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
    final ok = await _queue.cancel(item.id);
    if (!ok && mounted) {
      final error = ref.read(terminalQueueControllerProvider(_queueKey)).error;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error ?? 'Không huỷ được tin đang chờ.')),
      );
    }
  }

  Future<void> _sendQueueItemNow(TerminalQueueItem item) async {
    final state = ref.read(chatControllerProvider(_key));
    // Only a running turn can be cut short; an idle session sends without
    // asking.
    final turnRunning =
        state.busy ||
        state.thinking ||
        state.sessionState == AgentSessionState.running;
    if (turnRunning && !await confirmInterruptForSendNow(context)) return;
    if (!mounted) return;
    final ok = await _queue.sendNow(item.id);
    if (!ok && mounted) {
      final error = ref.read(terminalQueueControllerProvider(_queueKey)).error;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error ?? 'Không gửi ngay được.')));
    }
  }

  Future<void> _retryQueueItem(TerminalQueueItem item) async {
    final ok = await _queue.retry(item.id);
    if (!ok && mounted) {
      final error = ref.read(terminalQueueControllerProvider(_queueKey)).error;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error ?? 'Không gửi lại được.')));
    }
  }

  Future<void> _pickImages() async {
    final hasClipboardImage = await ref
        .read(clipboardImageServiceProvider)
        .hasImage();
    if (!mounted) return;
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
          CupertinoActionSheetAction(
            key: const ValueKey('attach-paste-image'),
            onPressed: hasClipboardImage
                ? () => Navigator.pop(context, _ImagePickSource.clipboard)
                : () {},
            child: Semantics(
              enabled: hasClipboardImage,
              child: Opacity(
                opacity: hasClipboardImage ? 1.0 : 0.4,
                child: const Text('Dán ảnh'),
              ),
            ),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (source == null || !mounted) return;
    if (source == _ImagePickSource.clipboard) {
      if (!hasClipboardImage) return;
      await _pasteClipboardImage();
      return;
    }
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

  Future<void> _pasteClipboardImage() async {
    setState(() => _pickingImage = true);
    try {
      final clip = await ref.read(clipboardImageServiceProvider).readImage();
      if (!mounted) return;
      if (clip == null || clip.bytes.isEmpty) {
        _showImageError('Clipboard không có ảnh hợp lệ.');
        return;
      }
      final existing = ref.read(chatPreferencesProvider(_key)).attachments;
      if (existing.length + 1 > maxChatImageCount) {
        _showImageError('Có thể gửi tối đa $maxChatImageCount ảnh mỗi tin.');
        return;
      }
      final claude = widget.lane.backend == AgentBackendId.claude;
      final size = clip.bytes.length;
      if (size > (claude ? maxClaudeImageBytes : maxChatImageBytes)) {
        _showImageError(
          claude
              ? 'Claude Code chỉ nhận ảnh tối đa 5 MB mỗi ảnh.'
              : 'Mỗi ảnh phải có dung lượng tối đa 20 MB.',
        );
        return;
      }
      final total =
          existing.fold<int>(0, (sum, img) => sum + img.sizeBytes) + size;
      if (total > maxChatImageTotalBytes) {
        _showImageError('Tổng dung lượng ảnh trong một tin tối đa 30 MB.');
        return;
      }
      final store = ref.read(chatImageStoreProvider);
      final path = await store.persist(clip.bytes, filename: clip.filename);
      if (!mounted) return;
      ref.read(chatPreferencesProvider(_key).notifier).attachments([
        ...existing,
        ChatImageAttachment(
          localPath: path,
          filename: clip.filename,
          mimeType: clip.mimeType,
          sizeBytes: size,
        ),
      ]);
      setState(() {});
    } catch (_) {
      if (mounted) _showImageError('Không dán được ảnh từ clipboard.');
    } finally {
      if (mounted) setState(() => _pickingImage = false);
    }
  }

  Future<void> _editImage(ChatImageAttachment attachment) async {
    final annotated = await Navigator.of(context).push<Uint8List>(
      CupertinoPageRoute<Uint8List>(
        fullscreenDialog: true,
        builder: (_) => ImageMarkupScreen(imagePath: attachment.localPath),
      ),
    );
    if (annotated == null || annotated.isEmpty || !mounted) return;
    try {
      final store = ref.read(chatImageStoreProvider);
      final baseName = attachment.filename.replaceAll(RegExp(r'\.[^.]+$'), '');
      final nextName = '${baseName.isEmpty ? 'image' : baseName}_markup.png';
      final newPath = await store.persist(annotated, filename: nextName);
      if (!mounted) return;
      final preferences = ref.read(chatPreferencesProvider(_key));
      final updated = [
        for (final image in preferences.attachments)
          if (identical(image, attachment))
            ChatImageAttachment(
              localPath: newPath,
              filename: nextName,
              mimeType: 'image/png',
              sizeBytes: annotated.length,
            )
          else
            image,
      ];
      ref.read(chatPreferencesProvider(_key).notifier).attachments(updated);
      unawaited(store.delete(attachment.localPath).catchError((Object _) {}));
      setState(() {});
    } catch (_) {
      if (mounted) _showImageError('Không lưu được ảnh đã đánh dấu.');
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

  Future<void> _chooseModelLevel(
    ChatState state,
    ModelVariantGroup group,
    ChatModel? model,
  ) async {
    final chosen = await showModelLevelPicker(
      context: context,
      group: group,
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
    final bridgeClient = ref
        .read(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value
        ?.client;
    final canOpenTerminal =
        bridgeClient != null &&
        (lane.backend == AgentBackendId.antigravity ||
            lane.backend == AgentBackendId.claude ||
            lane.backend == AgentBackendId.opencode);
    final canOpenAppTerminal =
        ref.read(connectionManagerProvider)[widget.serverId]?.status ==
        ConnectionStatus.ready;
    final action = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Thao tác với chat'),
        actions: [
          SessionAutomationControls(chatKey: _key),
          if (canOpenAppTerminal)
            CupertinoActionSheetAction(
              key: const ValueKey('chat-open-app-terminal'),
              onPressed: () => Navigator.pop(context, 'app-terminal'),
              child: const Text('Terminal trong app'),
            ),
          if (canOpenTerminal)
            CupertinoActionSheetAction(
              key: const ValueKey('chat-open-terminal'),
              onPressed: () => Navigator.pop(context, 'open-terminal'),
              child: const Text('Mở trên terminal PC'),
            ),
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
          for (final entry
              in const [
                ('preview', 'Mở Preview / Danh sách cổng'),
                ('reload', 'Tải lại chat'),
                ('install', 'Cài provider…'),
                ('remove', 'Gỡ provider…'),
                ('profiles', 'Hồ sơ provider'),
              ].where(
                (entry) =>
                    entry.$1 == 'preview' ||
                    entry.$1 == 'reload' ||
                    _supportsProviderLogin,
              ))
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
    if (action == 'app-terminal') {
      context.push(terminalLocation(widget.serverId, lane.directory));
    } else if (action == 'preview') {
      final sid = Uri.encodeQueryComponent(widget.lane.id);
      final srv = Uri.encodeQueryComponent(widget.serverId);
      context.push('/servers/$srv/ports?sessionId=$sid');
    } else if (action == 'reload') {
      await _controller.reload();
    } else if (action == 'open-terminal') {
      await _openInTerminal(lane);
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

  Future<void> _openInTerminal(Lane lane) async {
    final bridge = ref
        .read(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value
        ?.client;
    if (bridge == null) return;
    final prefix = '${lane.backend.name}:';
    final localId = lane.id.startsWith(prefix)
        ? lane.id.substring(prefix.length)
        : lane.id;
    try {
      final message = await bridge.openInTerminal(
        localId,
        backend: lane.backend.name,
        directory: lane.directory,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 1500), () async {
          if (!mounted) return;
          await _controller.refresh(silent: true);
          if (!mounted) return;
          await ref
              .read(terminalQueueControllerProvider(_queueKey).notifier)
              .refresh();
        }),
      );
    } on RcBridgeException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Không mở được phiên trên terminal PC. Hãy thử lại.'),
        ),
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

  Future<void> _addContent({
    required bool canAttachImage,
    required String imageInputReason,
  }) async {
    final action = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Thêm nội dung'),
        message: !canAttachImage ? Text(imageInputReason) : null,
        actions: [
          if (canAttachImage)
            CupertinoActionSheetAction(
              key: const ValueKey('chat-attach-image'),
              onPressed: () => Navigator.pop(context, 'image'),
              child: const Text('Đính kèm ảnh'),
            ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, 'paste'),
            child: const Text('Dán văn bản'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'image') {
      await _pickImages();
      return;
    }
    if (action != 'paste') return;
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

  Widget _backgroundWorkBanner(BackgroundWork work) => Container(
    key: const ValueKey('background-work'),
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    color: Theme.of(context).colorScheme.surfaceContainerHighest
        .withValues(alpha: 0.55),
    child: Row(
      children: [
        Icon(
          Icons.terminal_rounded,
          size: 14,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            'Chạy nền: ${work.summaryLabel}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            overflow: TextOverflow.ellipsis,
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
          (state.thinking || state.sessionState == AgentSessionState.running) &&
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
          replying:
              state.replying[request.id] ??
              _pendingReplies.items[request.id]?.label,
          pending: _pendingReplies.items[request.id],
          onRetryPending: () => unawaited(_retryPendingReply(request.id)),
          // Replies are queued when the session cannot take them right now.
          enabled: true,
          disabledReason: state.connected
              ? 'Đang đồng bộ yêu cầu quyền với server…'
              : 'Mất kết nối — không thể duyệt. Đang kết nối lại…',
          onAlwaysAllowCommand: _bridgeSupportsAutomationRules
              ? (pattern) => _alwaysAllowCommand(request, pattern)
              : null,
          onReply: (reply) => unawaited(
            _perform(() => _controller.replyPermission(request, reply)),
          ),
        ),
        QuestionRequest() => QuestionCard(
          key: ValueKey(request.id),
          request: request,
          replying:
              state.replying[request.id] ??
              _pendingReplies.items[request.id]?.label,
          pending: _pendingReplies.items[request.id],
          onRetryPending: () => unawaited(_retryPendingReply(request.id)),
          onReply: (answers) => request is OrphanQuestionRequest
              ? unawaited(_answerOrphan(request, answers))
              : unawaited(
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
    final recoveryWindow = ref.watch(recoveryNoticeProvider(widget.serverId));
    final recovering =
        recoveryWindow &&
        !state.authRequired &&
        (state.error == null || hideRecoveryError(state.error, true));
    final pendingReplies = ref.watch(pendingReplyControllerProvider(_key));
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
    final queueState = ref.watch(terminalQueueControllerProvider(_queueKey));
    ref.listen(
      chatControllerProvider(_key).select((value) => value.messages.length),
      (before, next) {
        if (before != null &&
            next > before &&
            capabilities.hasQueueEndpoint &&
            ref.read(terminalQueueControllerProvider(_queueKey)).hasPending) {
          unawaited(
            ref
                .read(terminalQueueControllerProvider(_queueKey).notifier)
                .refresh(silent: true),
          );
        }
      },
    );
    ref.listen(
      chatControllerProvider(_key).select((value) => value.liveOnTerminal),
      (before, next) {
        if (before != next && capabilities.hasQueueEndpoint) {
          unawaited(
            ref
                .read(terminalQueueControllerProvider(_queueKey).notifier)
                .refresh(silent: true),
          );
        }
      },
    );
    // The app-held opencode queue delivers when the session turns idle.
    ref.listen(
      chatControllerProvider(_key).select(
        (value) => (
          value.busy,
          value.thinking,
          value.sessionState,
          value.requests.length,
          value.connected,
          value.synchronizing,
        ),
      ),
      (_, _) => unawaited(_queue.pumpLocal()),
    );
    ref.listen(
      outboxControllerProvider(widget.serverId).select(
        (value) =>
            value.items.where((i) => i.sessionId == widget.lane.id).length,
      ),
      (_, _) => unawaited(_queue.pumpLocal()),
    );
    // A delivered bubble is replaced by the real message: fetch it now.
    ref.listen(
      terminalQueueControllerProvider(_queueKey).select(
        (value) => value.items
            .where((item) => item.state == TerminalQueueItemState.delivered)
            .length,
      ),
      (before, next) {
        if (next > (before ?? 0)) {
          unawaited(_controller.refresh(silent: true));
        }
      },
    );
    ref.listen(
      chatControllerProvider(_key)
          .select((value) => value.lastModel?.modelId ?? value.sessionModel),
      (before, next) {
        if (before != null && next != null && before != next) {
          final picked = ref.read(chatPreferencesProvider(_key)).model;
          if (picked != null && picked.modelId != next) {
            ref.read(chatPreferencesProvider(_key).notifier).clearModel();
          }
        }
      },
    );
    final queueItems = visibleQueueItems(
      queueState.items,
      messages: state.messages,
      deliveredAt: queueState.deliveredAt,
    );
    // Legacy bridges (terminalQueue only) queue just for a typeable terminal.
    final queueMode =
        capabilities.hasQueueEndpoint &&
        terminalQueueActive(
          capability: capabilities.hasQueueEndpoint,
          liveOnTerminal: state.liveOnTerminal,
          injectable: queueState.injectable,
        );
    // A terminal queue takes text only; opencode and the other bridge backends
    // can still carry images.
    final textOnlyQueue =
        (queueMode && !capabilities.messageQueue) ||
        (capabilities.messageQueue && state.liveOnTerminal);
    final queueRoute = routeThroughQueue(
      local: widget.lane.backend == AgentBackendId.opencode,
      messageQueue: capabilities.messageQueue,
      terminalQueue: capabilities.terminalQueue,
      busy: state.busy || state.thinking,
      sessionState: state.sessionState,
      hasRequests: state.requests.isNotEmpty,
      liveOnTerminal: state.liveOnTerminal,
      liveKind: state.liveKind,
      injectable: queueState.injectable,
      hasWaitingItems: queueState.items.any((item) => item.state.pending),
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
        (state.thinking || state.sessionState == AgentSessionState.running) &&
            timeline.lastOrNull is! TurnFooter
        ? 1
        : 0;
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
    final contextMeterMode =
        ref.watch(settingsControllerProvider).asData?.value.contextMeterMode ??
        ContextMeterMode.modelWindow;
    final useFixedBudget = contextMeterMode == ContextMeterMode.fixedBudget;
    final contextBudget = handoffData?.settings.budget ?? 150000;
    final activeModelId =
        (preferences.model ??
                state.lastModel ??
                state.sessionChatModel ??
                state.options.defaultModel)
            ?.modelId ??
        widget.lane.model;
    final decision =
        (widget.lane.backend == AgentBackendId.opencode
            ? handoff?.decision
            : null) ??
        const HandoffPolicy().evaluate(
          contextTokens: lastUsage(state.messages)?.contextTokens ?? 0,
          turns: 0,
          model: _estimatedContextModel(widget.lane.backend, activeModelId),
          busy: state.busy,
          settings: handoffData?.settings ?? const HandoffSettings(),
        );
    final displayContextLimit = useFixedBudget && contextBudget > 0
        ? contextBudget
        : decision.contextLimit;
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
    final variantGroup = capabilities.models
        ? findModelVariantGroup(state.options.models, model)
        : null;
    final modelLabel =
        variantGroup?.baseName ?? model?.name ?? model?.modelId ?? 'Model';
    final modelLevelLabel = variantGroup?.levelOf(model);
    final hasModelLevels =
        variantGroup != null && variantGroup.levels.length > 1;
    final modelImageInput =
        widget.lane.backend != AgentBackendId.codex ||
        catalogModel?.imageInput == true;
    final canAttachImage =
        capabilities.imageInput && modelImageInput && !textOnlyQueue;
    final imageInputReason = textOnlyQueue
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
    ref.listen(pendingPreviewFeedbackProvider, (before, next) {
      final feedback = ref
          .read(pendingPreviewFeedbackProvider.notifier)
          .takeFeedback(widget.serverId, widget.lane.id);
      if (feedback != null && feedback.isNotEmpty && mounted) {
        final existing = _text.text;
        final combined = existing.trim().isEmpty
            ? feedback
            : '$existing\n\n$feedback';
        _text.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
        ref.read(chatPreferencesProvider(_key).notifier).draft(combined);
        _inputFocus.requestFocus();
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
    final previewPorts = ref.watch(
      portPreviewProvider(widget.serverId).select((s) => s.ports),
    );
    final recentMessages = state.messages.length > 15
        ? state.messages.sublist(state.messages.length - 15)
        : state.messages;
    final sessionMentionedPorts = <int>{};
    for (final msg in recentMessages) {
      for (final part in msg.parts) {
        if (part.text.isNotEmpty) {
          sessionMentionedPorts.addAll(
            extractLocalhostPortsFromText(part.text),
          );
        }
        final output = part.toolState['output'];
        if (output is String && output.isNotEmpty) {
          sessionMentionedPorts.addAll(extractLocalhostPortsFromText(output));
        }
      }
    }
    final lanePorts = previewPorts
        .where(
          (p) =>
              portMatchesProject(p, widget.lane.directory) ||
              portMatchesProject(p, widget.lane.projectRoot) ||
              sessionMentionedPorts.contains(p.port),
        )
        .toList();
    if (state.messages.isNotEmpty) {
      final latest = state.messages.last;
      if (latest.info.role == 'assistant' &&
          (latest.info.id != _lastScannedMessageId ||
              latest.parts.length != _lastScannedPartCount)) {
        _lastScannedMessageId = latest.info.id;
        _lastScannedPartCount = latest.parts.length;
        final mentioned = <int>{};
        for (final part in latest.parts) {
          if (part.text.isNotEmpty) {
            mentioned.addAll(extractLocalhostPortsFromText(part.text));
          }
          final output = part.toolState['output'];
          if (output is String && output.isNotEmpty) {
            mentioned.addAll(extractLocalhostPortsFromText(output));
          }
        }
        if (mentioned.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _portPreview.notifyMentionedPorts(mentioned);
          });
        }
      }
    }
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
            minimumSize: const Size(38, 44),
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
                  !(capabilities.hasQueueEndpoint &&
                      (queueMode || capabilities.messageQueue)) &&
                  !(widget.lane.backend == AgentBackendId.claude &&
                      !state.externalReadOnly &&
                      !queueMode &&
                      !capabilities.messageQueue &&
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
                        // Claude takes over on send even without a queue.
                        : !capabilities.hasQueueEndpoint &&
                              widget.lane.backend != AgentBackendId.claude
                        ? 'Phiên đang mở ở terminal.'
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
                    if (state.liveOnTerminal &&
                        !accountLimited &&
                        capabilities.hasQueueEndpoint &&
                        (queueMode || capabilities.messageQueue))
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: CupertinoButton(
                          key: const ValueKey('terminal-live-banner'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          minimumSize: Size.zero,
                          color: Colors.green.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                          onPressed: () => showCupertinoDialog<void>(
                            context: context,
                            builder: (dialogContext) => CupertinoAlertDialog(
                              title: const Text('Phiên mở qua rcc'),
                              content: const Text(
                                'Khi agent đang bận, tin nhắn hiện thành bong bóng “Đang chờ” trong khung chat. Bấm Gửi ngay để dừng lượt hiện tại và gửi trước, hoặc Huỷ để bỏ tin.',
                              ),
                              actions: [
                                CupertinoDialogAction(
                                  onPressed: () => Navigator.pop(dialogContext),
                                  child: const Text('Đóng'),
                                ),
                              ],
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: Colors.green.shade600,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'rcc',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.green.shade700,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    Expanded(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (capabilities.models)
                            Flexible(
                              flex: 4,
                              child: ChatControl(
                                label: modelLabel,
                                tooltip: 'Chọn model',
                                dropdown: true,
                                onPressed: () => _chooseModel(state, model),
                              ),
                            ),
                          if (hasModelLevels)
                            Flexible(
                              flex: 2,
                              child: ChatControl(
                                key: const ValueKey('chat-effort-control'),
                                label: modelLevelLabel ?? 'Mức độ',
                                tooltip: 'Chọn mức độ',
                                dropdown: true,
                                onPressed: () => _chooseModelLevel(
                                  state,
                                  variantGroup,
                                  model,
                                ),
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
                                useFixedBudget: useFixedBudget,
                                usageKnown:
                                    widget.lane.backend ==
                                        AgentBackendId.opencode ||
                                    lastUsage(state.messages) != null,
                                budget: contextBudget,
                                onTap: () => showCupertinoDialog<void>(
                                  context: context,
                                  builder: (dialogContext) => CupertinoAlertDialog(
                                    title: const Text('Context của lane'),
                                    content: Text(
                                      '${displayContextLimit > 0 && (widget.lane.backend == AgentBackendId.opencode || lastUsage(state.messages) != null) ? 'Đã dùng ${((decision.contextTokens / displayContextLimit).clamp(0.0, 1.0) * 100).round()}% (${tokenLabel(decision.contextTokens)} / ${tokenLabel(displayContextLimit)}${useFixedBudget ? ' cố định' : ''}).\n' : ''}'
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
                  ],
                ),
              ),
              if (widget.lane.backgroundWork.active)
                _backgroundWorkBanner(widget.lane.backgroundWork),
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
                      if (recovering &&
                          (!state.connected || state.error != null) &&
                          serverConnection.status !=
                              ConnectionStatus.reconnecting)
                        const Text('Đang nối lại…'),
                      if (serverConnection.status ==
                          ConnectionStatus.reconnecting)
                        ReconnectingBanner(
                          connection: serverConnection,
                          onRetry: () => ref
                              .read(connectionManagerProvider.notifier)
                              .retryNow(widget.serverId),
                        ),
                      if (!recovering &&
                          !state.connected &&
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
                          when !state.authRequired && !recovering)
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
                                          queueItems.length +
                                          pendingIndicator +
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
                                                  queueItems.length +
                                                  pendingIndicator;
                                      },
                                      itemBuilder: (context, index) {
                                        // Waiting messages sit below the
                                        // transcript, oldest nearest the top.
                                        if (index < queueItems.length) {
                                          final item =
                                              queueItems[queueItems.length -
                                                  index -
                                                  1];
                                          return QueuedMessageBubble(
                                            key: ValueKey('queued-${item.id}'),
                                            item: item,
                                            reason: terminalQueueReason(
                                              item,
                                              liveOnTerminal:
                                                  state.liveOnTerminal,
                                              sessionState:
                                                  state.sessionState ??
                                                  (state.busy || state.thinking
                                                      ? AgentSessionState
                                                            .running
                                                      : null),
                                              waitingForPermission: state
                                                  .requests
                                                  .any(
                                                    (request) =>
                                                        request
                                                            is PermissionRequest,
                                                  ),
                                              waitingForQuestion: state.requests
                                                  .any(
                                                    (request) =>
                                                        request
                                                            is QuestionRequest,
                                                  ),
                                              local:
                                                  widget.lane.backend ==
                                                  AgentBackendId.opencode,
                                            ),
                                            onSendNow: _sendQueueItemNow,
                                            onCancel: _cancelQueueItem,
                                            onRetry: _retryQueueItem,
                                          );
                                        }
                                        index -= queueItems.length;
                                        if (pendingIndicator == 1 &&
                                            index == 0) {
                                          return const ActivityIndicatorRow(
                                            key: ValueKey('pending-activity'),
                                          );
                                        }
                                        index -= pendingIndicator;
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
                                  pending: pendingReplies.items,
                                  onRetryPending: (id) =>
                                      unawaited(_retryPendingReply(id)),
                                  enabled: true,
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
                                          Positioned(
                                            bottom: 2,
                                            left: 2,
                                            child: CupertinoButton(
                                              key: ValueKey(
                                                'edit-image-$index',
                                              ),
                                              padding: const EdgeInsets.all(3),
                                              minimumSize: const Size(26, 26),
                                              color: Colors.black54,
                                              borderRadius:
                                                  BorderRadius.circular(13),
                                              onPressed: () =>
                                                  _editImage(image),
                                              child: const Icon(
                                                Icons.edit_rounded,
                                                size: 14,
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
                              Builder(
                                builder: (context) {
                                  final allCommands = ref
                                      .watch(
                                        _slashCommandsProvider((
                                          serverId: widget.serverId,
                                          backend: widget.lane.backend.name,
                                          directory: widget.lane.directory,
                                        )),
                                      )
                                      .maybeWhen(
                                        data: (items) => items,
                                        orElse: () => defaultSlashCommandsFor(
                                          widget.lane.backend.name,
                                        ),
                                      );
                                  final matches = filterSlashCommands(
                                    allCommands,
                                    _text.text,
                                  );
                                  if (matches.isEmpty) {
                                    return const SizedBox.shrink();
                                  }
                                  return Padding(
                                    key: const ValueKey('chat-command-hints'),
                                    padding: const EdgeInsets.only(bottom: 6),
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxHeight: 200,
                                      ),
                                      child: Container(
                                        width: double.infinity,
                                        decoration: BoxDecoration(
                                          color: IosColors.resolve(
                                            IosColors.cell,
                                            context,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          border: Border.all(
                                            color: IosColors.resolve(
                                              IosColors.separator,
                                              context,
                                            ),
                                            width: 0.5,
                                          ),
                                        ),
                                        child: ListView.separated(
                                          shrinkWrap: true,
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 4,
                                          ),
                                          itemCount: matches.length,
                                          separatorBuilder: (_, _) => Divider(
                                            height: 0.5,
                                            color: IosColors.resolve(
                                              IosColors.separator,
                                              context,
                                            ),
                                          ),
                                          itemBuilder: (context, index) {
                                            final item = matches[index];
                                            final insertText =
                                                item.command == '/clear'
                                                ? item.command
                                                : '${item.command} ';
                                            return InkWell(
                                              key: ValueKey(
                                                'chat-command-${item.command}',
                                              ),
                                              onTap: () {
                                                _text.text = insertText;
                                                _text.selection =
                                                    TextSelection.collapsed(
                                                      offset: insertText.length,
                                                    );
                                                ref
                                                    .read(
                                                      chatPreferencesProvider(
                                                        _key,
                                                      ).notifier,
                                                    )
                                                    .draft(insertText);
                                                _inputFocus.requestFocus();
                                                setState(() {});
                                              },
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 12,
                                                      vertical: 8,
                                                    ),
                                                child: Row(
                                                  children: [
                                                    Text(
                                                      item.command,
                                                      style: const TextStyle(
                                                        fontSize: 13,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                    ),
                                                    if (item.isSkill) ...[
                                                      const SizedBox(width: 6),
                                                      Container(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 5,
                                                              vertical: 1,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color: IosColors.resolve(
                                                            IosColors
                                                                .groupedBackground,
                                                            context,
                                                          ),
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                4,
                                                              ),
                                                        ),
                                                        child: const Text(
                                                          'skill',
                                                          style: TextStyle(
                                                            fontSize: 10,
                                                            fontWeight:
                                                                FontWeight.w500,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                    if (item
                                                        .description
                                                        .isNotEmpty) ...[
                                                      const SizedBox(width: 8),
                                                      Expanded(
                                                        child: Text(
                                                          item.description,
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 12,
                                                            color: IosColors.resolve(
                                                              IosColors
                                                                  .secondaryLabel,
                                                              context,
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            if (lanePorts.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: CupertinoButton(
                                    key: const ValueKey('chat-preview-chip'),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 5,
                                    ),
                                    minimumSize: const Size(0, 30),
                                    color: IosColors.resolve(
                                      IosColors.groupedBackground,
                                      context,
                                    ),
                                    borderRadius: BorderRadius.circular(14),
                                    onPressed: () {
                                      final sid = Uri.encodeQueryComponent(
                                        widget.lane.id,
                                      );
                                      final srv = Uri.encodeComponent(
                                        widget.serverId,
                                      );
                                      if (lanePorts.length == 1) {
                                        context.push(
                                          '/servers/$srv/ports/${lanePorts.first.port}?sessionId=$sid',
                                        );
                                      } else {
                                        context.push(
                                          '/servers/$srv/ports?sessionId=$sid',
                                        );
                                      }
                                    },
                                    child: Text(
                                      lanePorts.length == 1
                                          ? '🌐 :${lanePorts.first.port} Mở preview'
                                          : '🌐 ${lanePorts.length} cổng',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: IosColors.resolve(
                                          IosColors.accent,
                                          context,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (_speech.state.isListening)
                              VoiceListeningBar(
                                state: _speech.state,
                                onToggleLocale: () =>
                                    unawaited(_speech.toggleLocale()),
                                onCancel: () => unawaited(_speech.cancel()),
                                onStop: () => unawaited(_speech.stop()),
                              ),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                ChatComposerButton(
                                  label: 'Thêm nội dung',
                                  icon: Icons.add_rounded,
                                  busy: _pickingImage,
                                  onPressed:
                                      transferring ||
                                          outgoing != null ||
                                          _pickingImage
                                      ? null
                                      : () => unawaited(
                                          _addContent(
                                            canAttachImage: canAttachImage,
                                            imageInputReason: imageInputReason,
                                          ),
                                        ),
                                ),
                                ChatComposerButton(
                                  key: const ValueKey('chat-voice-button'),
                                  label: _speech.state.isListening
                                      ? 'Dừng nhập giọng nói'
                                      : 'Nhập bằng giọng nói',
                                  icon: _speech.state.isListening
                                      ? Icons.mic_rounded
                                      : Icons.mic_none_rounded,
                                  onPressed:
                                      !capabilities.prompt ||
                                          state.externalReadOnly ||
                                          transferring ||
                                          outgoing != null
                                      ? null
                                      : _toggleVoice,
                                ),
                                Expanded(
                                  child: TextField(
                                    key: const ValueKey('chat-input'),
                                    focusNode: _inputFocus,
                                    controller: _text,
                                    keyboardType: TextInputType.multiline,
                                    textInputAction: TextInputAction.newline,
                                    enabled:
                                        capabilities.prompt &&
                                        !state.externalReadOnly &&
                                        !transferring &&
                                        outgoing == null,
                                    minLines: 1,
                                    maxLines: constraints.maxHeight < 220
                                        ? 4
                                        : 8,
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
                                if (capabilities.prompt &&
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
                                if ((state.busy ||
                                        state.thinking ||
                                        state.sessionState ==
                                            AgentSessionState.running) &&
                                    (capabilities.interrupt || queueRoute))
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
                                    label: 'Dừng agent (Esc)',
                                  ),
                                if (!(state.busy && capabilities.interrupt))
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
        capabilities.hasQueueEndpoint &&
        (state.liveOnTerminal ||
            queueItems.any(
              (item) =>
                  item.state.pending ||
                  item.state == TerminalQueueItemState.unknown,
            ));
    final queueInterval = queueItems.any((item) => item.state.pending)
        ? const Duration(seconds: 1)
        : queueItems.any(
            (item) =>
                item.state == TerminalQueueItemState.unknown &&
                DateTime.now().difference(item.createdAt) <
                    const Duration(minutes: 1),
          )
        ? const Duration(seconds: 5)
        : const Duration(seconds: 30);
    return SessionPolling(
      interval: queueInterval,
      enabled: queuePolling,
      onPoll: () async {
        await ref
            .read(terminalQueueControllerProvider(_queueKey).notifier)
            .refresh(silent: true, messages: state.messages);
        return mounted &&
            ref.read(terminalQueueControllerProvider(_queueKey)).error == null;
      },
      child: SessionPolling(
        interval: const Duration(seconds: 45),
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

enum _ImagePickSource { gallery, camera, clipboard }

ProviderModelInfo? _estimatedContextModel(
  AgentBackendId backend,
  String? modelId,
) {
  final normalized = (modelId ?? '').toLowerCase();
  final int limit;
  if (normalized.contains('1m')) {
    limit = 1000000;
  } else if (backend == AgentBackendId.antigravity ||
      normalized.contains('gemini')) {
    limit = 1000000;
  } else if (backend == AgentBackendId.claude ||
      normalized.contains('claude')) {
    limit = 200000;
  } else if (backend == AgentBackendId.codex ||
      normalized.contains('gpt') ||
      normalized.contains('codex') ||
      normalized.startsWith('o3') ||
      normalized.startsWith('o4')) {
    limit = 200000;
  } else {
    return null;
  }
  final id = modelId ?? backend.name;
  return ProviderModelInfo(id: id, name: id, contextLimit: limit);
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

/// Bridges the open chat to the app-held opencode queue.
class _ChatQueueHost implements LocalQueueHost {
  _ChatQueueHost(this._screen);
  final _ChatScreenState _screen;

  ChatController get _chat => _screen._controller;
  ChatState get _state =>
      _screen.ref.read(chatControllerProvider(_screen._key));

  @override
  bool get idle {
    if (!_screen.mounted) return false;
    final state = _state;
    final outboxBusy = _screen.ref
        .read(outboxControllerProvider(_screen.widget.serverId))
        .items
        .any(
          (item) =>
              item.sessionId == _screen.widget.lane.id &&
              (item.status == OutboxStatus.queued ||
                  item.status == OutboxStatus.uploading ||
                  item.status == OutboxStatus.sending),
        );
    return state.connected &&
        !state.synchronizing &&
        !state.busy &&
        !state.thinking &&
        state.sessionState != AgentSessionState.running &&
        state.sessionState != AgentSessionState.waiting &&
        state.requests.isEmpty &&
        !outboxBusy;
  }

  @override
  Future<bool> send(
    String text, {
    List<Map<String, dynamic>> attachments = const [],
    String? model,
    required void Function() onPersisted,
  }) => _chat.send(
    text,
    attachments: [
      for (final json in attachments) ChatImageAttachment.fromJson(json),
    ],
    onPersisted: onPersisted,
  );

  @override
  Future<void> abort() => _chat.stop();
}
