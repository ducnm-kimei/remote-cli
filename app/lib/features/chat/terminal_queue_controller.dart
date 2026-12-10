import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/message_id.dart';
import '../../core/storage/terminal_queue_store.dart';
import '../../core/terminal/terminal_queue_gateway.dart';
import '../lanes/lanes_controller.dart';

typedef TerminalQueueKey = ({String serverId, String sessionId});

final terminalQueueGatewayProvider =
    Provider.family<TerminalQueueGateway?, TerminalQueueKey>((ref, key) {
      final shared = ref.watch(laneClientProvider(key.serverId));
      if (!capabilitiesFor(shared, key.sessionId).terminalQueue) return null;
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
  });

  final List<TerminalQueueItem> items;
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
  }) => TerminalQueueState(
    items: items ?? this.items,
    loaded: loaded ?? this.loaded,
    injectable: clearInjectable ? null : injectable ?? this.injectable,
    synced: synced ?? this.synced,
    refreshing: refreshing ?? this.refreshing,
    error: clearError ? null : error ?? this.error,
    storageError: clearStorageError ? null : storageError ?? this.storageError,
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

  @override
  TerminalQueueState build() {
    _store = ref.read(terminalQueueStoreProvider);
    _gateway = ref.read(terminalQueueGatewayProvider(key));
    ref.listen(terminalQueueGatewayProvider(key), (_, next) {
      _gateway = next;
      if (next != null) unawaited(refresh(silent: true));
    });
    ref.onDispose(() => _generation++);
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
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          loaded: true,
          storageError: 'Không đọc được hàng đợi terminal. Tin đang chờ có thể không hiện đủ.',
        );
      }
    }
  }

  Future<void> refresh({bool silent = false}) {
    if (_inFlight case final pending?) return pending;
    late final Future<void> tracked;
    tracked = _runRefresh(silent: silent).whenComplete(() {
      if (identical(_inFlight, tracked)) _inFlight = null;
    });
    _inFlight = tracked;
    return tracked;
  }

  Future<void> _runRefresh({required bool silent}) async {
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
      state = state.copyWith(
        items: [
          for (final item in snapshot.items)
            if (item.state != TerminalQueueItemState.delivered) item,
          for (final item in state.items)
            if (!serverIds.contains(item.id) &&
                (item.state == TerminalQueueItemState.sending ||
                    _posting.contains(item.id) ||
                    item.state.needsAttention))
              item,
        ],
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

  Future<bool> enqueue(
    String text, {
    TerminalQueueMode mode = TerminalQueueMode.idle,
  }) async {
    final value = text.trim();
    if (value.isEmpty) return false;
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

String terminalQueueReason(
  TerminalQueueItem item, {
  required bool liveOnTerminal,
  AgentSessionState? sessionState,
  bool waitingForPermission = false,
}) {
  if (item.state == TerminalQueueItemState.unknown) {
    return 'Không xác nhận được tin đã giao. Kiểm tra terminal; app không tự gửi lại.';
  }
  if (item.state == TerminalQueueItemState.failed) {
    return item.error ?? 'Gửi thất bại; chữ có thể còn trong ô nhập terminal.';
  }
  if (!liveOnTerminal) {
    return 'Terminal không còn mở; tin chờ đến khi phiên rcc mở lại.';
  }
  switch (item.reason) {
    case 'terminal_draft':
      return 'Terminal đang có chữ gõ dở nên chưa dừng được.';
    case 'permission_prompt':
      return 'Terminal đang chờ phê duyệt quyền nên chưa dừng được.';
    case 'waiting_response':
      return 'Lượt chạy chưa có phản hồi nên chưa dừng được.';
  }
  if (waitingForPermission || sessionState == AgentSessionState.waiting) {
    return 'Đang chờ bạn phê duyệt quyền.';
  }
  if (sessionState == AgentSessionState.running) return 'Agent đang chạy.';
  return 'Terminal đang bận hoặc đang gõ dở.';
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
