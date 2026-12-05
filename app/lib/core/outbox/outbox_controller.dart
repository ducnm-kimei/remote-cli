import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/handoff/handoff_controller.dart';
import '../../features/lanes/lanes_controller.dart';
import '../../features/progress/progress_prompt.dart';
import '../opencode/message_id.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_diagnostics.dart';
import '../opencode/opencode_event.dart';
import '../opencode/request_failure.dart';
import '../storage/outbox_store.dart';
import 'outbox_item.dart';

export 'outbox_item.dart';

final outboxClockProvider = Provider<DateTime Function()>(
  (ref) =>
      () => DateTime.now().toUtc(),
);
final outboxTimerProvider = Provider<Timer Function(Duration, void Function())>(
  (ref) =>
      (duration, callback) => Timer(duration, callback),
);
final outboxLogProvider = Provider<void Function(Map<String, Object?>)>(
  (ref) =>
      (event) => developer.log(jsonEncode(event), name: 'rc.chat'),
);

// Retained for the lifetime of the server's provider container, independently of
// chat routes and Riverpod's offscreen listener pausing.
final outboxControllerProvider =
    NotifierProvider.family<OutboxController, OutboxState, String>(
      OutboxController.new,
    );

class OutboxController extends Notifier<OutboxState> {
  OutboxController(this.serverId);
  final String serverId;
  static const confirmationTimeout = Duration(minutes: 10);
  static const _endpoint = 'POST /session/{id}/prompt_async';
  late OutboxStore _store;
  late Future<void> _restoring;
  Future<void> _writes = Future.value();
  final _durable = <String>{};
  final _operations = <String, Future<bool>>{};
  final _sessions = <String>{};
  final _submitted = <String>{};
  final _reconcile = <String>{};
  final _deferred = <String>{};
  OpencodeClient? _client;
  int _generation = 0;
  Timer? _expiry;

  @override
  OutboxState build() {
    _store = ref.read(outboxStoreProvider);
    final clientSubscription = ref.container.listen(
      laneClientProvider(serverId),
      (_, _) => scheduleMicrotask(() {
        if (ref.mounted) _setClient(ref.read(laneClientProvider(serverId)));
      }),
    );
    final events = ref
        .read(lanesControllerProvider(serverId).notifier)
        .events
        .listen(_onEvent);
    ref.onDispose(() {
      _generation++;
      _expiry?.cancel();
      clientSubscription.close();
      unawaited(events.cancel());
    });
    // Start the storage read now; enqueue never waits on network or metadata
    // before placing the user's text in the serialized storage write queue.
    _restoring = _restore();
    scheduleMicrotask(() {
      if (ref.mounted) _setClient(ref.read(laneClientProvider(serverId)));
    });
    return OutboxState();
  }

  Future<void> get restored => _restoring;

  Future<void> _restore() async {
    try {
      final saved = await _store.read(serverId);
      if (!ref.mounted) return;
      final recovered = [
        for (final item in saved)
          if (item.status == OutboxStatus.sending)
            item.copyWith(status: OutboxStatus.uncertain)
          else
            item,
      ];
      _durable.addAll(recovered.map((item) => item.messageId));
      state = state.copyWith(
        loaded: true,
        items: {
          for (final item in recovered) item.messageId: item,
          for (final item in state.items) item.messageId: item,
        }.values.toList(),
      );
      for (final item in recovered) {
        _log(item, 'restored');
      }
      _readyToReconcile();
      _scheduleExpiry();
      _drain();
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          storageError:
              'Không đọc được hàng đợi. Nội dung nhập vẫn được giữ lại.',
        );
      }
    }
  }

  // Callers may await just persistence (new-session sheet), or persistence plus
  // an HTTP attempt (chat's existing send/retry contract).
  Future<String> enqueue({
    required String sessionId,
    required String directory,
    required String text,
    ChatModel? model,
    String? agent,
    void Function()? onPersisted,
  }) {
    if (text.trim().isEmpty) throw ArgumentError('Tin nhắn trống.');
    final item = OutboxItem(
      serverId: serverId,
      sessionId: sessionId,
      directory: directory,
      messageId: newMessageId(),
      text: text.trim(),
      createdAt: ref.read(outboxClockProvider)(),
      model: model,
      agent: agent,
    );
    state = state.copyWith(items: [...state.items, item]);
    _log(item, 'queued');
    final saving = _persist();
    return saving
        .then((_) {
          if (ref.mounted) {
            _durable.add(item.messageId);
            onPersisted?.call();
            // The caller can acquire the send slot before this automatic drain.
            scheduleMicrotask(_drain);
          }
          return item.messageId;
        })
        .catchError((Object error) {
          if (ref.mounted) {
            _put(
              item.copyWith(
                status: OutboxStatus.failed,
                lastError: 'Chưa lưu được tin nhắn. Hãy thử lại.',
              ),
            );
          }
          throw error;
        });
  }

  Future<void> _persist() {
    final write = _writes.then((_) async {
      await _restoring;
      if (!ref.mounted) return;
      // Never overwrite a queue that failed to load.
      if (!state.loaded) throw StateError('Hàng đợi chưa đọc được.');
      await _store.write(serverId, state.items);
      if (ref.mounted && state.storageError != null) {
        state = state.copyWith(clearError: true);
      }
    });
    _writes = write.catchError((Object _) {
      if (ref.mounted) {
        state = state.copyWith(
          storageError:
              'Không lưu được hàng đợi. Hãy thử lại trước khi rời app.',
        );
      }
    });
    return write;
  }

  void _saveLater() => unawaited(_persist().catchError((Object _) {}));

  OutboxItem? item(String id) =>
      state.items.where((item) => item.messageId == id).firstOrNull;

  void _put(OutboxItem next) {
    final old = item(next.messageId);
    if (old == null) return; // A confirmation always wins over late HTTP.
    state = state.copyWith(
      items: [
        for (final item in state.items)
          if (item.messageId == next.messageId) next else item,
      ],
    );
    if (old.status != next.status) {
      _log(next, next.status.name, from: old.status);
    }
    _scheduleExpiry();
  }

  void _setClient(OpencodeClient? client) {
    if (identical(_client, client)) return;
    _client = client;
    _generation++;
    for (final id in _operations.keys) {
      final current = item(id);
      if (current == null || current.status != OutboxStatus.sending) continue;
      _put(
        current.copyWith(
          status: _submitted.contains(id)
              ? OutboxStatus.uncertain
              : OutboxStatus.queued,
        ),
      );
      _saveLater();
    }
    if (client != null) {
      _readyToReconcile();
      _drain();
    }
  }

  void _readyToReconcile() {
    _deferred.clear();
    _reconcile.addAll(
      state.items
          .where(
            (item) =>
                item.status == OutboxStatus.uncertain ||
                item.status == OutboxStatus.accepted,
          )
          .map((item) => item.messageId),
    );
  }

  void _onEvent(OpencodeEvent event) {
    if (!ref.mounted) return;
    if (event.type == 'reconnecting') {
      _setClient(null);
    } else if (event.type == 'server.connected' ||
        event.type == 'reconnected') {
      _setClient(ref.read(laneClientProvider(serverId)));
      _readyToReconcile();
      _drain();
    } else if (event.type == 'message.updated') {
      final info = MessageInfo.fromJson(jsonObject(event.properties['info']));
      final pending = item(info.id);
      if (pending != null &&
          info.role == 'user' &&
          info.sessionId == pending.sessionId) {
        confirmMessages([
          pending.message.copyWith(
            info: info,
            delivery: MessageDelivery.confirmed,
          ),
        ]);
      }
    } else if (event.type == 'session.error') {
      final pending = state.items
          .where(
            (item) =>
                item.sessionId == event.sessionID &&
                item.attempts > 0 &&
                item.status != OutboxStatus.queued &&
                item.status != OutboxStatus.failed,
          )
          .lastOrNull;
      if (pending != null) {
        _put(
          pending.copyWith(
            status: OutboxStatus.failed,
            lastError: 'Model gặp lỗi. Kiểm tra model/provider rồi gửi lại.',
          ),
        );
        _saveLater();
      }
    }
  }

  void confirmMessages(Iterable<ChatMessage> messages) {
    final confirmed = <ChatMessage>[];
    for (final message in messages) {
      final pending = item(message.info.id);
      if (pending == null ||
          message.info.role != 'user' ||
          message.info.sessionId != pending.sessionId) {
        continue;
      }
      confirmed.add(message.copyWith(delivery: MessageDelivery.confirmed));
      _log(pending, 'confirmed', from: pending.status);
      _durable.remove(pending.messageId);
      _reconcile.remove(pending.messageId);
    }
    if (confirmed.isEmpty) return;
    final ids = confirmed.map((message) => message.info.id).toSet();
    final cache = mergeChatMessages(state.confirmed, confirmed);
    state = state.copyWith(
      items: state.items
          .where((item) => !ids.contains(item.messageId))
          .toList(),
      confirmed: cache.length > 100 ? cache.sublist(cache.length - 100) : cache,
    );
    _scheduleExpiry();
    _saveLater();
  }

  void _drain() {
    if (!ref.mounted || !state.loaded || _client == null) return;
    for (final pending in state.items) {
      if (!_durable.contains(pending.messageId) ||
          _deferred.contains(pending.messageId) ||
          _sessions.contains(pending.sessionId)) {
        continue;
      }
      if (pending.status == OutboxStatus.queued ||
          _reconcile.contains(pending.messageId)) {
        unawaited(deliver(pending.messageId));
      }
    }
  }

  Future<bool> retry(String id) async {
    final pending = item(id);
    if (pending == null ||
        (pending.status != OutboxStatus.failed &&
            pending.status != OutboxStatus.uncertain)) {
      return false;
    }
    if (_operations[id] case final operation?) return operation;
    // Uncertain messages must be reconciled even for an explicit retry.
    if (pending.status == OutboxStatus.uncertain) {
      _reconcile.add(id);
    } else {
      _put(pending.copyWith(status: OutboxStatus.queued, clearError: true));
    }
    await _persist();
    _durable.add(id);
    return deliver(id);
  }

  Future<bool> deliver(String id) {
    if (_operations[id] case final operation?) return operation;
    final pending = item(id);
    if (pending == null) return Future.value(true);
    if (_client == null || !_durable.contains(id)) return Future.value(true);
    if (pending.status == OutboxStatus.failed) return Future.value(false);
    if (_sessions.contains(pending.sessionId)) return Future.value(true);
    final completion = Completer<bool>();
    _operations[id] = completion.future;
    _sessions.add(pending.sessionId);
    unawaited(() async {
      try {
        completion.complete(await _deliver(id, _client!, _generation));
      } catch (_) {
        // Storage failures leave text in the queue and never start HTTP.
        final pending = ref.mounted ? item(id) : null;
        if (pending != null) {
          _put(
            pending.copyWith(
              status: OutboxStatus.failed,
              lastError:
                  'Chưa lưu được trạng thái gửi. Hãy kiểm tra rồi gửi lại.',
            ),
          );
        }
        completion.complete(false);
      } finally {
        _operations.remove(id);
        _sessions.remove(pending.sessionId);
        _submitted.remove(id);
        if (ref.mounted) scheduleMicrotask(_drain);
      }
    }());
    return completion.future;
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  Future<bool> _deliver(
    String id,
    OpencodeClient client,
    int generation,
  ) async {
    var pending = item(id)!;
    if (pending.status == OutboxStatus.uncertain ||
        pending.status == OutboxStatus.accepted) {
      if (!_reconcile.remove(id)) return true;
      try {
        await _checkHistory(pending, client, generation);
        if (!_current(generation)) return false;
        if (item(id) == null) return true;
        if (pending.status == OutboxStatus.accepted && !_expired(pending)) {
          return true;
        }
      } catch (error) {
        if (_current(generation) && item(id) != null) {
          _put(
            pending.copyWith(
              lastError: 'Chưa kiểm tra được lịch sử. Sẽ thử khi kết nối lại.',
            ),
          );
          await _persist();
        }
        return false; // A failed history read is never proof of absence.
      }
    }
    if (!_current(generation) || item(id) == null) return false;
    if (item(id)?.status == OutboxStatus.failed) return false;
    pending = item(id)!.copyWith(
      status: OutboxStatus.sending,
      attempts: pending.attempts + 1,
      clearError: true,
    );
    _put(pending);
    await _persist();
    if (!_current(generation) || item(id) == null) return false;
    var submitted = false;
    try {
      if (pending.model == null || pending.agent == null) {
        final options = await client.chatOptions(directory: pending.directory);
        if (!_current(generation) || item(id) == null) return false;
        pending = pending.copyWith(
          model: pending.model ?? options.defaultModel,
          agent: pending.agent ?? options.defaultAgent,
        );
        _put(pending);
        await _persist();
      }
      if (!_current(generation) || item(id) == null) return false;
      final moved = await ref
          .read(handoffControllerProvider(serverId).notifier)
          .beforeSend(
            pending.sessionId,
            pending.text,
            model: pending.model,
            agent: pending.agent,
          );
      if (!ref.mounted) return false;
      if (moved) {
        await _remove(id, 'handed_off');
        return true;
      }
      if (!_current(generation) || item(id) == null) return false;
      final system = await ref.read(progressPromptProvider.future);
      if (!_current(generation) || item(id) == null) return false;
      submitted = true;
      _submitted.add(id);
      _trace('prompt.started', pending);
      await client
          .promptAsync(
            pending.sessionId,
            directory: pending.directory,
            text: pending.text,
            messageId: id,
            model: pending.model,
            agent: pending.agent,
            system: system,
          )
          .timeout(client.timeout);
      if (!ref.mounted) return false;
      if (item(id) == null) return true;
      if (!_current(generation)) return false;
      if (item(id)?.status == OutboxStatus.failed) return false;
      _put(
        pending.copyWith(
          status: OutboxStatus.accepted,
          acceptedAt: ref.read(outboxClockProvider)(),
        ),
      );
      await _persist();
      _trace('prompt.accepted', pending);
      return true;
    } catch (error) {
      if (!ref.mounted) return false;
      if (item(id) == null) return true;
      if (!_current(generation)) return false;
      final failure = OpencodeRequestFailure.from(error, endpoint: _endpoint);
      _trace('prompt.failed', pending, failure: failure);
      final status = failure.retryable
          ? submitted
                ? OutboxStatus.uncertain
                : OutboxStatus.queued
          : OutboxStatus.failed;
      _put(pending.copyWith(status: status, lastError: '$failure'));
      await _persist();
      // Do not spin on a preflight/network failure while the same client is up.
      if (status == OutboxStatus.queued) _deferred.add(id);
      return false;
    }
  }

  Future<void> _checkHistory(
    OutboxItem pending,
    OpencodeClient client,
    int generation,
  ) async {
    final cursors = <String>{};
    final ids = <String>{};
    String? cursor;
    var limit = 100;
    while (_current(generation)) {
      final page = await client
          .messagePage(
            pending.sessionId,
            directory: pending.directory,
            before: cursor,
            limit: limit,
          )
          .timeout(client.timeout);
      if (!_current(generation)) return;
      confirmMessages(page.messages);
      if (item(pending.messageId) == null || !page.hasMore) return;
      final newIds = page.messages
          .where((message) => ids.add(message.info.id))
          .length;
      final next = page.nextCursor;
      if (next != null) {
        if (!cursors.add(next)) throw const FormatException('Cursor lặp lại.');
        cursor = next;
      } else {
        // Older v1 servers expose a growing limit instead of an opaque cursor.
        // A stalled window cannot prove that the pending ID is absent.
        if (newIds == 0) throw const FormatException('Lịch sử chưa đầy đủ.');
        cursor = null;
        limit += 100;
      }
    }
  }

  Future<void> discard(String id) async {
    if (item(id)?.status != OutboxStatus.failed) return;
    await _remove(id, 'discarded');
  }

  Future<void> _remove(String id, String event) async {
    final pending = item(id);
    if (pending == null) return;
    state = state.copyWith(
      items: state.items.where((item) => item.messageId != id).toList(),
    );
    try {
      await _persist();
      _durable.remove(id);
      _reconcile.remove(id);
      _log(pending, event, from: pending.status);
    } catch (_) {
      if (ref.mounted && item(id) == null) {
        state = state.copyWith(items: [...state.items, pending]);
      }
      rethrow;
    }
  }

  bool _expired(OutboxItem item) =>
      ref
          .read(outboxClockProvider)()
          .difference(item.acceptedAt ?? item.createdAt) >=
      confirmationTimeout;

  void _scheduleExpiry() {
    _expiry?.cancel();
    final accepted = state.items.where(
      (item) => item.status == OutboxStatus.accepted,
    );
    if (accepted.isEmpty) return;
    final now = ref.read(outboxClockProvider)();
    final deadline = accepted
        .map(
          (item) =>
              (item.acceptedAt ?? item.createdAt).add(confirmationTimeout),
        )
        .reduce((a, b) => a.isBefore(b) ? a : b);
    _expiry = ref.read(outboxTimerProvider)(
      deadline.isBefore(now) ? Duration.zero : deadline.difference(now),
      () {
        if (!ref.mounted) return;
        for (final item in state.items.toList()) {
          if (item.status == OutboxStatus.accepted && _expired(item)) {
            _put(item.copyWith(status: OutboxStatus.uncertain));
          }
        }
        _saveLater();
        _scheduleExpiry();
      },
    );
  }

  void _trace(
    String event,
    OutboxItem item, {
    OpencodeRequestFailure? failure,
  }) => ref.read(opencodeDiagnosticsProvider)(
    OpencodeDiagnostic(
      event: event,
      serverId: serverId,
      sessionId: item.sessionId,
      directory: item.directory,
      endpoint: failure?.endpoint ?? _endpoint,
      messageId: item.messageId,
      model: item.model,
      failure: failure,
    ),
  );

  void _log(OutboxItem item, String event, {OutboxStatus? from}) =>
      ref.read(outboxLogProvider)({
        'event': 'outbox.$event',
        'serverId': serverId,
        'sessionId': item.sessionId,
        'messageId': item.messageId,
        'length': item.text.length,
        'from': ?from?.name,
        'state': item.status.name,
        'attempts': item.attempts,
      });
}
