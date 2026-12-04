import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/opencode/message_id.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../lanes/lanes_controller.dart';
import '../handoff/handoff_controller.dart';
import '../progress/progress_prompt.dart';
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

class ChatController extends Notifier<ChatState> {
  ChatController(this.key);
  final ChatKey key;
  OpencodeClient? _client;
  String _directory = '';
  int _generation = 0;
  Future<void>? _refreshing;
  List<OpencodeEvent>? _buffer;
  bool _refreshAgain = false;
  bool _preparingSend = false;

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
        _buffer = null;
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
    return ChatState(sessionId: key.sessionId);
  }

  void _setClient(OpencodeClient? client) {
    if (identical(_client, client)) return;
    _client = client;
    _generation++;
    _refreshing = null;
    _buffer = null;
    _refreshAgain = false;
    state = state.copyWith(connected: client != null, loading: false);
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
      unawaited(_loadOptions(client, _generation));
    }
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  Future<void> _loadOptions(OpencodeClient client, int generation) async {
    if (_directory.isEmpty) return;
    try {
      final options = await client.chatOptions(directory: _directory);
      if (_current(generation)) state = state.copyWith(options: options);
    } catch (_) {
      if (_current(generation)) {
        state = state.copyWith(
          error: 'Không tải được model/agent. Bấm tải lại để thử lại.',
        );
      }
    }
  }

  void _onEvent(OpencodeEvent event) {
    if (!ref.mounted) return;
    if (event.type == 'reconnecting') {
      state = state.copyWith(connected: false);
    } else if (event.type == 'server.connected' ||
        event.type == 'reconnected') {
      state = state.copyWith(connected: _client != null);
      if (_refreshing != null) {
        _refreshAgain = true;
      } else {
        unawaited(refresh());
      }
    } else if (event.sessionID == key.sessionId) {
      final wasBusy = state.busy;
      _buffer?.add(event);
      state = apply(state, event);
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
    if (_refreshing != null) return _refreshing!;
    final client = _client;
    if (client == null || _directory.isEmpty) return Future.value();
    final generation = _generation;
    final before = state;
    final buffer = <OpencodeEvent>[];
    _buffer = buffer;
    state = state.copyWith(loading: true, clearError: true);
    final operation = (() async {
      try {
        final results = await Future.wait<Object>([
          client.messages(key.sessionId, directory: _directory),
          client.permissionRequests(directory: _directory),
          client.questionRequests(directory: _directory),
          client.sessionStatus(directory: _directory),
          client.todos(key.sessionId, directory: _directory),
        ]);
        if (!_current(generation)) return;
        final history = results[0] as List<ChatMessage>;
        final ids = history.map((m) => m.info.id).toSet();
        final local = state.messages.where(
          (m) =>
              m.delivery != MessageDelivery.confirmed &&
              !ids.contains(m.info.id),
        );
        final pending = <ChatRequest>[
          ...(results[1] as List<PermissionRequest>),
          ...(results[2] as List<QuestionRequest>),
        ].where((request) => request.sessionId == key.sessionId).toList();
        final pendingById = {
          for (final request in pending) request.id: request,
        };
        final ordered = <ChatRequest>[
          for (final old in state.requests)
            if (pendingById.containsKey(old.id)) pendingById.remove(old.id)!,
          ...pendingById.values,
        ];
        final status =
            (results[3] as Map<String, OpencodeSessionStatus>)[key.sessionId];
        var snapshot = state.copyWith(
          messages: [...history, ...local],
          requests: ordered,
          replying: {
            for (final entry in state.replying.entries)
              if (pending.any((r) => r.id == entry.key)) entry.key: entry.value,
          },
          status: status?.type ?? 'idle',
          todos: (results[4] as List<OpencodeTodo>)
              .map((todo) => todo.toJson())
              .toList(),
          statusMessage: status?.message,
          clearStatusMessage: status?.message == null,
          loading: false,
          clearError: true,
          revision: state.revision + 1,
        );
        snapshot = replaySnapshot(snapshot, before, buffer);
        final messages = [...snapshot.messages]
          ..sort(
            (a, b) => (a.info.createdAt?.millisecondsSinceEpoch ?? 0).compareTo(
              b.info.createdAt?.millisecondsSinceEpoch ?? 0,
            ),
          );
        state = snapshot.copyWith(
          messages: messages.length > 100
              ? messages.sublist(messages.length - 100)
              : messages,
        );
      } catch (_) {
        if (_current(generation)) {
          state = state.copyWith(
            loading: false,
            error: 'Không tải được cuộc trò chuyện. Bấm tải lại để thử lại.',
          );
        }
      } finally {
        if (_current(generation)) {
          _buffer = null;
          _refreshing = null;
          if (_refreshAgain) {
            _refreshAgain = false;
            unawaited(refresh());
          }
        }
      }
    })();
    _refreshing = operation;
    return operation;
  }

  Future<void> reload() async {
    await refresh();
    final client = _client;
    if (client != null) await _loadOptions(client, _generation);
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
    final model =
        preferences.model ??
        state.lastAssistant?.model ??
        state.options.defaultModel;
    final agent =
        preferences.agent ??
        state.lastAssistant?.agent ??
        state.options.defaultAgent;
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
      }
      return true;
    } catch (error) {
      if (_current(generation)) {
        // SSE confirmation takes precedence over an HTTP timeout.
        final current = state.messages
            .where((m) => m.info.id == message.info.id)
            .firstOrNull;
        if (current?.delivery == MessageDelivery.confirmed) return true;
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
