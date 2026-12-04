import 'notification_intent.dart';

/// Pure fixed-window coalescing: a stream of updates cannot postpone delivery
/// indefinitely. A completion can discard the batch before its timer fires.
class ProgressNotifications {
  static const window = Duration(seconds: 30);
  final _pending = <String, NotificationIntent>{};

  bool add(NotificationIntent intent) {
    final key = intent.target.threadIdentifier;
    final previous = _pending[key];
    _pending[key] = intent.body.isEmpty && previous != null
        ? intent.withBody(previous.body)
        : intent;
    return previous == null;
  }

  NotificationIntent? take(String key) => _pending.remove(key);
  void clear() => _pending.clear();
}
