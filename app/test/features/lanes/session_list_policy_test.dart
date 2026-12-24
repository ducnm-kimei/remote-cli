import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  test('subagent rows do not use up the account window', () {
    Lane lane(String id, int minute) => Lane(
      id: id,
      title: id,
      directory: '/repo',
      projectId: 'p',
      updatedAt: DateTime.utc(2026, 12, 8, 0, minute),
    );
    final lanes = {
      for (var i = 0; i < 50; i++) 'root$i': lane('root$i', i),
      for (var i = 50; i < 59; i++) 'child$i': lane('child$i', i),
    };
    final rows = LaneState(
      lanes: lanes,
      childSessionIds: {for (var i = 50; i < 59; i++) 'child$i'},
    ).listedLanes;
    expect(rows.where((row) => row.id.startsWith('root')), hasLength(50));
  });

  test('each CLI/account shares fifty rows across main and archive with live extras', () {
    final lanes = <String, Lane>{};
    for (final backend in AgentBackendId.values) {
      for (final account in ['one', 'two']) {
        for (var index = 0; index < 60; index++) {
          final id = '${backend.name}:$account:$index';
          lanes[id] = Lane(
            id: id,
            backend: backend,
            accountId: account,
            title: id,
            directory: '/repo',
            projectId: 'p',
            updatedAt: DateTime.utc(2026, 12, 8).add(Duration(minutes: index)),
            archivedAt: index.isEven ? DateTime.utc(2026, 1) : null,
            status: index == 0 ? LaneStatus.busy : LaneStatus.idle,
            pendingPermission: index == 1 ? 1 : 0,
            pendingQuestion: index == 2 ? 1 : 0,
          );
        }
      }
    }
    final rows = LaneState(lanes: lanes).listedLanes;
    for (final backend in AgentBackendId.values) {
      for (final account in ['one', 'two']) {
        final group = rows
            .where((row) => row.backend == backend && row.accountId == account)
            .toList();
        expect(group, hasLength(53));
        expect(group.first.updatedAt, DateTime.utc(2026, 12, 8, 0, 59));
        expect(group.last.id, '${backend.name}:$account:0');
        expect(
          group.any((row) => row.id == '${backend.name}:$account:9'),
          false,
        );
        expect(group.where((row) => row.archivedAt != null), hasLength(27));
      }
    }
  });
}
