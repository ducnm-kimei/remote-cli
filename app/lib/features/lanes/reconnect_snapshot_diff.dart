import '../../core/opencode/opencode_event.dart';
import 'lane_state.dart';

List<OpencodeEvent> reconnectSnapshotDiff(
  LaneState before,
  LaneState after, {
  DateTime? receivedAt,
}) {
  final timestamp = receivedAt ?? DateTime.now().toUtc();
  final events = <OpencodeEvent>[];
  for (final lane in after.lanes.values) {
    final previous = before.lanes[lane.id];
    if (previous == null) {
      events.add(
        OpencodeEvent(
          type: 'session.created',
          directory: lane.directory,
          properties: {
            'info': {
              'id': lane.id,
              'projectID': lane.projectId,
              'directory': lane.directory,
              'title': lane.title,
            },
          },
          receivedAt: timestamp,
        ),
      );
    } else if (previous.status == LaneStatus.busy &&
        lane.status == LaneStatus.idle) {
      events.add(
        OpencodeEvent(
          type: 'session.status',
          directory: lane.directory,
          properties: {
            'sessionID': lane.id,
            'status': {'type': 'idle'},
          },
          receivedAt: timestamp,
        ),
      );
    }
  }
  for (final entry in after.permissionDetails.entries) {
    if (before.permissionDetails.containsKey(entry.key)) continue;
    events.add(
      OpencodeEvent(
        type: 'permission.asked',
        directory: after.lanes[after.permissions[entry.key]]?.directory,
        properties: entry.value,
        receivedAt: timestamp,
      ),
    );
  }
  for (final entry in after.questionDetails.entries) {
    if (before.questionDetails.containsKey(entry.key)) continue;
    events.add(
      OpencodeEvent(
        type: 'question.asked',
        directory: after.lanes[after.questions[entry.key]]?.directory,
        properties: entry.value,
        receivedAt: timestamp,
      ),
    );
  }
  return List.unmodifiable(events);
}
