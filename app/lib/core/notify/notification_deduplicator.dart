import 'dart:convert';

import '../../features/lanes/lane_transition.dart';
import 'notification_identity.dart';
import 'notification_intent.dart';

// The same identity is used for live events and snapshot recovery. Keep this for
// the app lifetime so repeated reconnects cannot repeat a request/completion.
class NotificationDeduplicator {
  final _reported = <String>{};

  bool accept(NotificationIntent intent, LaneTransition transition) {
    String identity;
    switch (intent.kind) {
      case NotificationKind.permission || NotificationKind.question:
        identity = intent.requestId ?? '';
      case NotificationKind.created:
      case NotificationKind.handoff:
        identity = intent.sessionId;
      case NotificationKind.idle:
      case NotificationKind.error:
        identity =
            intent.requestId ??
            intent.runId ??
            notificationRunId(
              event: transition.event,
              before: transition.before,
              after: transition.after,
            );
      case NotificationKind.stale:
        identity =
            intent.runId ??
            notificationRunId(
              event: transition.event,
              before: transition.before,
              after: transition.after,
            );
      case NotificationKind.progress:
        // The todo diff ignores identical events; a later return to the same
        // step is still meaningful and must update the existing notification.
        return true;
    }
    return _reported.add(
      jsonEncode([
        intent.serverId,
        intent.sessionId,
        intent.kind.name,
        identity,
      ]),
    );
  }
}
