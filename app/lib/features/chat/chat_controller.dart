import 'dart:async';
import 'dart:math';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/outbox/outbox_controller.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/agents/cli_login.dart' show CliLoginPhase;
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/connection/history_client.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/opencode_diagnostics.dart';
import '../../core/opencode/opencode_v2_client.dart';
import '../../core/opencode/orphan_question.dart';
import '../../core/opencode/request_failure.dart';
import '../../core/storage/pending_reply_store.dart';
import '../lanes/bridge_connection_provider.dart';
import '../lanes/lanes_controller.dart';
import '../handoff/handoff_controller.dart';
import '../handoff/handoff_repository.dart';
import '../progress/progress_state.dart';
import 'chat_reducer.dart';
import 'chat_state.dart';
import 'pending_reply_controller.dart';
import 'permission_automation_policy.dart';
import 'session_automation.dart';

class ChatPreferences {
  const ChatPreferences({
    this.draft = '',
    this.model,
    this.agent,
    this.attachments = const [],
  });
  final String draft;
  final ChatModel? model;
  final String? agent;
  final List<ChatImageAttachment> attachments;
}

final chatPreferencesProvider =
    NotifierProvider.family<
      ChatPreferencesController,
      ChatPreferences,
      ChatKey
    >(ChatPreferencesController.new);

class ChatPreferencesController extends Notifier<ChatPreferences> {
  ChatPreferencesController(this.key);
  final ChatKey key;
  @override
  ChatPreferences build() => const ChatPreferences();
  void draft(String value) => state = ChatPreferences(
    draft: value,
    model: state.model,
    agent: state.agent,
    attachments: state.attachments,
  );
  void attachments(List<ChatImageAttachment> value) => state = ChatPreferences(
    draft: state.draft,
    model: state.model,
    agent: state.agent,
    attachments: value,
  );
  void clearSentAttachments(List<ChatImageAttachment> sent) => attachments([
    for (final attachment in state.attachments)
      if (!sent.contains(attachment)) attachment,
  ]);
  void clearSentDraft(String sentDraft) {
    if (ref.mounted && state.draft == sentDraft) draft('');
  }

  void model(ChatModel value) => state = ChatPreferences(
    draft: state.draft,
    model: value,
    agent: state.agent,
    attachments: state.attachments,
  );
  void clearModel() => state = ChatPreferences(
    draft: state.draft,
    agent: state.agent,
    attachments: state.attachments,
  );
  void agent(String value) => state = ChatPreferences(
    draft: state.draft,
    model: state.model,
    agent: value,
    attachments: state.attachments,
  );
}

final chatControllerProvider = NotifierProvider.autoDispose
    .family<ChatController, ChatState, ChatKey>(ChatController.new);

class _HistoryOperation {
  final completion = Completer<void>();
  final events = <OpencodeEvent>[];
  Future<void> get done => completion.future;
}

class ChatController extends Notifier<ChatState> {
  ChatController(this.key);
  final ChatKey key;
  OpencodeClient? _client;
  String _directory = '';
  int _generation = 0;
  _HistoryOperation? _refreshing;
  Completer<void>? _olderPending;
  bool _refreshAgain = false;
  bool _historyInitialized = false;
  bool _repairGap = false;
  Set<String>? _gapBoundaryIds;
  bool _containsImagePrompt = false;
  int _historyLimit = 20;
  final _seenCursors = <String>{};
  final _failures = <String, OpencodeRequestFailure>{};
  final _unanchoredMessages = <String>{};
  Future<void>? _optionsLoading;
  String? _outboxError;
  SessionAutomationController get _automation =>
      ref.read(sessionAutomationProvider(key).notifier);
  Timer? _pendingPoll;
  final _replyTimers = <String, Timer>{};
  bool _sseHealthy = true;
  int _sseEpoch = 0;
  String? _streamError;
  Timer? _readRetry;
  int _readRetries = 0;
  static const _retryDelays = [1, 2, 5, 10, 30];
  final _sends = <String, Future<bool>>{};
  int _stopRevision = 0;

  @override
  ChatState build() {
    final lanes = ref.read(lanesControllerProvider(key.serverId).notifier);
    ref.read(sessionAutomationHubProvider).attachServer(key.serverId);
    ref.listen(sessionAutomationProvider(key), (_, next) {
      state = _withAutomation(state, next);
    });
    _directory =
        ref
            .read(lanesControllerProvider(key.serverId))
            .lanes[key.sessionId]
            ?.directory ??
        '';
    ref.listen(lanesControllerProvider(key.serverId), (_, next) {
      final directory = next.lanes[key.sessionId]?.directory ?? '';
      if (directory.isNotEmpty && directory != _directory) {
        _directory = directory;
        _generation++;
        _refreshing = null;
        _olderPending = null;
        _historyInitialized = false;
        _historyLimit = 20;
        _seenCursors.clear();
        _failures.clear();
        _unanchoredMessages.clear();
        _optionsLoading = null;
        scheduleMicrotask(() {
          if (ref.mounted) unawaited(reload());
        });
      }
    });
    ref.listen(
      laneClientProvider(key.serverId),
      (_, client) => _setClient(client),
    );
    ref.listen(
      lanesControllerProvider(key.serverId)
          .select((state) => state.lanes[key.sessionId]?.model),
      (_, model) {
        final next =
            (key.sessionId.startsWith('claude:') ||
                key.sessionId.startsWith('antigravity:'))
            ? model
            : null;
        if (!ref.mounted || next == state.sessionModel) return;
        state = state.copyWith(
          sessionModel: next,
          clearSessionModel: next == null,
        );
      },
    );
    final subscription = lanes.events.listen(_onEvent);
    final repliesSubscription = ref
        .read(pendingReplyControllerProvider(key).notifier)
        .settled
        .listen(_onReplySettled);
    _startPolling();
    ref.onCancel(_stopTimers);
    ref.onResume(_startPolling);
    ref.listen(outboxControllerProvider(key.serverId), (_, next) {
      _mergeOutbox(next);
    });
    ref.onDispose(() {
      _generation++;
      _stopTimers();
      unawaited(subscription.cancel());
      unawaited(repliesSubscription.cancel());
    });
    scheduleMicrotask(() {
      if (ref.mounted) _setClient(ref.read(laneClientProvider(key.serverId)));
    });
    final lane = ref
        .read(lanesControllerProvider(key.serverId))
        .lanes[key.sessionId];
    final backend = AgentBackendId.parse(key.sessionId.split(':').first);
    if (backend != null && backend != AgentBackendId.opencode) {
      ref.listen(
        cliAuthProvider(key.serverId).select((map) => map[backend]?.phase),
        (_, next) {
          if (next == CliLoginPhase.loggedIn && state.authRequired) {
            state = state.copyWith(authRequired: false);
          }
        },
      );
    }
    final outbox = ref.read(outboxControllerProvider(key.serverId));
    _containsImagePrompt =
        outbox.items.any(
          (item) =>
              item.sessionId == key.sessionId && item.attachments.isNotEmpty,
        ) ||
        outbox.confirmed.any(
          (message) =>
              message.info.sessionId == key.sessionId &&
              message.parts.any((part) => part.type == 'file'),
        );
    return ChatState(
      sessionId: key.sessionId,
      liveOnTerminal: lane?.liveOnTerminal ?? false,
      liveKind: lane?.liveKind,
      sessionState: lane?.sessionState,
      waitingFor: lane?.waitingFor,
      sessionModel:
          (lane?.backend == AgentBackendId.claude ||
              lane?.backend == AgentBackendId.antigravity)
          ? lane?.model
          : null,
      authRequired:
          backend != null &&
          backend != AgentBackendId.opencode &&
          ref.read(cliAuthProvider(key.serverId).notifier).needsLogin(backend),
      messages: _outboxMessages(outbox),
      progressEntries: [
        for (final notice in lane?.staleNotices ?? const [])
          ProgressEntry(text: notice.text, at: notice.at),
      ],
    );
  }

  List<ChatMessage> _outboxMessages(OutboxState outbox) => [
    for (final item in outbox.items)
      if (item.sessionId == key.sessionId)
        item.copyWith(lastError: _promptError(item)).message,
    ...outbox.confirmed.where(
      (message) => message.info.sessionId == key.sessionId,
    ),
  ];

  String? _promptError(OutboxItem item) => item.lastError == null
      ? null
      : (_client is BridgeSessionClient
                ? (_client as BridgeSessionClient).promptError(item.messageId)
                : null) ??
            item.lastError;

  void _startPolling() {
    _pendingPoll?.cancel();
    _pendingPoll = Timer.periodic(const Duration(seconds: 5), (_) {
      if (ref.mounted &&
          _client != null &&
          state.connected &&
          state.liveKind != 'headless') {
        final liveTerminalActive =
            state.liveOnTerminal &&
            (state.busy ||
                state.sessionState == AgentSessionState.running ||
                !_sseHealthy);
        final standardActive =
            !state.liveOnTerminal &&
            (state.busy || state.requests.isNotEmpty || state.synchronizing);
        if (liveTerminalActive || standardActive) {
          unawaited(
            refresh(
              silent: true,
              recentLimit: liveTerminalActive ? 10 : 5,
              includeHistory:
                  liveTerminalActive ||
                  (!_sseHealthy && !_failures.containsKey(_messageEndpoint)),
            ),
          );
        }
      }
    });
  }

  void _stopTimers() {
    _stopReadRetry();
    _pendingPoll?.cancel();
    for (final timer in _replyTimers.values) {
      timer.cancel();
    }
    _replyTimers.clear();
  }

  void _mergeOutbox(OutboxState outbox) {
    if (!ref.mounted) return;
    if (outbox.items.any(
          (item) =>
              item.sessionId == key.sessionId && item.attachments.isNotEmpty,
        ) ||
        outbox.confirmed.any(
          (message) =>
              message.info.sessionId == key.sessionId &&
              message.parts.any((part) => part.type == 'file'),
        )) {
      _containsImagePrompt = true;
    }
    final failedItem = outbox.items
        .where(
          (item) => item.sessionId == key.sessionId && item.lastError != null,
        )
        .lastOrNull;
    final failure = failedItem == null ? null : _promptError(failedItem);
    final previousError = _outboxError;
    _outboxError = outbox.storageError ?? failure;
    state = state.copyWith(
      messages: mergeChatMessages(_outboxMessages(outbox), [
        for (final message in state.messages)
          if (message.delivery == MessageDelivery.confirmed) message,
      ]),
      revision: state.revision + 1,
      error: _outboxError,
      clearError:
          _outboxError == null &&
          previousError != null &&
          state.error == previousError,
    );
    if (_outboxError != null &&
        _outboxError != previousError &&
        _client is BridgeSessionClient &&
        state.connected) {
      unawaited(refresh());
    }
  }

  void _setClient(OpencodeClient? client) {
    client = sessionClient(client, key.sessionId);
    if (identical(_client, client)) return;
    _client = client;
    _automation.setConnected(false);
    _generation++;
    _refreshing = null;
    _olderPending = null;
    _refreshAgain = false;
    _optionsLoading = null;
    _historyInitialized = false;
    // A replacement transport invalidates read failures from the old tunnel;
    // the lane reload below re-reads every endpoint. Without this, a raw
    // "GET /session/{id}/message: mất kết nối HTTP" would stay on screen for
    // the whole reconnect window even though recovery is already underway.
    _failures.clear();
    _stopReadRetry();
    state = state.copyWith(
      retrying: false,
      connected: client != null,
      synchronizing: client != null,
      loading: false,
      loadingOlder: false,
      error: _outboxError,
      clearError: _outboxError == null,
    );
    state = state.copyWith(replying: {}, stopping: false, compacting: false);
    if (client is BridgeSessionClient) {
      final failure = client.authFailure(key.sessionId);
      if (failure != null) {
        state = state.copyWith(authRequired: true);
        ref
            .read(cliAuthProvider(key.serverId).notifier)
            .requireLogin(client.backend, evidence: failure.id);
      }
    }
    if (client != null) {
      unawaited(refresh());
      _optionsLoading = _loadOptions(client, _generation);
    }
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  Future<void> _loadOptions(OpencodeClient client, int generation) async {
    if (_directory.isEmpty) return;
    await _readPart(
      client,
      generation,
      'GET /config/providers, /agent, /config',
      () => client.chatOptions(directory: _directory),
      (options) {
        state = state.copyWith(options: options);
      },
    );
  }

  void _onEvent(OpencodeEvent event) {
    if (!ref.mounted) return;
    final sharedClient = ref.read(laneClientProvider(key.serverId));
    if (sharedClient is MultiAgentClient) {
      sharedClient.observeOpenCodeEvent(event);
    }
    if (event.type.startsWith('backend.')) {
      final backend = backendForSession(key.sessionId);
      final source = event.properties['backend'];
      if (source !=
          (backend == AgentBackendId.opencode ? 'opencode' : 'rc-bridge')) {
        return;
      }
      if (event.type == 'backend.disconnected') {
        _rememberGapBoundary();
        _sseEpoch++;
        _sseHealthy = false;
        state = state.copyWith(synchronizing: true);
        _streamError =
            '${backend.label}: luồng sự kiện bị gián đoạn. Đang thử lại…';
        _automation.setConnected(false);
        _showReadFailures();
      } else if (event.type == 'backend.connected') {
        final hadGap = !_sseHealthy;
        _sseEpoch++;
        _sseHealthy = true;
        if (hadGap) state = state.copyWith(synchronizing: true);
        _streamError = null;
        _showReadFailures();
        if (hadGap) {
          _historyInitialized = false;
          _repairGap = true;
        }
        if (_refreshing != null) {
          _refreshAgain = true;
        } else {
          unawaited(refresh(silent: true));
        }
      }
      return;
    }
    if (event.type == 'reconnecting') {
      _rememberGapBoundary();
      _disconnected();
    } else if (event.type == 'server.connected' ||
        event.type == 'reconnected') {
      state = state.copyWith(connected: _client != null, synchronizing: true);
      _automation.setConnected(false);
      // Start from the newest cursor after an SSE gap, including when a live
      // event already overlaps that page but intervening history is missing.
      _historyInitialized = false;
      _repairGap = true;
      if (_refreshing != null) {
        _refreshAgain = true;
      } else {
        unawaited(refresh(silent: true));
      }
    } else if (event.type == 'options.updated' && _client != null) {
      _optionsLoading = _loadOptions(_client!, _generation);
    } else if (event.sessionID == key.sessionId) {
      if (event.type == 'permission.asked' &&
          _automation.wasCancelled(jsonString(event.properties['id']) ?? '')) {
        return;
      }
      if (event.type == 'session.updated' && _client is OpencodeV2Client) {
        final info = jsonObject(event.properties['info']);
        if (info['model'] is Map) {
          ref
              .read(chatPreferencesProvider(key).notifier)
              .model(ChatModel.fromJson(jsonObject(info['model'])));
        }
        if (info['agent'] is String) {
          ref
              .read(chatPreferencesProvider(key).notifier)
              .agent(info['agent'] as String);
        }
      }
      if (event.type == 'session.updated' &&
          _client is BridgeSessionClient &&
          (key.sessionId.startsWith('claude:') ||
              key.sessionId.startsWith('antigravity:'))) {
        final info = jsonObject(event.properties['info']);
        if (info.containsKey('model')) {
          final model = jsonString(info['model']);
          state = state.copyWith(
            sessionModel: model,
            clearSessionModel: model == null,
          );
        }
      }
      if (event.type == 'message.refresh') {
        if (_refreshing != null) {
          _refreshAgain = true;
        } else {
          unawaited(refresh(silent: true));
        }
        return;
      }
      final wasBusy = state.busy;
      _refreshing?.events.add(event);
      if (event.type == 'permission.asked') {
        _automation.observe(
          PermissionRequest.fromJson(event.properties),
          _directory,
        );
      } else if (event.type == 'permission.replied') {
        _automation.resolve(
          jsonString(event.properties['requestID']) ??
              jsonString(event.properties['id']) ??
              '',
          automaticLabel: event.properties['automatic'] == true
              ? event.properties['label'] as String? ?? 'công cụ'
              : null,
        );
      }
      final automation = ref.read(sessionAutomationProvider(key));
      final automaticRequest =
          event.type == 'permission.asked' &&
          const {
            AutoPermissionStatus.reserved,
            AutoPermissionStatus.approved,
          }.contains(automation.attempts[event.properties['id']]?.status);
      // Hidden automatic requests have no transcript row or scroll revision.
      final updated = automaticRequest ? state : apply(state, event);
      state =
          event.type.startsWith('permission.') ||
              event.type.startsWith('question.')
          ? _withAutomation(updated, ref.read(sessionAutomationProvider(key)))
          : updated;
      if (const {
        'permission.replied',
        'question.replied',
        'question.rejected',
      }.contains(event.type)) {
        final id = event.properties['requestID'] ?? event.properties['id'];
        _replyTimers.remove(id)?.cancel();
        if (id is String) {
          unawaited(
            ref.read(pendingReplyControllerProvider(key).notifier).forget(id),
          );
        }
      }
      if (event.type == 'message.updated') {
        final info = MessageInfo.fromJson(jsonObject(event.properties['info']));
        _trace('message.confirmed', messageId: info.id, model: info.model);
      } else if (event.type == 'session.error') {
        if (state.authRequired) {
          final backend = AgentBackendId.parse(key.sessionId.split(':').first);
          if (backend != null && backend != AgentBackendId.opencode) {
            ref
                .read(cliAuthProvider(key.serverId).notifier)
                .requireLogin(
                  backend,
                  evidence: event.properties['authEventId'] as String?,
                );
          }
        }
        final status = opencodeErrorStatus(event.properties['error']);
        _trace(
          providerUnauthorized(event.properties['error'])
              ? 'model.unauthorized'
              : 'model.error',
          endpoint: 'SSE session.error',
          model: state.lastModel,
          failure: OpencodeRequestFailure(
            endpoint: 'SSE session.error',
            kind: 'model',
            attempts: 1,
            statusCode: status,
          ),
        );
      }
      // An authoritative final snapshot also closes any overlap between a
      // reconnect snapshot and deltas that were already in flight.
      if (wasBusy &&
          !state.busy &&
          (event.type == 'session.status' || event.type == 'session.idle')) {
        if (_refreshing != null) {
          _refreshAgain = true;
        } else {
          unawaited(refresh());
        }
      }
    }
  }

  Future<void> refresh({
    bool silent = false,
    int? recentLimit,
    bool includeHistory = true,
  }) {
    if (_refreshing case final operation?) return operation.done;
    final client = _client;
    if (client == null || _directory.isEmpty) return Future.value();
    final generation = _generation;
    final before = state;
    final sseEpoch = _sseEpoch;
    final stopRevision = _stopRevision;
    final directory = _directory;
    var permissionsSynced = false;
    var statusSynced = false;
    return _runHistoryOperation(generation, older: false, silent: silent, (
      buffer,
    ) async {
      // Commit each endpoint independently, even while others are retrying.
      // A failure retains that endpoint's previous state and all live events.
      await Future.wait([
        if (includeHistory)
          _readPage(
            client,
            generation,
            directory,
            before,
            buffer,
            older: false,
            limit: recentLimit ?? 20,
          ),
        _readPart(
          client,
          generation,
          'GET /permission',
          () => client is OpencodeV2Client
              ? client.sessionPermissions(key.sessionId)
              : client.permissionRequests(directory: directory),
          (requests) {
            _applyRequests<PermissionRequest>(
              requests,
              buffer,
              authoritative: stopRevision == _stopRevision,
            );
            permissionsSynced = true;
          },
        ),
        _readPart(
          client,
          generation,
          'GET /question',
          () => client is OpencodeV2Client
              ? client.sessionForms(key.sessionId)
              : client.questionRequests(directory: directory),
          (requests) => _applyRequests<QuestionRequest>(requests, buffer),
        ),
        _readPart(
          client,
          generation,
          'GET /session/status',
          () async {
            if (client is BridgeSessionClient) {
              final session = await client.refreshSession(key.sessionId);
              if (_current(generation)) {
                state = state.copyWith(
                  resumeBlocked: session.needsRecovery,
                  clearSessionError:
                      state.resumeBlocked && !session.needsRecovery,
                  liveOnTerminal: session.liveOnTerminal ?? false,
                  liveKind: session.liveKind,
                  sessionState: session.state,
                  clearLiveKind: session.liveKind == null,
                  waitingFor: session.waitingFor,
                  clearWaitingFor: session.waitingFor == null,
                  sessionModel:
                      (key.sessionId.startsWith('claude:') ||
                          key.sessionId.startsWith('antigravity:'))
                      ? session.model
                      : null,
                  clearSessionModel:
                      (!key.sessionId.startsWith('claude:') &&
                          !key.sessionId.startsWith('antigravity:')) ||
                      session.model == null,
                );
                ref
                    .read(lanesControllerProvider(key.serverId).notifier)
                    .updateBridgeSession(client.normalizeSession(session));
              }
              return {
                key.sessionId: OpencodeSessionStatus(type: session.status.name),
              };
            }
            final statuses = await client.sessionStatus(directory: directory);
            final shared = ref.read(laneClientProvider(key.serverId));
            if (shared is MultiAgentClient &&
                key.sessionId.startsWith('ses_') &&
                (shared.bridge.processSignals ||
                    shared.bridge.scannedAt != null)) {
              try {
                final signal = await shared.bridge.session(key.sessionId);
                if (_current(generation)) {
                  state = state.copyWith(
                    liveKind: signal.liveKind,
                    clearLiveKind: signal.liveKind == null,
                    liveOnTerminal: signal.liveOnTerminal ?? false,
                  );
                }
                if (signal.liveKind == 'headless' ||
                    signal.liveOnTerminal == true) {
                  return {
                    ...statuses,
                    key.sessionId: const OpencodeSessionStatus(type: 'active'),
                  };
                }
              } catch (_) {
                // A bridge predating process discovery keeps native status.
              }
            }
            return statuses;
          },
          (statuses) {
            statusSynced = true;
            final shared = ref.read(laneClientProvider(key.serverId));
            if (shared is MultiAgentClient &&
                backendForSession(key.sessionId) == AgentBackendId.opencode) {
              shared.observeOpenCodeSnapshot(
                sessions: [
                  OpencodeSession(id: key.sessionId, directory: directory),
                ],
                statuses: {
                  key.sessionId:
                      statuses[key.sessionId] ??
                      const OpencodeSessionStatus(type: 'idle'),
                },
              );
            }
            final status = statuses[key.sessionId];
            var snapshot = state.copyWith(
              status: status?.type ?? 'idle',
              statusMessage: status?.message,
              clearStatusMessage: status?.message == null,
              clearSessionError: status?.type != 'error',
            );
            for (final event in buffer.where(
              (event) => event.type.startsWith('session.'),
            )) {
              snapshot = apply(snapshot, event);
            }
            state = snapshot;
          },
        ),
        if (client.supportsTodos)
          _readPart(
            client,
            generation,
            'GET /session/{id}/todo',
            () => client.todos(key.sessionId, directory: directory),
            (todos) {
              state = state.copyWith(
                todos: buffer.any((event) => event.todos != null)
                    ? state.todos
                    : todos.map((todo) => todo.toJson()).toList(),
              );
            },
          ),
      ]);
      if (_current(generation) &&
          state.connected &&
          _sseHealthy &&
          sseEpoch == _sseEpoch &&
          permissionsSynced &&
          statusSynced) {
        state = state.copyWith(synchronizing: false);
        _automation.setConnected(true);
        _automation.completeSynchronization();
      }
    });
  }

  String get _messageEndpoint => 'GET /session/{id}/message';

  Future<void> _readPage(
    OpencodeClient client,
    int generation,
    String directory,
    ChatState before,
    List<OpencodeEvent> buffer, {
    required bool older,
    String? cursor,
    int limit = 20,
  }) async {
    final reader = historyClient(client);
    final unanchored = {..._unanchoredMessages};
    await _readPart(
      reader,
      generation,
      _messageEndpoint,
      () async {
        var page = await reader.messagePage(
          key.sessionId,
          directory: directory,
          before: cursor,
          limit: limit,
        );
        if (older || !_repairGap || before.messages.isEmpty) return page;
        final known =
            _gapBoundaryIds ??
            before.messages.map((message) => message.info.id).toSet();
        final cursors = <String>{};
        var window = limit;
        var merged = page.messages;
        while (_current(generation) &&
            page.hasMore &&
            !page.messages.any((message) => known.contains(message.info.id))) {
          final next = page.nextCursor;
          if (next != null && !cursors.add(next)) {
            throw const FormatException('Cursor lặp lại.');
          }
          if (next == null) window += limit;
          page = await reader.messagePage(
            key.sessionId,
            directory: directory,
            before: next,
            limit: next == null ? window : limit,
          );
          final updated = mergeChatMessages(merged, page.messages);
          if (updated.length == merged.length && page.nextCursor == null) break;
          merged = updated;
        }
        return MessagePage(
          messages: merged,
          nextCursor: page.nextCursor,
          limit: page.limit,
        );
      },
      (page) {
        if (!older && _repairGap) {
          _repairGap = false;
          _gapBoundaryIds = null;
        }
        final shared = ref.read(laneClientProvider(key.serverId));
        if (!older &&
            shared is MultiAgentClient &&
            backendForSession(key.sessionId) == AgentBackendId.opencode) {
          shared.observeOpenCodeHistory(key.sessionId, page);
        }
        if (older) {
          if (cursor != null) _seenCursors.add(cursor);
          _historyLimit = limit;
        }
        _applyPage(
          page,
          before,
          buffer,
          older: older,
          onUnanchoredDelta: (id) {
            unanchored.add(id);
            _unanchoredMessages.add(id);
          },
        );
      },
      onFailure: () => state = older
          ? state.copyWith(loadingOlder: false)
          : state.copyWith(loading: false),
      history: true,
    );
    // Keep repairs in the same slot/buffer. Without offsets, deltas arriving
    // during a repair may still overlap GET. Allow one further confirmation,
    // then retain the ID for reload/reconnect instead of recursively refreshing.
    if (!_current(generation)) return;
    for (final id in unanchored) {
      final endpoint = 'GET /session/{id}/message/$id';
      for (var confirmation = 1; confirmation <= 2; confirmation++) {
        if (!_current(generation)) return;
        if (!state.messages.any((message) => message.info.id == id)) {
          _unanchoredMessages.remove(id);
          break;
        }
        final beforeRepair = state.copyWith(
          messages: [
            for (final message in state.messages)
              if (message.info.id == id)
                message.copyWith(
                  parts: [
                    for (final part in message.parts)
                      ChatPart(
                        part.data,
                        partialFields: {
                          for (final entry in part.data.entries)
                            if (entry.value is String) entry.key,
                        },
                      ),
                  ],
                )
              else
                message,
          ],
        );
        final eventOffset = buffer.length;
        var needsConfirmation = false;
        await _readPart(
          reader,
          generation,
          endpoint,
          () => reader.message(key.sessionId, id, directory: directory),
          (message) {
            state = _reconcileMessages(
              [message],
              beforeRepair,
              buffer.sublist(eventOffset),
              onUnanchoredDelta: (messageId) {
                _unanchoredMessages.add(messageId);
                if (messageId == id) needsConfirmation = true;
              },
            );
            ref
                .read(outboxControllerProvider(key.serverId).notifier)
                .confirmMessages([message]);
            if (!needsConfirmation) _unanchoredMessages.remove(id);
          },
          history: true,
        );
        if (!_current(generation) || !needsConfirmation) break;
        if (confirmation == 2) {
          final failure = OpencodeRequestFailure(
            endpoint: endpoint,
            kind: 'snapshot_overlap',
            attempts: confirmation,
          );
          _failures[endpoint] = failure;
          _trace('request.failed', endpoint: endpoint, failure: failure);
          _showReadFailures();
        }
      }
    }
  }

  Future<void> _readPart<T>(
    OpencodeClient client,
    int generation,
    String endpoint,
    Future<T> Function() read,
    void Function(T) commit, {
    void Function()? onFailure,
    bool history = false,
  }) async {
    final timeout = history && client is BridgeSessionClient
        ? historyReadTimeout
        : client.timeout;
    try {
      final result = await retryOpencodeRead(
        read,
        endpoint: endpoint,
        timeout: timeout,
        isCurrent: () => _current(generation),
      );
      if (!_current(generation)) return;
      commit(result);
      _failures.remove(endpoint);
    } catch (error) {
      if (!_current(generation)) return;
      final failure = error is OpencodeRequestFailure
          ? error
          : OpencodeRequestFailure.from(error, endpoint: endpoint);
      if (!history &&
          const {'timeout', 'socket', 'transport'}.contains(failure.kind)) {
        ref
            .read(connectionManagerProvider.notifier)
            .reportSseFailure(
              key.serverId,
              backend:
                  backendForSession(key.sessionId) == AgentBackendId.opencode
                  ? 'opencode'
                  : 'rc-bridge',
            );
      }
      if (_recovering) {
        // The tunnel is being replaced and the reconnect snapshot will re-read
        // this endpoint. Surfacing the raw transport failure now would only add
        // a misleading error banner on top of the reconnect indicator.
        onFailure?.call();
        _trace(
          'request.deferred',
          endpoint: failure.endpoint,
          failure: failure,
        );
        return;
      }
      _failures[endpoint] = failure;
      onFailure?.call();
      _trace('request.failed', endpoint: failure.endpoint, failure: failure);
    }
    if (!_current(generation)) return;
    _showReadFailures();
  }

  // A reconnect replaces the tunnel, so failures recorded against the old one
  // are stale: keep the existing messages but drop the error until the new
  // client's refresh either succeeds or fails again.
  bool get _recovering =>
      !state.connected ||
      ref.read(lanesControllerProvider(key.serverId)).reconnecting;

  void _disconnected() {
    _automation.setConnected(false);
    if (state.connected) {
      _generation++;
      _refreshing = null;
      _olderPending = null;
      _refreshAgain = false;
    }
    state = state.copyWith(
      connected: false,
      synchronizing: false,
      loading: false,
      loadingOlder: false,
      replying: {},
      stopping: false,
    );
    for (final timer in _replyTimers.values) {
      timer.cancel();
    }
    _replyTimers.clear();
    _discardReadFailures();
  }

  void _rememberGapBoundary() {
    _gapBoundaryIds ??= state.messages
        .where((message) => message.delivery == MessageDelivery.confirmed)
        .map((message) => message.info.id)
        .toSet();
  }

  void reconnect() {
    ref.read(connectionManagerProvider.notifier).retryNow(key.serverId);
    // SSH can be healthy while the bridge behind a CLI chat is gone.
    if (backendForSession(key.sessionId) != AgentBackendId.opencode) {
      ref.read(reviveBridgeProvider(key.serverId))();
    }
  }

  Future<void> recoverSession() async {
    final client = _requireClient();
    if (client is! BridgeSessionClient) return;
    await client.recoverSession(key.sessionId);
    if (!ref.mounted) return;
    state = state.copyWith(resumeBlocked: false, clearSessionError: true);
    await refresh();
  }

  void _discardReadFailures() {
    _failures.clear();
    _stopReadRetry();
    state = state.copyWith(
      retrying: false,
      error: _outboxError,
      clearError: _outboxError == null,
    );
  }

  void _showReadFailures() {
    if (_recovering) {
      _discardReadFailures();
      return;
    }
    // Connection trouble is retried quietly; anything else needs to be read.
    final readable = _failures.values.any((failure) => !_transient(failure))
        ? '${backendForSession(key.sessionId).label}: ${_failures.values.join(' ')} Bấm Thử lại để phục hồi.'
        : null;
    final retrying =
        readable == null && (_streamError != null || _failures.isNotEmpty);
    state = state.copyWith(
      retrying: retrying,
      error: readable ?? _outboxError,
      clearError: readable == null && _outboxError == null,
    );
    if (_failures.isEmpty) {
      _stopReadRetry();
    } else if (retrying) {
      _scheduleReadRetry();
    }
  }

  bool _transient(OpencodeRequestFailure failure) =>
      const {
        'timeout',
        'socket',
        'transport',
        'snapshot_overlap',
      }.contains(failure.kind) ||
      const {502, 503, 504}.contains(failure.statusCode);

  void _scheduleReadRetry() {
    if (_readRetry != null) return;
    final delay = _retryDelays[min(_readRetries, _retryDelays.length - 1)];
    _readRetry = Timer(Duration(seconds: delay), () async {
      _readRetries++;
      final generation = _generation;
      final options = _failures.keys.any((key) => key.contains('/config'));
      await refresh(silent: true);
      final client = _client;
      if (options && client != null && _current(generation)) {
        await _loadOptions(client, generation);
      }
      if (!_current(generation)) return;
      _readRetry = null;
      _showReadFailures();
    });
  }

  void _stopReadRetry() {
    _readRetry?.cancel();
    _readRetry = null;
    _readRetries = 0;
  }

  void _applyRequests<T extends ChatRequest>(
    List<T> requests,
    List<OpencodeEvent> buffer, {
    bool authoritative = true,
  }) {
    final pending = <String, ChatRequest>{
      for (final request in state.requests)
        if (request is! T) request.id: request,
      for (final request in requests)
        if (request.sessionId == key.sessionId) request.id: request,
    };
    var snapshot = state.copyWith(
      requests: [
        for (final old in state.requests)
          if (pending.containsKey(old.id)) pending.remove(old.id)!,
        ...pending.values,
      ],
    );
    for (final event in buffer.where(
      (event) => event.type.startsWith(
        T == PermissionRequest ? 'permission.' : 'question.',
      ),
    )) {
      snapshot = apply(snapshot, event);
    }
    if (T == PermissionRequest) {
      _automation.snapshot(
        snapshot.requests.whereType<PermissionRequest>().toList(),
        _directory,
        synchronized: false,
        authoritative: authoritative,
      );
    }
    final ended = state.requests.whereType<PermissionRequest>().any(
      (old) => !snapshot.requests.any((request) => request.id == old.id),
    );
    state = _withAutomation(
      snapshot.copyWith(
        requestNotice: ended ? 'Yêu cầu quyền đã kết thúc' : null,
        requestAnchors: {
          for (final entry in snapshot.requestAnchors.entries)
            if (snapshot.requests.any((r) => r.id == entry.key))
              entry.key: entry.value,
        },
        replying: {
          for (final entry in snapshot.replying.entries)
            if (snapshot.requests.any((r) => r.id == entry.key))
              entry.key: entry.value,
        },
      ),
      ref.read(sessionAutomationProvider(key)),
    );
  }

  ChatState _withAutomation(
    ChatState snapshot,
    SessionAutomationState automation,
  ) {
    final requests = <String, ChatRequest>{
      for (final request in snapshot.requests)
        if (request is! PermissionRequest || !automation.hides(request.id))
          request.id: request,
      for (final request in automation.visibleRequests) request.id: request,
    };
    final nextRequests = requests.values.map((request) {
      _automation.diagnoseUnrouted(request);
      return automation.explain(request);
    }).toList();
    final sameRequests =
        nextRequests.length == snapshot.requests.length &&
        nextRequests.indexed.every(
          (entry) => identical(entry.$2, snapshot.requests[entry.$1]),
        );
    if (sameRequests) return snapshot;
    return snapshot.copyWith(requests: nextRequests);
  }

  void _applyPage(
    MessagePage page,
    ChatState before,
    List<OpencodeEvent> buffer, {
    required bool older,
    void Function(String messageId)? onUnanchoredDelta,
  }) {
    final previousIds = before.messages.map((m) => m.info.id).toSet();
    // Reconnect can miss more than one page. Retain the oldest cursor when the
    // new page overlaps known history, or start a new one to fill the gap.
    final resetCursor =
        !older &&
        (!_historyInitialized ||
            !page.messages.any((m) => previousIds.contains(m.info.id)));
    if (resetCursor) {
      _seenCursors.clear();
      // Latest-page refreshes stay small. Preserve only the window explicitly
      // expanded by Load more, so a reconnect cannot prematurely end pagination.
      if ((page.limit ?? 20) > _historyLimit) _historyLimit = page.limit!;
    }
    final updateCursor = older || resetCursor;
    final cursorStalled =
        older &&
        page.nextCursor != null &&
        _seenCursors.contains(page.nextCursor);
    final windowStalled =
        older &&
        page.nextCursor == null &&
        state.olderCursor == null &&
        !page.messages.any((m) => !previousIds.contains(m.info.id));
    final snapshot = _reconcileMessages(
      page.messages,
      before,
      buffer,
      onUnanchoredDelta: onUnanchoredDelta,
    );
    state = snapshot.copyWith(
      loading: older ? state.loading : false,
      loadingOlder: false,
      hasOlderMessages: updateCursor
          ? page.hasMore && !cursorStalled && !windowStalled
          : state.hasOlderMessages,
      olderCursor: updateCursor ? page.nextCursor : null,
      clearOlderCursor: updateCursor && page.nextCursor == null,
    );
    if (page.messages.any(
      (message) => message.parts.any((part) => part.type == 'file'),
    )) {
      _containsImagePrompt = true;
    }
    _historyInitialized = true;
    ref
        .read(outboxControllerProvider(key.serverId).notifier)
        .confirmMessages(page.messages);
    _trace(
      older ? 'history.older' : 'history.latest',
      endpoint: _messageEndpoint,
      messageIds: page.messages.map((m) => m.info.id).toList(),
      hasMore: state.hasOlderMessages,
    );
  }

  ChatState _reconcileMessages(
    List<ChatMessage> messages,
    ChatState before,
    List<OpencodeEvent> buffer, {
    void Function(String messageId)? onUnanchoredDelta,
  }) {
    if (_client is BridgeSessionClient && onUnanchoredDelta != null) {
      // Bridge deltas are normalized to whole parts. After a gap, such a part
      // can contain an old prefix plus a new suffix while missing the middle.
      // Confirm conflicting parts after this page instead of trusting their
      // apparent completeness when replaying the buffered events.
      for (final event in buffer) {
        if (event.type != 'message.part.updated') continue;
        final part = jsonObject(event.properties['part']);
        final id = jsonString(part['messageID']);
        final message = messages
            .where((message) => message.info.id == id)
            .firstOrNull;
        final snapshot = message?.parts
            .where((row) => row.id == part['id'])
            .firstOrNull;
        final text = part['text'];
        final authoritative = snapshot?.data['text'];
        if (id != null &&
            text is String &&
            authoritative is String &&
            text != authoritative &&
            !text.startsWith(authoritative)) {
          onUnanchoredDelta(id);
        }
      }
    }
    // A page cannot prove deletion. Use the pre-request prefix so replay does
    // not append buffered deltas twice to a message missing from this page.
    final snapshot = state.copyWith(
      messages: mergeChatMessages([
        ...before.messages,
        ...state.messages.where((m) => m.delivery != MessageDelivery.confirmed),
      ], messages),
      revision: state.revision + 1,
    );
    return replaySnapshot(
      snapshot,
      before.copyWith(progressEntries: state.progressEntries),
      buffer.where((event) => event.type.startsWith('message.')).toList(),
      onUnanchoredDelta: onUnanchoredDelta,
    );
  }

  Future<void> loadOlder() {
    if (_olderPending case final pending?) return pending.future;
    final pending = Completer<void>();
    _olderPending = pending;
    unawaited(() async {
      try {
        await _loadOlder(_generation);
        pending.complete();
      } catch (error, stack) {
        pending.completeError(error, stack);
      } finally {
        if (identical(_olderPending, pending)) _olderPending = null;
      }
    }());
    return pending.future;
  }

  Future<void> _loadOlder(int generation) async {
    // A queued reconnect refresh can acquire the slot in its predecessor's
    // finally. Recheck after EVERY await before reserving our own operation.
    while (_current(generation)) {
      final operation = _refreshing;
      if (operation == null) break;
      await operation.done;
    }
    if (!_current(generation) ||
        state.loadingOlder ||
        !state.hasOlderMessages) {
      return;
    }
    final client = _client;
    if (client == null || !state.connected) return;
    final before = state;
    final cursor = state.olderCursor;
    final limit = cursor == null ? _historyLimit + 20 : 20;
    final directory = _directory;
    await _runHistoryOperation(generation, older: true, (buffer) async {
      await _readPage(
        client,
        generation,
        directory,
        before,
        buffer,
        older: true,
        cursor: cursor,
        limit: limit,
      );
    });
  }

  Future<void> _runHistoryOperation(
    int generation,
    Future<void> Function(List<OpencodeEvent>) read, {
    required bool older,
    bool silent = false,
  }) {
    assert(_refreshing == null);
    final operation = _HistoryOperation();
    // Reserve the slot before notifying listeners or starting any request.
    _refreshing = operation;
    state = state.copyWith(
      loading: !older && !silent && state.messages.isEmpty,
      loadingOlder: older,
    );
    unawaited(() async {
      try {
        await read(operation.events);
        operation.completion.complete();
      } catch (error, stack) {
        operation.completion.completeError(error, stack);
      } finally {
        _finishRefresh(generation, operation);
      }
    }());
    return operation.done;
  }

  void _finishRefresh(int generation, _HistoryOperation operation) {
    if (!_current(generation) || !identical(_refreshing, operation)) return;
    _refreshing = null;
    if (_refreshAgain) {
      _refreshAgain = false;
      unawaited(refresh(silent: true));
    }
  }

  void _trace(
    String event, {
    String? endpoint,
    String? messageId,
    List<String>? messageIds,
    ChatModel? model,
    OpencodeRequestFailure? failure,
    bool? hasMore,
  }) => ref.read(opencodeDiagnosticsProvider)(
    OpencodeDiagnostic(
      event: event,
      serverId: key.serverId,
      sessionId: key.sessionId,
      directory: _containsImagePrompt ? '' : _directory,
      endpoint: endpoint,
      messageId: messageId,
      messageIds: messageIds,
      model: model,
      failure: failure,
      hasMore: hasMore,
    ),
  );

  Future<void> reload() async {
    // Progress listens to chat; invalidate the dependent view through the
    // container without making chat depend on its own progress provider.
    ref.container.invalidate(autoApprovalProgressProvider(key));
    final pending = _refreshing;
    if (pending != null) await pending.done;
    await refresh();
    final client = _client;
    if (client != null) {
      _optionsLoading = _loadOptions(client, _generation);
      await _optionsLoading;
    }
  }

  Future<bool> send(
    String text, {
    List<ChatImageAttachment> attachments = const [],
    void Function()? onPersisted,
  }) {
    if (state.compacting) return Future.value(false);
    if (state.terminalBusy) {
      state = state.copyWith(error: terminalBusyMessage);
      return Future.value(false);
    }
    if ((text.trim().isEmpty && attachments.isEmpty) || _directory.isEmpty) {
      return Future.value(false);
    }
    if (attachments.isNotEmpty) _containsImagePrompt = true;
    final preferences = ref.read(chatPreferencesProvider(key));
    final drafts = ref.read(chatPreferencesProvider(key).notifier);
    final outbox = ref.read(outboxControllerProvider(key.serverId).notifier);
    final automation = _automation;
    final automationState = ref.read(sessionAutomationProvider(key));
    final permissions = capabilitiesFor(
      ref.read(laneClientProvider(key.serverId)),
      key.sessionId,
    ).permissions;
    final directory = _directory;
    final model =
        preferences.model ?? state.lastModel ?? state.options.defaultModel;
    final agent =
        preferences.agent ?? state.lastAgent ?? state.options.defaultAgent;
    final signature = jsonEncode([
      text,
      model?.id,
      agent,
      for (final image in attachments) [image.localPath, image.remotePath],
    ]);
    if (_sends[signature] case final pending?) return pending;
    // Capture retained notifiers before returning. No continuation uses this
    // auto-disposed controller, including while storage or handoff is awaiting.
    Future<bool> enqueue(bool autoMerge) {
      final queued = outbox.enqueue(
        sessionId: key.sessionId,
        directory: directory,
        text: promptWithAutoMerge(text, enabled: permissions && autoMerge),
        attachments: attachments,
        model: model,
        agent: agent,
        onPersisted: () {
          drafts.clearSentDraft(preferences.draft);
          drafts.clearSentAttachments(attachments);
          onPersisted?.call();
        },
      );
      return queued.then(outbox.deliver).catchError((Object _) => false);
    }

    final operation = automationState.loaded
        ? enqueue(automationState.policy.autoMerge)
        : automation.restored.then(
            (_) => enqueue(automation.currentPolicy.autoMerge),
          );
    late final Future<bool> sending;
    sending = operation.whenComplete(() {
      if (identical(_sends[signature], sending)) _sends.remove(signature);
    });
    _sends[signature] = sending;
    return sending;
  }

  Future<bool> retry(String id) =>
      ref.read(outboxControllerProvider(key.serverId).notifier).retry(id);

  Future<void> editFailed(String id) async {
    final outbox = ref.read(outboxControllerProvider(key.serverId).notifier);
    final item = outbox.item(id);
    if (item == null || item.status != OutboxStatus.failed) return;
    final drafts = ref.read(chatPreferencesProvider(key).notifier);
    final preferences = ref.read(chatPreferencesProvider(key));
    final draft = preferences.draft;
    if (item.text.isNotEmpty) {
      drafts.draft(
        draft.isEmpty || draft.trim() == item.text
            ? item.text
            : '$draft\n\n${item.text}',
      );
    }
    final localPaths = <String>{};
    drafts.attachments([
      for (final image in [...preferences.attachments, ...item.attachments])
        if (localPaths.add(image.localPath)) image,
    ]);
    // The composer now owns these files, including already-uploaded metadata.
    await outbox.discard(id, preserveAttachments: true);
  }

  Future<void> discardFailed(String id) =>
      ref.read(outboxControllerProvider(key.serverId).notifier).discard(id);

  Future<ContextCompactionOutcome> compact() async {
    final client = _requireClient();
    final handoff = ref.read(
      handoffControllerProvider(key.serverId),
    )[key.sessionId];
    final data = ref.read(handoffRepositoryProvider).asData?.value;
    if (state.busy ||
        state.requests.isNotEmpty ||
        ref.read(sessionAutomationProvider(key)).pending.isNotEmpty ||
        !state.canReply ||
        _sends.isNotEmpty ||
        handoff?.transferring == true ||
        data?.outgoing(key.serverId, key.sessionId, includePending: true) !=
            null) {
      throw StateError('Phiên đang bận; hãy chờ trước khi nén context.');
    }
    final preferences = ref.read(chatPreferencesProvider(key));
    final model =
        preferences.model ?? state.lastModel ?? state.options.defaultModel;
    final generation = _generation;
    var outcome = ContextCompactionOutcome.completed;
    state = state.copyWith(compacting: true);
    try {
      outcome = await client.compactSession(
        key.sessionId,
        directory: _directory,
        model: model,
      );
    } finally {
      if (_current(generation)) {
        final refreshing = _refreshing;
        if (refreshing != null) await refreshing.done;
        if (_current(generation)) {
          try {
            await refresh(silent: true);
          } finally {
            if (_current(generation)) state = state.copyWith(compacting: false);
          }
        }
      }
    }
    if (outcome == ContextCompactionOutcome.completed && _current(generation)) {
      await ref
          .read(handoffControllerProvider(key.serverId).notifier)
          .compacted(key.sessionId, selectedModel: model);
    }
    return outcome;
  }

  Future<void> stop() async {
    if (state.stopping) return;
    final shared = ref.read(laneClientProvider(key.serverId));
    final client = shared ?? _requireClient();
    final directory = _directory;
    final generation = _generation;
    _stopRevision++;
    state = state.copyWith(stopping: true);
    try {
      await _automation.pauseForStop(
        () => client.abort(key.sessionId, directory: directory),
      );
      _stopRevision++;
      if (_current(generation)) {
        // Read all pending endpoints after acknowledgement. Only the server can
        // distinguish cancelled requests from requests which are still alive.
        final refreshing = _refreshing;
        if (refreshing != null) await refreshing.done;
        if (_current(generation)) await refresh(silent: true);
      }
    } catch (_) {
      if (_current(generation)) {
        state = state.copyWith(
          sessionError: 'Chưa xác nhận được lượt đã dừng. Tin nhắn được giữ lại để thử lại.',
        );
      }
      rethrow;
    } finally {
      if (_current(generation)) state = state.copyWith(stopping: false);
    }
  }

  Future<void> selectModel(ChatModel model) async {
    final client = _client;
    if (client is OpencodeV2Client) {
      await client.switchModel(key.sessionId, model);
    }
    if (ref.mounted) {
      ref.read(chatPreferencesProvider(key).notifier).model(model);
    }
  }

  Future<void> selectAgent(String agent) async {
    final client = _client;
    if (client is OpencodeV2Client) {
      await client.switchAgent(key.sessionId, agent);
    }
    if (ref.mounted) {
      ref.read(chatPreferencesProvider(key).notifier).agent(agent);
    }
  }

  OpencodeClient _requireClient() {
    if (_client == null || !state.canReply || _directory.isEmpty) {
      throw StateError('Server chưa sẵn sàng.');
    }
    return _client!;
  }

  Future<void> replyPermission(
    PermissionRequest request,
    PermissionReply reply,
  ) async {
    if (request.sessionId != key.sessionId ||
        state.replying.containsKey(request.id) ||
        _hasPendingReply(request.id) ||
        !_automation.beginManual(request.id)) {
      return;
    }
    await _submitReply(PendingReply.permission(request.id, reply.name));
  }

  Future<void> replyQuestion(
    QuestionRequest request,
    List<List<String>> answers,
  ) async {
    // An orphan card has no server request; the screen sends a message.
    if (isOrphanQuestionId(request.id)) return;
    await _submitReply(PendingReply.answer(request.id, answers));
  }

  Future<void> rejectQuestion(QuestionRequest request) async {
    if (isOrphanQuestionId(request.id)) {
      setOrphanAnswered(request.id, true);
      return;
    }
    await _submitReply(PendingReply.reject(request.id));
  }

  /// Hides (or brings back) a question card rebuilt from the transcript.
  void setOrphanAnswered(String id, bool answered) {
    if (!ref.mounted) return;
    final next = {...state.answeredOrphans};
    if (!(answered ? next.add(id) : next.remove(id))) return;
    state = state.copyWith(answeredOrphans: next);
  }

  bool _hasPendingReply(String id) =>
      ref.read(pendingReplyControllerProvider(key)).items.containsKey(id);

  /// Cards are answered even while the session is busy, synchronizing or
  /// running background work; a reply which cannot be delivered now is kept in
  /// the durable pending-reply queue and retried.
  Future<void> _submitReply(PendingReply reply) async {
    final id = reply.requestId;
    if (state.replying.containsKey(id) || _hasPendingReply(id)) return;
    state = state.copyWith(replying: {...state.replying, id: reply.label});
    final outcome = await ref
        .read(pendingReplyControllerProvider(key).notifier)
        .submit(reply);
    if (!ref.mounted) return;
    if (outcome.kind == ReplyOutcomeKind.queued) {
      // The pending queue now owns the "waiting to send" state of the card.
      state = state.copyWith(replying: {...state.replying}..remove(id));
      _afterQueuedReply(outcome);
    } else {
      _onReplySettled(outcome);
    }
  }

  void _afterQueuedReply(ReplyOutcome outcome) {
    if (!outcome.transport && state.connected) return;
    _automation.setConnected(false);
    ref
        .read(connectionManagerProvider.notifier)
        .reportSseFailure(
          key.serverId,
          backend: backendForSession(key.sessionId) == AgentBackendId.opencode
              ? 'opencode'
              : 'rc-bridge',
        );
    unawaited(refresh(silent: true, includeHistory: false));
  }

  void _onReplySettled(ReplyOutcome outcome) {
    if (!ref.mounted) return;
    final id = outcome.reply.requestId;
    final permission = outcome.reply.kind == PendingReplyKind.permission;
    switch (outcome.kind) {
      case ReplyOutcomeKind.sent:
        // The SSE acknowledgement may have beaten this callback.
        if (!state.requests.any((request) => request.id == id)) break;
        state = state.copyWith(
          replying: {...state.replying, id: outcome.reply.label},
        );
        _replyTimers.remove(id)?.cancel();
        _replyTimers[id] = Timer(const Duration(seconds: 2), () {
          _replyTimers.remove(id);
          if (!ref.mounted) return;
          state = state.copyWith(replying: {...state.replying}..remove(id));
          unawaited(refresh());
        });
      case ReplyOutcomeKind.closed:
      case ReplyOutcomeKind.rejected:
        state = state.copyWith(
          replying: {...state.replying}..remove(id),
          requestNotice: outcome.kind == ReplyOutcomeKind.closed
              ? (permission
                    ? 'Yêu cầu quyền đã hết hạn hoặc đã kết thúc. Đang đồng bộ lại.'
                    : 'Thẻ câu hỏi đã đóng hoặc hết hạn nên không gửi được câu trả lời.')
              : outcome.message ?? 'Server từ chối câu trả lời.',
        );
        if (permission) {
          // A 404 is authoritative even if a lane snapshot still contains the
          // request. Keep metadata refreshes from restoring that stale card.
          if (outcome.kind == ReplyOutcomeKind.closed) {
            _automation.resolve(id);
          } else {
            _automation.manualFailed(id);
          }
        }
        if (outcome.kind == ReplyOutcomeKind.closed) {
          unawaited(
            ref.read(lanesControllerProvider(key.serverId).notifier).refresh(),
          );
        }
        if (_refreshing != null) {
          _refreshAgain = true;
        } else {
          unawaited(refresh());
        }
      case ReplyOutcomeKind.queued:
      case ReplyOutcomeKind.duplicate:
        break;
    }
  }
}
