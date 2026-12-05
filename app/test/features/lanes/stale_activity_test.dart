import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  final started = DateTime.utc(2026, 12, 5);
  final project = OpencodeProject(id: 'project', worktree: '/repo');

  LaneState snapshot(
    DateTime updated, {
    Map<String, DateTime> activityAt = const {},
  }) => laneSnapshot(
    projects: [project],
    sessions: [
      OpencodeSession(
        id: 'lane',
        projectId: 'project',
        directory: '/repo',
        updatedAt: updated,
      ),
    ],
    statuses: const {'lane': OpencodeSessionStatus(type: 'busy')},
    permissions: const [],
    questions: const [],
    previous: LaneState(),
    activityAt: activityAt,
  );

  test('snapshot uses latest message activity rather than title timestamp', () {
    final messageAt = started.add(const Duration(minutes: 4));
    final titleUpdatedAt = started.add(const Duration(minutes: 30));
    final state = snapshot(titleUpdatedAt, activityAt: {'lane': messageAt});

    expect(state.lanes['lane']!.lastActivityAt, messageAt);
  });

  test('title updates do not reset inactivity; message deltas do', () {
    final initial = snapshot(started, activityAt: {'lane': started});
    final titleUpdatedAt = started.add(const Duration(minutes: 12));
    final renamed = apply(
      initial,
      OpencodeEvent(
        type: 'session.updated',
        properties: {
          'sessionID': 'lane',
          'info': {
            'id': 'lane',
            'title': 'Renamed',
            'time': {'updated': titleUpdatedAt.millisecondsSinceEpoch},
          },
        },
        receivedAt: titleUpdatedAt,
      ),
    );
    expect(renamed.lanes['lane']!.lastActivityAt, started);

    final deltaAt = started.add(const Duration(minutes: 20));
    final streamed = apply(
      renamed,
      OpencodeEvent(
        type: 'message.part.delta',
        properties: {
          'sessionID': 'lane',
          'messageID': 'message',
          'partID': 'part',
          'field': 'text',
          'delta': 'working',
        },
        receivedAt: deltaAt,
      ),
    );
    expect(streamed.lanes['lane']!.lastActivityAt, deltaAt);
  });
}
