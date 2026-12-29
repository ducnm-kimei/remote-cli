import '../../core/opencode/chat_models.dart';
import '../../core/opencode/orphan_question.dart';
import '../../core/agents/session_classification.dart';
import '../progress/progress_state.dart';
import 'agent_timeline.dart';

typedef ChatKey = ({String serverId, String sessionId});

class ChatState {
  ChatState({
    required this.sessionId,
    List<ChatMessage> messages = const [],
    List<ChatRequest> requests = const [],
    Map<String, String> replying = const {},
    List<Map<String, dynamic>> todos = const [],
    List<ProgressEntry> progressEntries = const [],
    this.status = 'idle',
    this.statusMessage,
    this.loading = false,
    this.loadingOlder = false,
    this.hasOlderMessages = false,
    this.olderCursor,
    this.connected = false,
    this.synchronizing = false,
    this.retrying = false,
    this.resumeBlocked = false,
    this.recoveryPromptIds = const {},
    this.liveOnTerminal = false,
    this.liveKind,
    this.sessionState,
    this.waitingFor,
    this.requestNotice,
    this.stopping = false,
    this.compacting = false,
    this.error,
    this.sessionError,
    this.authRequired = false,
    this.options = const ChatOptions(),
    this.sessionModel,
    this.revision = 0,
    this.answeredOrphans = const {},
    Map<String, PartAddress> requestAnchors = const {},
    Map<ProgressEntry, PartAddress> progressAnchors = const {},
    AgentTimeline? agentTimeline,
    // False only when copyWith reuses the already-frozen list, preserving its
    // identity for memoized projections.
    bool freezeMessages = true,
  }) : messages = freezeMessages ? List.unmodifiable(messages) : messages,
       requests = List.unmodifiable(
         syncOrphanQuestions(
           requests,
           messages,
           sessionId: sessionId,
           holderAlive:
               status == 'busy' || status == 'retry' || liveKind == 'headless',
           answered: answeredOrphans,
         ),
       ),
       replying = Map.unmodifiable(replying),
       todos = List.unmodifiable(todos),
       progressEntries = List.unmodifiable(progressEntries),
       requestAnchors = Map.unmodifiable(requestAnchors),
       progressAnchors = Map.unmodifiable(progressAnchors),
       agentTimeline =
           agentTimeline ??
           AgentTimeline.build(
             messages,
             requests: syncOrphanQuestions(
               requests,
               messages,
               sessionId: sessionId,
               holderAlive:
                   status == 'busy' ||
                   status == 'retry' ||
                   liveKind == 'headless',
               answered: answeredOrphans,
             ),
             progressEntries: progressEntries,
             requestAnchors: requestAnchors,
             progressAnchors: progressAnchors,
           );

  final String sessionId;
  final List<ChatMessage> messages;
  // Arrival order. The UI reverses this so the oldest request is nearest the composer.
  final List<ChatRequest> requests;
  final Map<String, String> replying;
  final List<Map<String, dynamic>> todos;
  final List<ProgressEntry> progressEntries;
  ProgressSnapshot get progress => ProgressSnapshot.fromJson(todos);
  List<Object> get timeline => progressTimeline(messages, progressEntries);
  final AgentTimeline agentTimeline;
  final Map<String, PartAddress> requestAnchors;
  final Map<ProgressEntry, PartAddress> progressAnchors;
  final String status;
  final String? statusMessage;
  final bool loading;
  final bool loadingOlder;
  final bool hasOlderMessages;
  final String? olderCursor;
  final bool connected;
  final bool synchronizing;

  /// A connection failure is being retried; nothing for the user to read.
  final bool retrying;
  final bool resumeBlocked;
  final Set<String> recoveryPromptIds;
  final bool liveOnTerminal;
  final String? liveKind;
  final AgentSessionState? sessionState;
  bool get externalReadOnly =>
      sessionId.startsWith('codex:') && (liveOnTerminal || liveKind != null);
  bool get terminalBusy =>
      externalReadOnly ||
      sessionId.startsWith('claude:') &&
          liveOnTerminal &&
          liveKind != 'headless' &&
          (sessionState == AgentSessionState.running ||
              sessionState == AgentSessionState.waiting);
  final String? waitingFor;
  final String? requestNotice;
  bool get canReply => connected && !synchronizing && !stopping && !compacting;
  bool get active => connected && !synchronizing && busy;
  final bool stopping;
  final bool compacting;
  final String? error;
  final String? sessionError;
  final bool authRequired;
  final ChatOptions options;
  final String? sessionModel;
  final int revision;

  /// Task 187: orphan question cards the user already answered or skipped.
  final Set<String> answeredOrphans;

  ChatModel? get sessionChatModel {
    final id = sessionModel;
    if (id == null || id.isEmpty) return null;
    return options.models
            .where((model) => model.id == id || model.modelId == id)
            .firstOrNull ??
        ChatModel(providerId: '', modelId: id);
  }

  bool get busy => status == 'busy' || status == 'retry';

  bool get thinking {
    if (!active) return false;
    // A worker progress card is not part of the conversation turn.
    final latest = messages
        .where((m) => !m.parts.any((p) => p.type == 'workerTask'))
        .lastOrNull;
    if (latest == null || latest.info.role != 'assistant') return true;
    if (latest.info.error != null) return false;
    if (latest.info.completedAt == null) return true;

    // Completion closes a model message, not necessarily the whole turn. A
    // tool-calls step remains busy while tools run and the next message starts.
    final finishReason = latest.parts
        .where((part) => part.type == 'step-finish')
        .lastOrNull
        ?.data['reason'];
    if (finishReason != null) {
      return !const {
        'stop',
        'length',
        'content-filter',
        'error',
        'other',
      }.contains(finishReason);
    }

    // Without a finish reason, only a completed text reply without tools is
    // evidence of a final answer. Reasoning/tool-only steps wait for idle/error.
    return latest.parts.any((part) => part.type == 'tool') ||
        !latest.parts.any(
          (part) =>
              part.type == 'text' &&
              part.text.trim().isNotEmpty &&
              !part.partialFields.contains('text'),
        );
  }

  MessageInfo? get lastAssistant => messages
      .where((message) => message.info.role == 'assistant')
      .lastOrNull
      ?.info;

  ChatModel? get lastModel => messages.reversed
      .where((message) => message.info.model != null)
      .firstOrNull
      ?.info
      .model;

  String? get lastAgent => messages.reversed
      .where((message) => message.info.agent != null)
      .firstOrNull
      ?.info
      .agent;

  static bool _holderAlive(String status, String? liveKind) =>
      status == 'busy' || status == 'retry' || liveKind == 'headless';

  static bool _sameRequests(List<ChatRequest> a, List<ChatRequest> b) =>
      a.length == b.length && a.indexed.every((e) => identical(e.$2, b[e.$1]));

  ChatState copyWith({
    List<ChatMessage>? messages,
    List<ChatRequest>? requests,
    Map<String, String>? replying,
    List<Map<String, dynamic>>? todos,
    List<ProgressEntry>? progressEntries,
    String? status,
    String? statusMessage,
    bool? loading,
    bool? loadingOlder,
    bool? hasOlderMessages,
    String? olderCursor,
    bool clearOlderCursor = false,
    bool? connected,
    bool? synchronizing,
    bool? retrying,
    bool? resumeBlocked,
    Set<String>? recoveryPromptIds,
    bool? liveOnTerminal,
    String? liveKind,
    AgentSessionState? sessionState,
    bool clearLiveKind = false,
    String? waitingFor,
    bool clearWaitingFor = false,
    String? requestNotice,
    bool? stopping,
    bool? compacting,
    String? error,
    String? sessionError,
    bool? authRequired,
    ChatOptions? options,
    String? sessionModel,
    bool clearSessionModel = false,
    int? revision,
    Set<String>? answeredOrphans,
    bool clearError = false,
    bool clearSessionError = false,
    bool clearStatusMessage = false,
    Map<String, PartAddress>? requestAnchors,
    Map<ProgressEntry, PartAddress>? progressAnchors,
    AgentTimeline? agentTimeline,
  }) => ChatState(
    sessionId: sessionId,
    messages: messages ?? this.messages,
    freezeMessages: messages != null,
    requests: requests ?? this.requests,
    replying: replying ?? this.replying,
    todos: todos ?? this.todos,
    progressEntries: progressEntries ?? this.progressEntries,
    status: status ?? this.status,
    statusMessage: clearStatusMessage
        ? null
        : statusMessage ?? this.statusMessage,
    loading: loading ?? this.loading,
    loadingOlder: loadingOlder ?? this.loadingOlder,
    hasOlderMessages: hasOlderMessages ?? this.hasOlderMessages,
    olderCursor: clearOlderCursor ? null : olderCursor ?? this.olderCursor,
    connected: connected ?? this.connected,
    synchronizing: synchronizing ?? this.synchronizing,
    retrying: retrying ?? this.retrying,
    resumeBlocked: resumeBlocked ?? this.resumeBlocked,
    recoveryPromptIds: recoveryPromptIds ?? this.recoveryPromptIds,
    liveOnTerminal: liveOnTerminal ?? this.liveOnTerminal,
    liveKind: clearLiveKind ? null : liveKind ?? this.liveKind,
    sessionState: sessionState ?? this.sessionState,
    waitingFor: clearWaitingFor ? null : waitingFor ?? this.waitingFor,
    requestNotice: requestNotice ?? this.requestNotice,
    stopping: stopping ?? this.stopping,
    compacting: compacting ?? this.compacting,
    error: clearError ? null : error ?? this.error,
    sessionError: clearSessionError ? null : sessionError ?? this.sessionError,
    authRequired: authRequired ?? this.authRequired,
    options: options ?? this.options,
    sessionModel: clearSessionModel ? null : sessionModel ?? this.sessionModel,
    revision: revision ?? this.revision,
    answeredOrphans: answeredOrphans ?? this.answeredOrphans,
    requestAnchors: requestAnchors ?? this.requestAnchors,
    progressAnchors: progressAnchors ?? this.progressAnchors,
    agentTimeline:
        agentTimeline ??
        (messages == null &&
                requests == null &&
                _sameRequests(
                  syncOrphanQuestions(
                    this.requests,
                    this.messages,
                    sessionId: sessionId,
                    holderAlive: _holderAlive(
                      status ?? this.status,
                      clearLiveKind ? null : liveKind ?? this.liveKind,
                    ),
                    answered: answeredOrphans ?? this.answeredOrphans,
                  ),
                  this.requests,
                ) &&
                progressEntries == null &&
                requestAnchors == null &&
                progressAnchors == null
            ? this.agentTimeline
            : null),
  );
}
