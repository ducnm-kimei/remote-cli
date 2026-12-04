import '../../features/lanes/lane_transition.dart';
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
        final lane = transition.before.lanes[intent.sessionId];
        identity =
            '${(lane?.busySince ?? transition.after.lanes[intent.sessionId]?.busySince ?? lane?.updatedAt)?.microsecondsSinceEpoch}';
      case NotificationKind.error:
        identity = '${transition.event.receivedAt?.microsecondsSinceEpoch}';
      case NotificationKind.progress:
        // The todo diff ignores identical events; a later return to the same
        // step is still meaningful and must update the existing notification.
        return true;
    }
    return _reported.add(
      '${intent.serverId}:${intent.sessionId}:${intent.kind.name}:$identity',
    );
  }
}
