import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/opencode/message_id.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/opencode_diagnostics.dart';
import '../../core/opencode/opencode_v2_client.dart';
import '../../core/opencode/request_failure.dart';
import '../lanes/lanes_controller.dart';
import '../handoff/handoff_controller.dart';
import '../progress/progress_prompt.dart';
import '../progress/progress_state.dart';
import 'chat_reducer.dart';
import 'chat_state.dart';

class ChatPreferences {
  const ChatPreferences({this.draft = '', this.model, this.agent});
  final String draft;
  final ChatModel? model;
  final String? agent;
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
  );
  void model(ChatModel value) => state = ChatPreferences(
    draft: state.draft,
    model: value,
    agent: state.agent,
  );
  void agent(String value) => state = ChatPreferences(
    draft: state.draft,
    model: state.model,
    agent: value,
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
  bool _preparingSend = false;
  bool _historyInitialized = false;
  int _historyLimit = 100;
  final _seenCursors = <String>{};
  final _failures = <String, OpencodeRequestFailure>{};
  final _unanchoredMessages = <String>{};
  Future<void>? _optionsLoading;
  bool _optionsReady = false;

  @override
  ChatState build() {
    final lanes = ref.read(lanesControllerProvider(key.serverId).notifier);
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
        _historyLimit = 100;
        _seenCursors.clear();
        _failures.clear();
        _unanchoredMessages.clear();
        _optionsReady = false;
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
    final subscription = lanes.events.listen(_onEvent);
    ref.onDispose(() {
      _generation++;
      unawaited(subscription.cancel());
    });
    scheduleMicrotask(() {
      if (ref.mounted) _setClient(ref.read(laneClientProvider(key.serverId)));
    });
    final lane = ref
        .read(lanesControllerProvider(key.serverId))
        .lanes[key.sessionId];
    return ChatState(
      sessionId: key.sessionId,
      progressEntries: [
        for (final notice in lane?.staleNotices ?? const [])
          ProgressEntry(text: notice.text, at: notice.at),
      ],
    );
  }

  void _setClient(OpencodeClient? client) {
    if (identical(_client, client)) return;
    _client = client;
    _generation++;
    _refreshing = null;
    _olderPending = null;
    _refreshAgain = false;
    _optionsReady = false;
    _optionsLoading = null;
    _historyInitialized = false;
    state = state.copyWith(
      connected: client != null,
      loading: false,
      loadingOlder: false,
    );
    state = state.copyWith(
      replying: {},
      stopping: false,
      messages: [
        for (final message in state.messages)
          if (message.delivery == MessageDelivery.sending)
            message.copyWith(delivery: MessageDelivery.uncertain)
          else
            message,
      ],
    );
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
        _optionsReady = true;
        state = state.copyWith(options: options);
      },
    );
  }

  void _onEvent(OpencodeEvent event) {
    if (!ref.mounted) return;
    if (event.type == 'reconnecting') {
      state = state.copyWith(connected: false);
    } else if (event.type == 'server.connected' ||
        event.type == 'reconnected') {
      state = state.copyWith(connected: _client != null);
      // Start from the newest cursor after an SSE gap, including when a live
      // event already overlaps that page but intervening history is missing.
      _historyInitialized = false;
      if (_refreshing != null) {
        _refreshAgain = true;
      } else {
        unawaited(refresh());
      }
    } else if (event.type == 'options.updated' && _client != null) {
      _optionsLoading = _loadOptions(_client!, _generation);
    } else if (event.sessionID == key.sessionId) {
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
      if (event.type == 'message.refresh') {
        if (_refreshing != null) {
          _refreshAgain = true;
        } else {
          unawaited(refresh());
        }
        return;
      }
      final wasBusy = state.busy;
      _refreshing?.events.add(event);
      state = apply(state, event);
      if (event.type == 'message.updated') {
        final info = MessageInfo.fromJson(jsonObject(event.properties['info']));
        _trace('message.confirmed', messageId: info.id, model: info.model);
      } else if (event.type == 'session.error') {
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

  Future<void> refresh() {
    if (_refreshing case final operation?) return operation.done;
    final client = _client;
    if (client == null || _directory.isEmpty) return Future.value();
    final generation = _generation;
    final before = state;
    final directory = _directory;
    return _runHistoryOperation(generation, older: false, (buffer) async {
      // Commit each endpoint independently, even while others are retrying.
      // A failure retains that endpoint's previous state and all live events.
      await Future.wait([
        _readPage(client, generation, directory, before, buffer, older: false),
        _readPart(
          client,
          generation,
          'GET /permission',
          () => client is OpencodeV2Client
              ? client.sessionPermissions(key.sessionId)
              : client.permissionRequests(directory: directory),
          (requests) => _applyRequests<PermissionRequest>(requests, buffer),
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
          () => client.sessionStatus(directory: directory),
          (statuses) {
            final status = statuses[key.sessionId];
            var snapshot = state.copyWith(
              status: status?.type ?? 'idle',
              statusMessage: status?.message,
              clearStatusMessage: status?.message == null,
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
    int limit = 100,
  }) async {
    final unanchored = {..._unanchoredMessages};
    await _readPart(
      client,
      generation,
      _messageEndpoint,
      () => client.messagePage(
        key.sessionId,
        directory: directory,
        before: cursor,
        limit: limit,
      ),
      (page) {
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
          client,
          generation,
          endpoint,
          () => client.message(key.sessionId, id, directory: directory),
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
            if (!needsConfirmation) _unanchoredMessages.remove(id);
          },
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
  }) async {
    try {
      final result = await retryOpencodeRead(
        read,
        endpoint: endpoint,
        timeout: client.timeout,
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
      _failures[endpoint] = failure;
      onFailure?.call();
      _trace('request.failed', endpoint: failure.endpoint, failure: failure);
    }
    if (!_current(generation)) return;
    _showReadFailures();
  }

  void _showReadFailures() {
    state = state.copyWith(
      error: _failures.isEmpty
          ? null
          : '${_failures.values.join(' ')} Bấm Tải lại để phục hồi.',
      clearError: _failures.isEmpty,
    );
  }

  void _applyRequests<T extends ChatRequest>(
    List<T> requests,
    List<OpencodeEvent> buffer,
  ) {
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
    state = snapshot.copyWith(
      replying: {
        for (final entry in snapshot.replying.entries)
          if (snapshot.requests.any((r) => r.id == entry.key))
            entry.key: entry.value,
      },
    );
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
      _historyLimit = page.limit ?? 100;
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
    _historyInitialized = true;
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
    final limit = cursor == null ? _historyLimit + 100 : 100;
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
  }) {
    assert(_refreshing == null);
    final operation = _HistoryOperation();
    // Reserve the slot before notifying listeners or starting any request.
    _refreshing = operation;
    state = state.copyWith(loading: !older, loadingOlder: older);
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
      unawaited(refresh());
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
      directory: _directory,
      endpoint: endpoint,
      messageId: messageId,
      messageIds: messageIds,
      model: model,
      failure: failure,
      hasMore: hasMore,
    ),
  );

  Future<void> reload() async {
    await refresh();
    final client = _client;
    if (client != null) {
      _optionsLoading = _loadOptions(client, _generation);
      await _optionsLoading;
    }
  }

  Future<bool> send(String text) async {
    if (_preparingSend) return false;
    if (text.trim().isEmpty ||
        _client == null ||
        !state.connected ||
        _directory.isEmpty) {
      return false;
    }
    final preferences = ref.read(chatPreferencesProvider(key));
    final generation = _generation;
    if (preferences.model == null &&
        state.lastModel == null &&
        !_optionsReady) {
      _preparingSend = true;
      try {
        _optionsLoading ??= _loadOptions(_client!, generation);
        await _optionsLoading;
      } finally {
        _preparingSend = false;
      }
      if (!_current(generation) || !_optionsReady || !state.connected) {
        return false;
      }
    }
    final model =
        preferences.model ?? state.lastModel ?? state.options.defaultModel;
    final agent =
        preferences.agent ?? state.lastAgent ?? state.options.defaultAgent;
    final now = DateTime.now().toUtc();
    final id = newMessageId();
    final message = ChatMessage(
      info: MessageInfo(
        id: id,
        sessionId: key.sessionId,
        role: 'user',
        createdAt: now,
        model: model,
        agent: agent,
      ),
      parts: [
        ChatPart({
          'id': 'prt_$id',
          'messageID': id,
          'sessionID': key.sessionId,
          'type': 'text',
          'text': text.trim(),
          '_optimistic': true,
        }),
      ],
      delivery: MessageDelivery.sending,
    );
    ref.read(chatPreferencesProvider(key).notifier).draft('');
    state = state.copyWith(
      messages: [...state.messages, message],
      revision: state.revision + 1,
    );
    _preparingSend = true;
    try {
      final moved = await ref
          .read(handoffControllerProvider(key.serverId).notifier)
          .beforeSend(key.sessionId, text, model: model, agent: agent);
      if (moved) {
        _removeMessage(id);
        return true;
      }
    } catch (_) {
      _delivery(id, MessageDelivery.failed);
      return false;
    } finally {
      _preparingSend = false;
    }
    if (!_current(generation) || !state.connected) return false;
    return _send(message);
  }

  Future<bool> retry(String id) async {
    if (_preparingSend) return false;
    final message = state.messages.where((m) => m.info.id == id).firstOrNull;
    if (message == null ||
        (message.delivery != MessageDelivery.failed &&
            message.delivery != MessageDelivery.uncertain)) {
      return false;
    }
    _preparingSend = true;
    final generation = _generation;
    _delivery(id, MessageDelivery.sending);
    try {
      if (await ref
          .read(handoffControllerProvider(key.serverId).notifier)
          .beforeSend(
            key.sessionId,
            message.text,
            model: message.info.model,
            agent: message.info.agent,
          )) {
        _removeMessage(id);
        return true;
      }
    } catch (_) {
      _delivery(id, MessageDelivery.failed);
      return false;
    } finally {
      _preparingSend = false;
    }
    if (!_current(generation)) return false;
    return _send(message);
  }

  Future<bool> _send(ChatMessage message) async {
    final client = _client;
    if (client == null || !state.connected) return false;
    final generation = _generation;
    _delivery(message.info.id, MessageDelivery.sending);
    try {
      final system = await ref.read(progressPromptProvider.future);
      if (!_current(generation) || !state.connected) return false;
      _trace(
        'prompt.started',
        endpoint: 'POST /session/{id}/prompt_async',
        messageId: message.info.id,
        model: message.info.model,
      );
      await client.promptAsync(
        key.sessionId,
        directory: _directory,
        text: message.text,
        messageId: message.info.id,
        model: message.info.model,
        agent: message.info.agent,
        system: system,
      );
      if (_current(generation)) {
        _delivery(message.info.id, MessageDelivery.accepted);
        _trace(
          'prompt.accepted',
          endpoint: 'POST /session/{id}/prompt_async',
          messageId: message.info.id,
          model: message.info.model,
        );
      }
      return true;
    } catch (error) {
      if (_current(generation)) {
        final failure = OpencodeRequestFailure.from(
          error,
          endpoint: 'POST /session/{id}/prompt_async',
        );
        _trace(
          'prompt.failed',
          endpoint: failure.endpoint,
          messageId: message.info.id,
          model: message.info.model,
          failure: failure,
        );
        // SSE confirmation takes precedence over an HTTP timeout.
        final current = state.messages
            .where((m) => m.info.id == message.info.id)
            .firstOrNull;
        if (current?.delivery == MessageDelivery.confirmed) return true;
        state = state.copyWith(
          error: '$failure Kiểm tra kết nối hoặc model/provider rồi gửi lại.',
        );
        _delivery(
          message.info.id,
          error is TimeoutException ||
                  error is SocketException ||
                  (error is HttpException && error is! OpencodeHttpException)
              ? MessageDelivery.uncertain
              : MessageDelivery.failed,
        );
      }
      return false;
    }
  }

  void _delivery(String id, MessageDelivery delivery) => state = state.copyWith(
    messages: [
      for (final message in state.messages)
        if (message.info.id == id &&
            message.delivery != MessageDelivery.confirmed)
          message.copyWith(delivery: delivery)
        else
          message,
    ],
  );

  void _removeMessage(String id) => state = state.copyWith(
    messages: state.messages.where((message) => message.info.id != id).toList(),
    revision: state.revision + 1,
  );

  Future<void> stop() async {
    if (state.stopping) return;
    final generation = _generation;
    state = state.copyWith(stopping: true);
    try {
      await _requireClient().abort(key.sessionId, directory: _directory);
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
    if (_client == null || !state.connected || _directory.isEmpty) {
      throw StateError('Server chưa sẵn sàng.');
    }
    return _client!;
  }

  Future<void> replyPermission(
    PermissionRequest request,
    PermissionReply reply,
  ) => _reply(
    request.id,
    reply.name,
    () => _requireClient().replyPermission(
      request.id,
      reply,
      directory: _directory,
    ),
  );

  Future<void> replyQuestion(
    QuestionRequest request,
    List<List<String>> answers,
  ) => _reply(
    request.id,
    answers.expand((a) => a).join(', '),
    () => _requireClient().replyQuestion(
      request.id,
      answers,
      directory: _directory,
    ),
  );

  Future<void> rejectQuestion(QuestionRequest request) => _reply(
    request.id,
    'reject',
    () => _requireClient().rejectQuestion(request.id, directory: _directory),
  );

  Future<void> _reply(
    String id,
    String choice,
    Future<void> Function() action,
  ) async {
    if (state.replying.containsKey(id)) return;
    final generation = _generation;
    state = state.copyWith(replying: {...state.replying, id: choice});
    try {
      await action();
    } catch (_) {
      if (_current(generation)) {
        state = state.copyWith(replying: {...state.replying}..remove(id));
      }
      rethrow;
    }
  }
}
