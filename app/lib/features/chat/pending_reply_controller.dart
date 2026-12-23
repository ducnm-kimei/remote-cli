import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/storage/pending_reply_store.dart';
import '../lanes/lanes_controller.dart';
import 'chat_state.dart';

enum ReplyOutcomeKind {
  /// The server accepted the reply.
  sent,

  /// A transient failure: the reply is stored and will be retried.
  queued,

  /// The server answered 404: the card is closed or expired.
  closed,

  /// The server refused the reply for a reason that retrying cannot fix.
  rejected,

  /// The same card already has a reply in flight or delivered.
  duplicate,
}

class ReplyOutcome {
  const ReplyOutcome(
    this.kind,
    this.reply, {
    this.message,
    this.transport = false,
  });
  final ReplyOutcomeKind kind;
  final PendingReply reply;
  final String? message;

  /// A queued reply failed because the network or server was unreachable.
  final bool transport;
}

class PendingReplyState {
  const PendingReplyState({this.items = const {}, this.loaded = false});
  final Map<String, PendingReply> items;
  final bool loaded;

  PendingReplyState copyWith({
    Map<String, PendingReply>? items,
    bool? loaded,
  }) => PendingReplyState(
    items: items ?? this.items,
    loaded: loaded ?? this.loaded,
  );
}

/// Replies to question/permission cards are never blocked by a busy session or
/// background work: a reply which cannot be delivered right now is persisted
/// and retried a bounded number of times.
/// First retry delay; it doubles up to [PendingReplyController.maxDelay].
final pendingReplyBaseDelayProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 2),
);

final pendingReplyControllerProvider =
    NotifierProvider.family<PendingReplyController, PendingReplyState, ChatKey>(
      PendingReplyController.new,
    );

class PendingReplyController extends Notifier<PendingReplyState> {
  PendingReplyController(this.key);
  final ChatKey key;

  static const maxAttempts = 6;
  static const requestTimeout = Duration(seconds: 30);
  static const maxDelay = Duration(seconds: 30);

  late PendingReplyStore _store;
  Future<void> _writes = Future.value();
  Future<void> _restoring = Future.value();
  final _inFlight = <String>{};
  final _timers = <String, Timer>{};
  final _settled = StreamController<ReplyOutcome>.broadcast();

  /// Terminal outcomes of attempts nobody is awaiting (timer retries, restart
  /// and reconnect drains). The result of [submit] and [retry] is returned to
  /// their caller instead.
  Stream<ReplyOutcome> get settled => _settled.stream;
  Future<void> get restored => _restoring;

  @override
  PendingReplyState build() {
    _store = ref.read(pendingReplyStoreProvider);
    ref.listen(laneClientProvider(key.serverId), (_, _) => drain());
    ref.onDispose(() {
      for (final timer in _timers.values) {
        timer.cancel();
      }
      _timers.clear();
      unawaited(_settled.close());
    });
    _restoring = _restore();
    return const PendingReplyState();
  }

  Future<void> _restore() async {
    try {
      final saved = await _store.read(key.serverId, key.sessionId);
      if (!ref.mounted) return;
      state = state.copyWith(
        loaded: true,
        items: {
          for (final reply in saved)
            reply.requestId: reply.copyWith(waiting: true),
          ...state.items,
        },
      );
      drain();
    } catch (_) {
      if (ref.mounted) state = state.copyWith(loaded: true);
    }
  }

  /// Stores [reply] and tries to deliver it immediately. A card which already
  /// has a reply stored is ignored, so a double tap is safe (the chat
  /// controller also locks the card for a moment after a delivery).
  Future<ReplyOutcome> submit(PendingReply reply) async {
    // Skip the await once restored so the first delivery starts synchronously.
    if (!state.loaded) await _restoring;
    if (!ref.mounted) return ReplyOutcome(ReplyOutcomeKind.queued, reply);
    final id = reply.requestId;
    if (state.items.containsKey(id)) {
      return ReplyOutcome(ReplyOutcomeKind.duplicate, reply);
    }
    state = state.copyWith(items: {...state.items, id: reply});
    unawaited(_persist());
    return _attempt(id, notify: false);
  }

  /// The user tapped retry on a stalled reply.
  Future<ReplyOutcome?> retry(String requestId) async {
    final current = state.items[requestId];
    if (current == null) return null;
    _put(current.copyWith(attempts: 0, stalled: false));
    await _persist();
    return _attempt(requestId, notify: false);
  }

  /// Try every reply that is waiting (new client, reopened screen, restart).
  void drain() {
    if (!ref.mounted) return;
    for (final reply in state.items.values) {
      if (!reply.stalled && !_inFlight.contains(reply.requestId)) {
        unawaited(_attempt(reply.requestId));
      }
    }
  }

  /// The server reported the card as answered/closed (SSE), so a stored reply
  /// for it is moot. Never inferred from a missing card: snapshots can hide
  /// cards while automation evaluates them.
  Future<void> forget(String requestId) async {
    if (!ref.mounted) return;
    if (!state.items.containsKey(requestId)) return;
    if (_inFlight.contains(requestId)) return;
    _timers.remove(requestId)?.cancel();
    state = state.copyWith(
      items: {
        for (final entry in state.items.entries)
          if (entry.key != requestId) entry.key: entry.value,
      },
    );
    await _persist();
  }

  OpencodeClient? get _client =>
      sessionClient(ref.read(laneClientProvider(key.serverId)), key.sessionId);

  String get _directory =>
      ref
          .read(lanesControllerProvider(key.serverId))
          .lanes[key.sessionId]
          ?.directory ??
      '';

  Future<ReplyOutcome> _attempt(String id, {bool notify = true}) async {
    final reply = state.items[id];
    if (reply == null) {
      return ReplyOutcome(ReplyOutcomeKind.duplicate, PendingReply.reject(id));
    }
    if (!_inFlight.add(id)) {
      return ReplyOutcome(ReplyOutcomeKind.duplicate, reply);
    }
    _timers.remove(id)?.cancel();
    try {
      final client = _client;
      final directory = _directory;
      if (client == null || directory.isEmpty) {
        // Not connected: wait for the client without using up attempts.
        _put(reply.copyWith(waiting: true));
        return ReplyOutcome(ReplyOutcomeKind.queued, reply);
      }
      try {
        await _deliver(client, reply, directory).timeout(requestTimeout);
      } catch (error) {
        return await _failed(id, error, notify: notify);
      }
      if (!ref.mounted) return ReplyOutcome(ReplyOutcomeKind.sent, reply);
      return await _finish(id, ReplyOutcomeKind.sent, notify: notify);
    } finally {
      _inFlight.remove(id);
    }
  }

  Future<void> _deliver(
    OpencodeClient client,
    PendingReply reply,
    String directory,
  ) => switch (reply.kind) {
    PendingReplyKind.answer => client.replyQuestion(
      reply.requestId,
      reply.answers,
      directory: directory,
    ),
    PendingReplyKind.reject => client.rejectQuestion(
      reply.requestId,
      directory: directory,
    ),
    PendingReplyKind.permission => client.replyPermission(
      reply.requestId,
      PermissionReply.values.byName(reply.permissionReply ?? 'once'),
      directory: directory,
      message: reply.message,
    ),
  };

  Future<ReplyOutcome> _failed(
    String id,
    Object error, {
    required bool notify,
  }) async {
    final reply = state.items[id];
    if (!ref.mounted || reply == null) {
      return ReplyOutcome(
        ReplyOutcomeKind.queued,
        reply ?? PendingReply.reject(id),
      );
    }
    final status = replyErrorStatus(error);
    if (status == 404) {
      return _finish(
        id,
        ReplyOutcomeKind.closed,
        notify: notify,
        message: 'Thẻ đã đóng hoặc hết hạn nên không gửi được câu trả lời.',
      );
    }
    if (replyErrorIsRefusal(error)) {
      return _finish(
        id,
        ReplyOutcomeKind.rejected,
        notify: notify,
        message: error is RcBridgeException
            ? error.message
            : 'Server từ chối câu trả lời (HTTP $status).',
      );
    }
    final attempts = reply.attempts + 1;
    final stalled = attempts >= maxAttempts;
    final next = reply.copyWith(
      attempts: attempts,
      stalled: stalled,
      waiting: true,
    );
    _put(next);
    await _persist();
    if (!stalled && ref.mounted) {
      final delay =
          ref.read(pendingReplyBaseDelayProvider) * (1 << (attempts - 1));
      _timers[id] = Timer(delay > maxDelay ? maxDelay : delay, () {
        _timers.remove(id);
        if (ref.mounted) unawaited(_attempt(id));
      });
    }
    return ReplyOutcome(
      ReplyOutcomeKind.queued,
      next,
      transport: isReplyTransportFailure(error),
    );
  }

  Future<ReplyOutcome> _finish(
    String id,
    ReplyOutcomeKind kind, {
    required bool notify,
    String? message,
  }) async {
    final reply = state.items[id] ?? PendingReply.reject(id);
    _timers.remove(id)?.cancel();
    if (ref.mounted) {
      state = state.copyWith(
        items: {
          for (final entry in state.items.entries)
            if (entry.key != id) entry.key: entry.value,
        },
      );
    }
    final outcome = ReplyOutcome(kind, reply, message: message);
    // Durable first, so a listener never sees the outcome while the reply is
    // still in storage.
    await _persist();
    if (notify && !_settled.isClosed) _settled.add(outcome);
    return outcome;
  }

  void _put(PendingReply reply) {
    if (!ref.mounted) return;
    state = state.copyWith(items: {...state.items, reply.requestId: reply});
  }

  Future<void> _persist() {
    final items = state.items.values.toList();
    _writes = _writes
        .then((_) => _store.write(key.serverId, key.sessionId, items))
        .catchError((Object _) {});
    return _writes;
  }
}

int? replyErrorStatus(Object error) => switch (error) {
  OpencodeHttpException(:final statusCode) => statusCode,
  RcBridgeException(:final status) => status,
  _ => null,
};

/// A 4xx other than the temporary ones is a definite "no" from the server.
bool replyErrorIsRefusal(Object error) {
  final status = replyErrorStatus(error);
  if (status == null || status < 400 || status >= 500) return false;
  return !const {408, 409, 423, 425, 429}.contains(status);
}

bool isReplyTransportFailure(Object error) =>
    error is TimeoutException ||
    error is SocketException ||
    (error is HttpException && error is! OpencodeHttpException);
