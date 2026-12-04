import '../../features/lanes/lane_state.dart';
import '../opencode/models.dart';
import '../opencode/opencode_event.dart';

// Live and recovered events share the run's start, never their receive time.
String notificationRunId({
  required OpencodeEvent event,
  required LaneState before,
  required LaneState after,
}) {
  final explicit =
      jsonString(event.properties['runID']) ??
      jsonString(event.properties['runId']);
  if (explicit != null && explicit.isNotEmpty) return explicit;
  final previous = before.lanes[event.sessionID];
  final current = after.lanes[event.sessionID];
  final start =
      previous?.busySince ??
      current?.busySince ??
      previous?.updatedAt ??
      current?.updatedAt;
  return start?.microsecondsSinceEpoch.toString() ?? 'unknown';
}
