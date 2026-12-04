import 'dart:convert';

import '../storage/secure_store.dart';
import 'notification_intent.dart';

class PendingActionQueue {
  PendingActionQueue(this.store);
  static const storageKey = 'pending_actions.v1';
  final SecureStore store;
  Future<void> _tail = Future.value();

  // Serialize read/modify/write, including simultaneous background callbacks.
  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<List<PendingNotificationAction>> read() => _serial(_read);

  Future<List<PendingNotificationAction>> _read() async {
    final encoded = await store.read(storageKey);
    if (encoded == null) return [];
    final json = jsonDecode(encoded);
    if (json is! List) {
      throw const FormatException('Hàng đợi hành động không hợp lệ.');
    }
    return [
      for (final value in json)
        ?PendingNotificationAction.decode(jsonEncode(value)),
    ];
  }

  Future<void> enqueue(PendingNotificationAction action) => _serial(() async {
    final pending = await _read();
    // A request may only be answered once; repeated taps retain the first choice.
    if (pending.any((item) => item.requestKey == action.requestKey)) return;
    await _write([...pending, action]);
  });

  Future<void> remove(PendingNotificationAction action) => _serial(() async {
    final pending = await _read();
    await _write(
      pending.where((item) => item.requestKey != action.requestKey).toList(),
    );
  });

  Future<void> _write(List<PendingNotificationAction> actions) => store.write(
    storageKey,
    '[${actions.map((item) => item.encode()).join(',')}]',
  );
}
