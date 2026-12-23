import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/message_id.dart';
import '../../core/storage/terminal_queue_store.dart';
import '../../core/terminal/terminal_queue_gateway.dart';
import '../lanes/lanes_controller.dart';

typedef TerminalQueueKey = ({String serverId, String sessionId});

/// What the app-local queue (opencode) needs from the open chat to deliver.
abstract interface class LocalQueueHost {
  /// True when the session can take a prompt without queueing behind a turn.
  bool get idle;

  /// Hands [text] to the normal send path. [onPersisted] fires once the
  /// message is durably in the chat outbox.
  Future<bool> send(
    String text, {
    List<Map<String, dynamic>> attachments = const [],
    String? model,
    required void Function() onPersisted,
  });

  /// Stops the running turn (used by "Gửi ngay").
  Future<void> abort();
}

/// How long a delivered bubble may wait for the real message before it goes.
const deliveredBubbleLinger = Duration(seconds: 8);

/// Gap after a local delivery before the next one, so the server has time to
/// report the session busy and the next message does not race the first.
final localQueueHoldProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 2),
);

final terminalQueueGatewayProvider =
    Provider.family<TerminalQueueGateway?, TerminalQueueKey>((ref, key) {
      final shared = ref.watch(laneClientProvider(key.serverId));
      if (!capabilitiesFor(shared, key.sessionId).hasQueueEndpoint) return null;
      final client = sessionClient(shared, key.sessionId);
      if (client is TerminalQueueGateway) return client as TerminalQueueGateway;
      return null;
    });

final terminalQueueControllerProvider =
    NotifierProvider.family<
      TerminalQueueController,
      TerminalQueueState,
      TerminalQueueKey
    >(TerminalQueueController.new);

class TerminalQueueState {
  const TerminalQueueState({
    this.items = const [],
    this.loaded = false,
    this.injectable,
    this.synced = false,
    this.refreshing = false,
    this.error,
    this.storageError,
    this.deliveredAt = const {},
  });

  final List<TerminalQueueItem> items;

  /// When each delivered item was first seen delivered (bubble fade-out).
  final Map<String, DateTime> deliveredAt;
  final bool loaded;
  final bool? injectable;

  /// Whether the server has answered, so a null [injectable] means no terminal.
  final bool synced;
  final bool refreshing;
  final String? error;
  final String? storageError;

  bool get hasPending => items.any((item) => item.state.pending);
  bool get hasAttention => items.any((item) => item.state.needsAttention);

  TerminalQueueState copyWith({
    List<TerminalQueueItem>? items,
    bool? loaded,
    bool? injectable,
    bool clearInjectable = false,
    bool? synced,
    bool? refreshing,
    String? error,
    bool clearError = false,
    String? storageError,
    bool clearStorageError = false,
    Map<String, DateTime>? deliveredAt,
  }) => TerminalQueueState(
    items: items ?? this.items,
    loaded: loaded ?? this.loaded,
    injectable: clearInjectable ? null : injectable ?? this.injectable,
    synced: synced ?? this.synced,
    refreshing: refreshing ?? this.refreshing,
    error: clearError ? null : error ?? this.error,
    storageError: clearStorageError ? null : storageError ?? this.storageError,
    deliveredAt: deliveredAt ?? this.deliveredAt,
  );
}

class TerminalQueueController extends Notifier<TerminalQueueState> {
  TerminalQueueController(this.key);
  final TerminalQueueKey key;

  late TerminalQueueStore _store;
  TerminalQueueGateway? _gateway;
  Future<void> _writes = Future.value();
  Future<void> _restoring = Future.value();
  Future<void>? _inFlight;
  final _posting = <String>{};
  int _generation = 0;
  LocalQueueHost? _host;
  Timer? _hold;
  final _deliveryTimers = <String, Timer>{};
  final _unknownMessageByItemId = <String, String>{};
  final _usedTranscriptMessageIds = <String>{};
  bool _pumping = false;

  /// opencode keeps its queue in the app: its server has no way to cancel a
  /// message it already queued, so nothing is pushed before the session is idle.
  bool get isLocal =>
      backendForSession(key.sessionId) == AgentBackendId.opencode;

  @override
  TerminalQueueState build() {
    _store = ref.read(terminalQueueStoreProvider);
    _gateway = ref.read(terminalQueueGatewayProvider(key));
    ref.listen(terminalQueueGatewayProvider(key), (_, next) {
      _gateway = next;
      if (next != null) unawaited(refresh(silent: true));
    });
    ref.onDispose(() {
      _generation++;
      _hold?.cancel();
      for (final timer in _deliveryTimers.values) {
        timer.cancel();
      }
    });
    _restoring = _restore();
    return const TerminalQueueState();
  }

  Future<void> get restored => _restoring;

  Future<void> _restore() async {
    try {
      final saved = await _store.read(key.serverId, key.sessionId);
      if (!ref.mounted) return;
      final existing = {for (final item in state.items) item.id: item};
      final recovered = [
        for (final item in recoverTerminalQueueItems(saved))
          if (!existing.containsKey(item.id)) item,
        ...state.items,
      ];
      state = state.copyWith(items: recovered, loaded: true, clearError: true);
      await _persist();
      if (ref.mounted && _gateway != null) await refresh(silent: true);
      if (ref.mounted) unawaited(pumpLocal());
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          loaded: true,
          storageError: 'Không đọc được hàng đợi terminal. Tin đang chờ có thể không hiện đủ.',
        );
      }
    }
  }

  Future<void> refresh({
    bool silent = false,
    Iterable<ChatMessage> messages = const [],
  }) {
    if (_inFlight case final pending?) return pending;
    late final Future<void> tracked;
    tracked = _runRefresh(silent: silent, messages: messages).whenComplete(() {
      if (identical(_inFlight, tracked)) _inFlight = null;
    });
    _inFlight = tracked;
    return tracked;
  }

  Future<void> _runRefresh({
    required bool silent,
    required Iterable<ChatMessage> messages,
  }) async {
    final gateway = _gateway;
    if (gateway == null) return;
    final generation = _generation;
    if (!silent && ref.mounted) {
      state = state.copyWith(refreshing: true, clearError: true);
    }
    try {
      final snapshot = await gateway.fetchTerminalQueue(key.sessionId);
      if (!ref.mounted || generation != _generation) return;
      final serverIds = {for (final item in snapshot.items) item.id};
      final reconciledIds = _reconciledUnknownIds([
        ...snapshot.items,
        ...state.items,
      ], messages);
      final now = DateTime.now();
      final seen = {...state.deliveredAt};
      final previouslyHeld = {
        for (final item in state.items)
          if (item.state != TerminalQueueItemState.delivered) item.id,
      };
      for (final item in snapshot.items) {
        if (item.state == TerminalQueueItemState.delivered &&
            previouslyHeld.contains(item.id)) {
          if (!seen.containsKey(item.id)) {
            seen[item.id] = now;
            _scheduleDeliveryExpiry(item.id);
          }
        }
      }
      // A delivered bubble lingers until the real message shows up, then goes.
      seen.removeWhere(
        (id, at) =>
            now.difference(at) > deliveredBubbleLinger * 4 ||
            !serverIds.contains(id),
      );
      for (final id in [..._deliveryTimers.keys]) {
        if (!seen.containsKey(id)) {
          _deliveryTimers.remove(id)?.cancel();
        }
      }
      state = state.copyWith(
        items: [
          for (final item in snapshot.items)
            if (!reconciledIds.contains(item.id))
              if (item.state != TerminalQueueItemState.delivered ||
                  seen.containsKey(item.id))
                item,
          for (final item in state.items)
            if (!reconciledIds.contains(item.id))
              if (!serverIds.contains(item.id) &&
                  (item.state == TerminalQueueItemState.sending ||
                      _posting.contains(item.id) ||
                      item.state.needsAttention))
                item,
        ],
        deliveredAt: seen,
        injectable: snapshot.injectable,
        clearInjectable: snapshot.injectable == null,
        synced: true,
        loaded: true,
        refreshing: false,
        clearError: !silent,
      );
      await _persist();
    } catch (error) {
      if (!ref.mounted || generation != _generation) return;
      state = silent
          ? state.copyWith(refreshing: false)
          : state.copyWith(
              refreshing: false,
              error: _message(error, 'Không xem được hàng đợi terminal.'),
            );
    }
  }

  Set<String> _reconciledUnknownIds(
    Iterable<TerminalQueueItem> items,
    Iterable<ChatMessage> messages,
  ) {
    final transcript = messages.toList();
    final resolved = <String>{};
    for (final item in items) {
      if (item.state != TerminalQueueItemState.unknown) continue;
      final knownMessageId = _unknownMessageByItemId[item.id];
      if (knownMessageId != null) {
        resolved.add(item.id);
        continue;
      }
      final matchedMessage = _matchingUserMessage(
        item,
        transcript,
        _usedTranscriptMessageIds,
      );
      if (matchedMessage != null) {
        _unknownMessageByItemId[item.id] = matchedMessage.info.id;
        _usedTranscriptMessageIds.add(matchedMessage.info.id);
        resolved.add(item.id);
      }
    }
    return resolved;
  }

  void _scheduleDeliveryExpiry(String id) {
    _deliveryTimers.remove(id)?.cancel();
    _deliveryTimers[id] = Timer(deliveredBubbleLinger, () {
      _deliveryTimers.remove(id);
      if (!ref.mounted) return;
      state = state.copyWith(
        items: [
          for (final item in state.items)
            if (item.id != id || item.state != TerminalQueueItemState.delivered)
              item,
        ],
        deliveredAt: {
          for (final entry in state.deliveredAt.entries)
            if (entry.key != id) entry.key: entry.value,
        },
      );
      unawaited(_persist());
    });
  }

  Future<bool> enqueue(
    String text, {
    TerminalQueueMode mode = TerminalQueueMode.idle,
    String? model,
    List<Map<String, dynamic>> attachments = const [],
  }) async {
    final value = text.trim();
    if (value.isEmpty && attachments.isEmpty) return false;
    if (isLocal) {
      state = state.copyWith(
        items: [
          ...state.items,
          TerminalQueueItem(
            id: newMessageId(),
            text: value,
            mode: mode,
            createdAt: DateTime.now().toUtc(),
            deliverer: 'local',
            attachments: attachments,
          ),
        ],
        loaded: true,
        clearError: true,
      );
      await _persist();
      unawaited(pumpLocal());
      return true;
    }
    final gateway = _gateway;
    if (gateway == null) {
      state = state.copyWith(
        error: 'Chưa kết nối được hàng đợi terminal của phiên này.',
      );
      return false;
    }
    final item = TerminalQueueItem(
      id: newMessageId(),
      text: value,
      state: TerminalQueueItemState.sending,
      mode: mode,
      createdAt: DateTime.now().toUtc(),
    );
    _posting.add(item.id);
    state = state.copyWith(
      items: [...state.items, item],
      loaded: true,
      clearError: true,
    );
    await _persist();
    try {
      await gateway.enqueueTerminalQueue(
        key.sessionId,
        id: item.id,
        text: value,
        mode: mode,
        model: model,
      );
      _posting.remove(item.id);
      unawaited(refresh(silent: true));
      return true;
    } catch (error) {
      _posting.remove(item.id);
      final rejected = _isClearRejection(error);
      if (!ref.mounted) return !rejected;
      if (rejected) {
        state = state.copyWith(
          items: [
            for (final current in state.items)
              if (current.id != item.id) current,
          ],
          error: _failure(error).message,
        );
        await _persist();
        unawaited(refresh(silent: true));
        return false;
      }
      final message = error is RcBridgeException
          ? error.message
          : 'Chưa xác nhận được tin đã gửi. Kiểm tra terminal; app không tự gửi lại.';
      state = state.copyWith(
        items: [
          for (final current in state.items)
            current.id == item.id
                ? current.copyWith(
                    state: TerminalQueueItemState.unknown,
                    error: message,
                  )
                : current,
        ],
        clearError: true,
      );
      await _persist();
      unawaited(refresh(silent: true));
      return true;
    }
  }

  Future<bool> cancel(String itemId) async {
    if (isLocal) {
      final item = state.items.where((item) => item.id == itemId).firstOrNull;
      if (item == null) return true;
      if (item.state == TerminalQueueItemState.sending) {
        state = state.copyWith(error: 'Tin đang được giao nên chưa huỷ được.');
        return false;
      }
      _removeLocal(itemId);
      await _persist();
      return true;
    }
    final gateway = _gateway;
    if (gateway == null) {
      state = state.copyWith(
        error: 'Chưa kết nối được hàng đợi terminal của phiên này.',
      );
      return false;
    }
    if (!state.items.any((item) => item.id == itemId)) return true;
    try {
      await gateway.cancelTerminalQueueItem(key.sessionId, itemId);
      if (!ref.mounted) return true;
      state = state.copyWith(
        items: [
          for (final item in state.items)
            if (item.id != itemId) item,
        ],
        clearError: true,
      );
      await _persist();
      return true;
    } catch (error) {
      if (!ref.mounted) return false;
      if (error is RcBridgeException && error.code == 'queue_item_not_found') {
        state = state.copyWith(
          items: [
            for (final item in state.items)
              if (item.id != itemId) item,
          ],
          clearError: true,
        );
        await _persist();
        return true;
      }
      final failure = _failure(error);
      state = state.copyWith(
        items: [
          for (final item in state.items)
            item.id == itemId
                ? item.copyWith(state: failure.state, error: failure.message)
                : item,
        ],
        error: failure.message,
      );
      await _persist();
      return false;
    }
  }

  void _removeLocal(String itemId) {
    state = state.copyWith(
      items: [
        for (final item in state.items)
          if (item.id != itemId) item,
      ],
      clearError: true,
    );
  }

  void _replaceItem(TerminalQueueItem updated) {
    state = state.copyWith(
      items: [
        for (final item in state.items) item.id == updated.id ? updated : item,
      ],
    );
  }

  void attachHost(LocalQueueHost host) {
    _host = host;
    // Not synchronously: attaching happens while the chat screen is building.
    scheduleMicrotask(() {
      if (ref.mounted) unawaited(pumpLocal());
    });
  }

  void detachHost(LocalQueueHost host) {
    if (identical(_host, host)) _host = null;
  }

  /// Delivers the oldest waiting local message once the session is idle. Call
  /// it whenever the session may have become idle or the queue changed.
  Future<void> pumpLocal() async {
    if (!isLocal || _pumping || !ref.mounted) return;
    final host = _host;
    if (host == null || _hold != null || !host.idle) return;
    final next = state.items
        .where((item) => item.state == TerminalQueueItemState.queued)
        .firstOrNull;
    if (next == null) return;
    _pumping = true;
    try {
      await _deliverLocal(host, next);
    } finally {
      _pumping = false;
    }
    if (!ref.mounted) return;
    _hold = Timer(ref.read(localQueueHoldProvider), () {
      _hold = null;
      if (ref.mounted) unawaited(pumpLocal());
    });
  }

  Future<void> _deliverLocal(
    LocalQueueHost host,
    TerminalQueueItem item,
  ) async {
    _replaceItem(
      item.copyWith(state: TerminalQueueItemState.sending, clearError: true),
    );
    await _persist();
    var persisted = false;
    var sent = false;
    try {
      sent = await host.send(
        item.text,
        attachments: item.attachments,
        onPersisted: () => persisted = true,
      );
    } catch (_) {
      sent = false;
    }
    if (!ref.mounted) return;
    if (persisted || sent) {
      // The real message now lives in the chat (or its outbox), so the bubble
      // is replaced rather than duplicated.
      _removeLocal(item.id);
    } else {
      _replaceItem(
        item.copyWith(
          state: TerminalQueueItemState.failed,
          error: 'Chưa gửi được tin. Bấm Gửi lại để thử lại.',
        ),
      );
    }
    await _persist();
  }

  /// "Gửi ngay": stop the running turn, then send this message first.
  Future<bool> sendNow(String itemId) async {
    final item = state.items.where((item) => item.id == itemId).firstOrNull;
    if (item == null) return true;
    if (item.state != TerminalQueueItemState.queued) return false;
    if (isLocal) {
      final host = _host;
      if (host == null) {
        state = state.copyWith(error: 'Chưa kết nối được phiên này.');
        return false;
      }
      _hold?.cancel();
      _hold = null;
      if (!host.idle) {
        try {
          await host.abort();
        } catch (_) {
          if (ref.mounted) {
            state = state.copyWith(error: 'Không dừng được lượt đang chạy.');
          }
          return false;
        }
      }
      if (!ref.mounted) return false;
      await _deliverLocal(host, item);
      return true;
    }
    final gateway = _gateway;
    if (gateway == null) {
      state = state.copyWith(
        error: 'Chưa kết nối được hàng đợi của phiên này.',
      );
      return false;
    }
    // The bridge has no "promote" call: drop the waiting copy, then queue the
    // same text with mode now. A copy already being delivered is left alone.
    try {
      await gateway.cancelTerminalQueueItem(key.sessionId, item.id);
    } catch (error) {
      final gone =
          error is RcBridgeException && error.code == 'queue_item_not_found';
      if (!gone) {
        if (ref.mounted) state = state.copyWith(error: _failure(error).message);
        return false;
      }
    }
    if (!ref.mounted) return false;
    _removeLocal(item.id);
    final sent = await enqueue(item.text, mode: TerminalQueueMode.now);
    if (!sent && ref.mounted) {
      _replaceOrAppend(
        item.copyWith(
          state: TerminalQueueItemState.failed,
          error: state.error ?? 'Không gửi ngay được. Bấm Gửi lại để thử lại.',
        ),
      );
      await _persist();
    }
    return sent;
  }

  void _replaceOrAppend(TerminalQueueItem item) {
    state = state.copyWith(
      items: [
        for (final current in state.items)
          if (current.id != item.id) current,
        item,
      ],
    );
  }

  /// Manual resend of a `failed` item. Never automatic.
  Future<bool> retry(String itemId) async {
    final item = state.items.where((item) => item.id == itemId).firstOrNull;
    if (item == null || item.state != TerminalQueueItemState.failed) {
      return false;
    }
    if (isLocal) {
      _replaceItem(
        item.copyWith(state: TerminalQueueItemState.queued, clearError: true),
      );
      await _persist();
      unawaited(pumpLocal());
      return true;
    }
    final gateway = _gateway;
    if (gateway == null) return false;
    try {
      await gateway.cancelTerminalQueueItem(key.sessionId, item.id);
    } catch (_) {
      // A failed item may be gone from the bridge already.
    }
    if (!ref.mounted) return false;
    _removeLocal(item.id);
    final sent = await enqueue(item.text, mode: item.mode);
    if (!sent && ref.mounted) {
      _replaceOrAppend(item);
      await _persist();
    }
    return sent;
  }

  Future<void> _persist() {
    final items = [
      for (final item in state.items)
        if (item.state != TerminalQueueItemState.delivered) item,
    ];
    _writes = _writes
        .then((_) => _store.write(key.serverId, key.sessionId, items))
        .catchError((Object _) {
          if (ref.mounted) {
            state = state.copyWith(
              storageError: 'Không lưu được hàng đợi terminal trên máy.',
            );
          }
        });
    return _writes;
  }
}

/// A message still marked `sending` when the app closed is uncertain: its text
/// may already be in the terminal, so it becomes `unknown` and is never resent.
List<TerminalQueueItem> recoverTerminalQueueItems(
  List<TerminalQueueItem> saved,
) => [
  for (final item in saved)
    if (item.state == TerminalQueueItemState.sending)
      item.copyWith(
        state: TerminalQueueItemState.unknown,
        error:
            'Ứng dụng đã đóng khi tin đang gửi nên chưa chắc tin đã được giao.',
      )
    else
      item,
];

/// Removes uncertain queue entries only when a recent real user message proves
/// delivery. Each transcript message can resolve at most one queue entry.
List<TerminalQueueItem> reconcileUnknownQueueItems(
  Iterable<TerminalQueueItem> items,
  Iterable<ChatMessage> messages,
) {
  final transcript = messages.toList();
  final matchedMessageIds = <String>{};
  return [
    for (final item in items)
      if (item.state != TerminalQueueItemState.unknown ||
          _matchingUserMessage(item, transcript, matchedMessageIds) == null)
        item,
  ];
}

ChatMessage? _matchingUserMessage(
  TerminalQueueItem item,
  List<ChatMessage> messages,
  Set<String> matchedMessageIds,
) {
  final floor = item.createdAt.subtract(const Duration(seconds: 10));
  for (final message in messages) {
    final createdAt = message.info.createdAt?.toUtc();
    if (message.info.role != 'user' ||
        message.text.trim() != item.text.trim() ||
        createdAt == null ||
        createdAt.isBefore(floor) ||
        matchedMessageIds.contains(message.info.id)) {
      continue;
    }
    matchedMessageIds.add(message.info.id);
    return message;
  }
  return null;
}

/// Short reason shown on a waiting bubble. [local] marks the app-held opencode
/// queue; [liveOnTerminal] only matters for terminal-delivered items.
String terminalQueueReason(
  TerminalQueueItem item, {
  required bool liveOnTerminal,
  AgentSessionState? sessionState,
  bool waitingForPermission = false,
  bool waitingForQuestion = false,
  bool local = false,
}) {
  final viaTerminal =
      !local && (item.deliverer == null || item.deliverer == 'terminal');
  if (item.state == TerminalQueueItemState.unknown) {
    return local
        ? 'Không xác nhận được tin đã giao. Kiểm tra lịch sử chat; app không tự gửi lại.'
        : 'Không xác nhận được tin đã giao. Kiểm tra terminal; app không tự gửi lại.';
  }
  if (item.state == TerminalQueueItemState.failed) {
    return item.error ??
        (viaTerminal
            ? 'Gửi thất bại; chữ có thể còn trong ô nhập terminal.'
            : 'Gửi thất bại.');
  }
  if (item.state == TerminalQueueItemState.sending) {
    return viaTerminal ? 'Đang gửi tới terminal…' : 'Đang giao tin…';
  }
  if (item.state == TerminalQueueItemState.delivered) return 'Đã giao.';
  if (viaTerminal && !liveOnTerminal) {
    return 'Terminal không còn mở; tin chờ đến khi phiên rcc mở lại.';
  }
  switch (item.reason) {
    case 'terminal_draft':
      return item.mode == TerminalQueueMode.now
          ? 'Terminal đang có chữ gõ dở nên chưa dừng được.'
          : 'Terminal đang có chữ gõ dở; sẽ gửi khi ô nhập trống.';
    case 'permission_prompt':
      return 'Terminal đang chờ phê duyệt quyền nên chưa dừng được.';
    case 'waiting_response':
      return 'Lượt chạy chưa có phản hồi nên chưa dừng được.';
  }
  if (waitingForPermission) {
    return 'Đang chờ bạn phê duyệt quyền.';
  }
  if (waitingForQuestion) return 'Đang chờ bạn trả lời câu hỏi.';
  if (sessionState == AgentSessionState.waiting) {
    return 'Agent đang chờ bạn phản hồi.';
  }
  if (sessionState == AgentSessionState.running) {
    return item.mode == TerminalQueueMode.now
        ? 'Đang dừng lượt hiện tại để gửi ngay…'
        : 'Agent đang chạy; sẽ gửi khi rảnh.';
  }
  return viaTerminal ? 'Đang chuyển vào terminal…' : 'Sắp giao tin…';
}

/// Items to draw as bubbles. A delivered item stays until its real message is
/// in the chat (or a short time passed), so the swap neither flashes nor
/// duplicates.
List<TerminalQueueItem> visibleQueueItems(
  List<TerminalQueueItem> items, {
  required Iterable<ChatMessage> messages,
  required Map<String, DateTime> deliveredAt,
  DateTime? now,
}) {
  final clock = now ?? DateTime.now();
  bool shown(TerminalQueueItem item) {
    if (item.state != TerminalQueueItemState.delivered) return true;
    final since = deliveredAt[item.id];
    if (since == null || clock.difference(since) > deliveredBubbleLinger) {
      return false;
    }
    final text = item.text.trim();
    final floor = item.createdAt.subtract(const Duration(seconds: 10));
    return !messages.any(
      (message) =>
          message.info.role == 'user' &&
          message.text.trim() == text &&
          (message.info.createdAt?.toUtc().isAfter(floor) ?? true),
    );
  }

  return [
    for (final item in items)
      if (shown(item)) item,
  ];
}

/// Whether Send should put the message in the queue instead of sending it
/// straight away. Every active session queues; an idle one sends directly,
/// unless earlier messages are still waiting (to keep their order).
///
/// * opencode ([local]) queues in the app, so it only needs the live state.
/// * Bridges reporting `messageQueue` queue for every backend.
/// * Older bridges (`terminalQueue` only) queue just for a live terminal which
///   can take typed input ([injectable]) — the previous behaviour.
bool routeThroughQueue({
  required bool local,
  required bool messageQueue,
  required bool terminalQueue,
  required bool busy,
  required AgentSessionState? sessionState,
  required bool hasRequests,
  required bool liveOnTerminal,
  required String? liveKind,
  required bool? injectable,
  required bool hasWaitingItems,
}) {
  if (hasWaitingItems && (local || messageQueue)) return true;
  if (!local && !messageQueue) {
    return terminalQueueActive(
      capability: terminalQueue,
      liveOnTerminal: liveOnTerminal,
      injectable: injectable,
    );
  }
  return busy ||
      hasRequests ||
      sessionState == AgentSessionState.running ||
      sessionState == AgentSessionState.waiting ||
      (!local && (liveOnTerminal || liveKind != null));
}

bool terminalQueueActive({
  required bool capability,
  required bool liveOnTerminal,
  required bool? injectable,
}) => capability && liveOnTerminal && injectable == true;

bool _isClearRejection(Object error) =>
    error is RcBridgeException &&
    error.status != null &&
    error.status! >= 400 &&
    error.status! < 500;

({TerminalQueueItemState state, String message}) _failure(Object error) {
  if (error is RcBridgeException) {
    return switch (error.code) {
      'queue_item_sending' => (
        state: TerminalQueueItemState.sending,
        message: 'Tin đang được gửi nên chưa huỷ được.',
      ),
      'queue_full' => (
        state: TerminalQueueItemState.failed,
        message: 'Hàng đợi terminal đã đầy. Hãy chờ hoặc huỷ bớt tin.',
      ),
      'terminal_unavailable' => (
        state: TerminalQueueItemState.failed,
        message: 'Terminal không còn mở. Mở lại phiên bằng rcc rồi thử lại.',
      ),
      _ => (state: TerminalQueueItemState.failed, message: error.message),
    };
  }
  return (
    state: TerminalQueueItemState.failed,
    message: 'Không gửi được tin vào hàng đợi terminal.',
  );
}

String _message(Object error, String fallback) {
  if (error is RcBridgeException) return error.message;
  if (error is StateError) return error.message;
  return fallback;
}
