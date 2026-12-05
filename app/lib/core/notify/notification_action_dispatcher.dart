import 'dart:async';

import '../bridge/rc_bridge_client.dart';
import '../opencode/opencode_client.dart';
import 'notification_intent.dart';
import 'pending_action_queue.dart';

class NotificationActionDispatcher {
  NotificationActionDispatcher({
    required this.queue,
    required this.clientFor,
    required this.onSent,
    required this.onExpired,
    required this.onFailure,
  });

  final PendingActionQueue queue;
  final OpencodeClient? Function(NotificationPayload) clientFor;
  final Future<void> Function(PendingNotificationAction) onSent;
  final Future<void> Function(PendingNotificationAction) onExpired;
  final Future<void> Function(PendingNotificationAction) onFailure;
  final _completed = <String>{};
  Future<void> _tail = Future.value();

  Future<void> _serial(Future<void> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> handle(PendingNotificationAction action) => _serial(() async {
    if (_completed.contains(action.requestKey)) return;
    try {
      await queue.enqueue(action);
      // Use the first persisted choice if the same request was tapped twice.
      final saved = (await queue.read())
          .where((item) => item.requestKey == action.requestKey)
          .first;
      await _send(saved, reportUnavailable: true);
    } catch (_) {
      await onFailure(action);
    }
  });

  Future<void> drain() => _serial(() async {
    for (final action in await queue.read()) {
      await _send(action);
    }
  });

  Future<void> _send(
    PendingNotificationAction action, {
    bool reportUnavailable = false,
  }) async {
    if (_completed.contains(action.requestKey)) {
      await queue.remove(action);
      return;
    }
    final client = clientFor(action.target);
    if (client == null) {
      if (reportUnavailable) await onFailure(action);
      return;
    }
    var expired = false;
    try {
      if (action.kind == NotificationKind.permission) {
        await client.replyPermission(
          action.requestId,
          PermissionReply.values.byName(action.value),
          directory: action.directory,
        );
      } else {
        await client.replyQuestion(action.requestId, [
          [action.value],
        ], directory: action.directory);
      }
    } on OpencodeHttpException catch (error) {
      if (error.statusCode != 404) {
        await onFailure(action);
        return;
      }
      expired = true;
    } on RcBridgeException catch (error) {
      if (error.status != 404) {
        await onFailure(action);
        return;
      }
      expired = true;
    } catch (_) {
      await onFailure(action);
      return;
    }
    _completed.add(action.requestKey);
    await queue.remove(action);
    await (expired ? onExpired(action) : onSent(action));
  }
}
