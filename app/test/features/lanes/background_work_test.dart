import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

OpencodeEvent _event(Map<String, dynamic> backgroundWork, int updated) =>
    OpencodeEvent(
      type: 'session.updated',
      receivedAt: DateTime.fromMillisecondsSinceEpoch(updated, isUtc: true),
      properties: {
        'info': {
          'id': 'ses_parent',
          'directory': '/workspace/project',
          'title': 'Phiên cha',
          'time': {'updated': updated},
          'backgroundWork': backgroundWork,
        },
      },
    );

void main() {
  test('background row appears by count and disappears without a leftover', () {
    var state = LaneState();
    state = apply(state, _event({'count': 2, 'since': 100.0}, 1000));
    final shown = state.lanes['ses_parent']!;
    expect(shown.backgroundWork.active, isTrue);
    expect(shown.backgroundWork.count, 2);

    state = apply(state, _event({'count': 0}, 2000));
    final hidden = state.lanes['ses_parent']!;
    expect(hidden.backgroundWork.active, isFalse);
    expect(hidden.backgroundWork.count, 0);
    expect(state.lanes.length, 1);
    expect(state.childSessionIds, isEmpty);
  });

  test('background breakdown formats subagents and shells per session', () {
    var state = LaneState();
    state = apply(
      state,
      _event({'count': 3, 'subagents': 2, 'shells': 1, 'since': 100.0}, 1000),
    );
    final both = state.lanes['ses_parent']!.backgroundWork;
    expect(both.subagents, 2);
    expect(both.shells, 1);
    expect(both.summaryLabel, '2 subagent, 1 shell');

    state = apply(
      state,
      _event({'count': 1, 'subagents': 0, 'shells': 1, 'since': 100.0}, 2000),
    );
    expect(state.lanes['ses_parent']!.backgroundWork.summaryLabel, '1 shell');
  });
}
