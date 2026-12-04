import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  test(
    'provider auth failures retain only a safe explanation in lane state',
    () {
      final lane = Lane(
        id: 'ses_1',
        title: 'Lane',
        directory: '/project',
        projectId: 'p',
        updatedAt: DateTime.utc(2026),
      );
      final state = apply(
        LaneState(lanes: {lane.id: lane}),
        const OpencodeEvent(
          type: 'session.error',
          properties: {
            'sessionID': 'ses_1',
            'error': {
              'name': 'APIError',
              'data': {
                'statusCode': 403,
                'message': 'unauthorized private-response-marker',
                'responseBody': 'private-response-marker',
              },
            },
          },
        ),
      );
      expect(state.lanes[lane.id]!.lastError, contains('HTTP 403'));
      expect(
        state.lanes[lane.id]!.lastError,
        isNot(contains('private-response-marker')),
      );
      expect(state.lanes[lane.id]!.status, LaneStatus.error);
    },
  );
}
