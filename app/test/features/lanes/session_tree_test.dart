import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/session_tree.dart';

void main() {
  final now = DateTime.utc(2026, 12, 10);
  Lane lane(
    String id, {
    AgentBackendId backend = AgentBackendId.claude,
    String? parentSessionId,
    String? treeParentId,
    String? title,
    DateTime? updatedAt,
    bool treeParentVerified = false,
  }) => Lane(
    id: backend == AgentBackendId.opencode || id.startsWith('${backend.name}:')
        ? id
        : '${backend.name}:$id',
    backend: backend,
    title: title ?? id,
    directory: '/workspace/backend',
    projectId: 'backend',
    updatedAt: updatedAt ?? now,
    parentSessionId: parentSessionId,
    treeParentId: treeParentId,
    treeParentVerified: treeParentVerified,
  );

  SessionTree tree(List<Lane> lanes, {String? Function(Lane)? parentOf}) =>
      buildSessionTree(
        lanes,
        parentOf:
            parentOf ??
            (lane) => sessionParentIdFor(lane, useTreeParentId: true),
      );

  test('renders every backend pair using canonical native and bridge IDs', () {
    for (final opener in AgentBackendId.values) {
      for (final opened in AgentBackendId.values) {
        final parent = lane(
          opener == AgentBackendId.codex ? 'cdx:native' : 'ses_parent',
          backend: opener,
        );
        final parentKey = opener == AgentBackendId.codex
            ? 'codex:native'
            : '${opener.name}:ses_parent';
        final child = lane(
          'child',
          backend: opened,
          parentSessionId: parentKey,
        );
        final state = LaneState();
        final result = buildSessionTree([
          child,
          parent,
        ], parentOf: (row) => displaySessionParent(state, row));
        expect(result.roots.single.lane, same(parent));
        expect(result.roots.single.children.single.lane, same(child));
      }
    }
  });

  test('keeps archived leader of an active detached task and hides it after completion', () {
    final leader = lane(
      'ses_leader',
      backend: AgentBackendId.opencode,
    ).copyWith(archivedAt: now);
    final task = lane(
      'ses_task',
      backend: AgentBackendId.opencode,
    ).copyWith(status: LaneStatus.busy);
    final phase = lane(
      'cdx:phase',
      backend: AgentBackendId.codex,
      parentSessionId: 'opencode:ses_task',
    ).copyWith(pendingPermission: 1);
    final state = LaneState(
      displayParents: {'opencode:ses_task': 'opencode:ses_leader'},
    );
    final visible = visibleSessionTree(state, [
      leader,
      task,
      phase,
    ], archived: (row) => row.archivedAt != null);
    expect(visible.roots.single.lane.archivedAt, now);
    expect(visible.roots.single.lane.isRunning, isFalse);
    expect(visible['codex:phase']!.depth, 2);
    final finished = visibleSessionTree(state, [
      leader,
      task.copyWith(status: LaneStatus.idle),
    ], archived: (row) => row.archivedAt != null);
    expect(finished.roots.single.lane.id, 'ses_task');
  });

  test('builds leader, task and phase three levels deep', () {
    final leader = lane('leader', title: 'Leader S10');
    final task = lane(
      'task',
      title: 'Task S10-01',
      treeParentId: 'leader',
      updatedAt: now.add(const Duration(seconds: 1)),
    );
    final phase = lane(
      'phase',
      treeParentId: 'claude:task',
      updatedAt: now.add(const Duration(seconds: 2)),
    );

    final result = tree([phase, task, leader]);

    expect(result.roots.map((node) => node.lane.id), ['claude:leader']);
    final leaderNode = result['claude:leader']!;
    final taskNode = leaderNode.children.single;
    final phaseNode = taskNode.children.single;
    expect(taskNode.lane.id, 'claude:task');
    expect(phaseNode.lane.id, 'claude:phase');
    expect(phaseNode.depth, 2);
    expect(phaseNode.isRoot, isFalse);
  });

  test('missing parent keeps the child at the root as an orphan', () {
    final child = lane('child', treeParentId: 'archived-parent');

    final result = tree([child]);

    final node = result.roots.single;
    expect(node.lane.id, 'claude:child');
    expect(node.isOrphan, isTrue);
    expect(node.orphanParent, 'archived-parent');
    expect(result.nodes.length, 1);
  });

  test('cycles and self-parents never lose a lane', () {
    final a = lane('a', treeParentId: 'b');
    final b = lane('b', treeParentId: 'a');
    final self = lane('self', treeParentId: 'claude:self');
    final child = lane('child', treeParentId: 'claude:a');

    final result = tree([a, b, self, child]);

    expect(result.nodes.keys, containsAll(['claude:a', 'claude:b']));
    expect(result.nodes['claude:self']!.isRoot, isTrue);
    final roots = result.roots.map((node) => node.lane.id).toSet();
    expect(roots.contains('claude:a') || roots.contains('claude:b'), isTrue);
    // A lane pointing into a cycle keeps holding onto the closest lane.
    expect(result['claude:child']!.parent, isNotNull);
  });

  test('normalizes bare, prefixed and cross-backend parent ids', () {
    final opencodeParent = lane(
      'ses_parent',
      backend: AgentBackendId.opencode,
      title: 'OpenCode',
    );
    final claudeChild = lane('child', treeParentId: 'opencode:ses_parent');
    final claudeSibling = lane('sibling', treeParentId: 'claude:leader');
    final leader = lane('leader');

    final result = tree([opencodeParent, claudeChild, claudeSibling, leader]);

    expect(
      result['opencode:ses_parent']!.children.single.lane.id,
      'claude:child',
    );
    expect(result['claude:leader']!.children.single.lane.id, 'claude:sibling');
  });

  test(
    'legacy servers read parentSessionId and a null treeParentId is root',
    () {
      final legacy = lane(
        'legacy-child',
        parentSessionId: 'claude:legacy-parent',
      );
      final rooted = lane(
        'rooted',
        parentSessionId: 'claude:legacy-parent',
        treeParentId: null,
      );

      final legacyTree = tree([
        legacy,
        lane('legacy-parent'),
      ], parentOf: (lane) => sessionParentIdFor(lane, useTreeParentId: false));
      expect(legacyTree['claude:legacy-child']!.parent, isNotNull);

      final treeParentTree = tree([rooted, lane('legacy-parent')]);
      expect(treeParentTree['claude:rooted']!.isRoot, isTrue);
    },
  );

  test('OpenCode child falls back to a present parent when tree parent is archived', () {
    final active = lane(
      'ses_parent',
      backend: AgentBackendId.opencode,
      title: 'cook2-S18',
    );
    final archived = lane(
      'ses_old',
      backend: AgentBackendId.opencode,
      title: 'cook2-S18',
    ).copyWith(archivedAt: now);
    final child = lane(
      'ses_child',
      backend: AgentBackendId.opencode,
      title: 'cook2-S18-22',
      treeParentId: 'ses_old',
      parentSessionId: 'ses_parent',
      treeParentVerified: true,
    );
    final state = LaneState(
      lanes: {
        for (final row in [archived, active, child]) row.key: row,
      },
    );

    final visible = visibleSessionTree(state, [
      archived,
      active,
      child,
    ], archived: (row) => row.archivedAt != null);

    expect(visible.roots.single.lane.id, 'ses_parent');
    expect(
      visible['opencode:ses_parent']!.children.single.lane.id,
      'ses_child',
    );
    expect(visible['opencode:ses_child']!.isOrphan, isFalse);
    expect(
      visibleSessionTree(
        state,
        [active, child],
        archived: (row) => row.archivedAt != null,
      )['opencode:ses_child']!.parent?.lane.id,
      'ses_parent',
    );
  });

  test(
    'OpenCode child ignores an absent tree parent when parentSessionId exists',
    () {
      final active = lane(
        'ses_parent',
        backend: AgentBackendId.opencode,
        title: 'cook2-S18',
      );
      final child = lane(
        'ses_child',
        backend: AgentBackendId.opencode,
        title: 'cook2-S18-22',
        treeParentId: 'opencode:ses_gone',
        parentSessionId: 'ses_parent',
        treeParentVerified: true,
      );
      final state = LaneState(
        lanes: {
          for (final row in [active, child]) row.key: row,
        },
      );
      final result = visibleSessionTree(state, [
        active,
        child,
      ], archived: (_) => false);

      expect(result.roots.single.lane.id, 'ses_parent');
      expect(
        result['opencode:ses_parent']!.children.single.lane.id,
        'ses_child',
      );
    },
  );

  test('search keeps matching lanes and all of their ancestors', () {
    final leader = lane('leader');
    final task = lane('task', treeParentId: 'leader');
    final phase = lane('phase', treeParentId: 'claude:task', title: 'Build');
    final other = lane('other', title: 'Không khớp');
    final result = tree([leader, task, phase, other]);

    final keep = result.keepSearchMatches((lane) => lane.title == 'Build');

    expect(keep, containsAll(['claude:leader', 'claude:task', 'claude:phase']));
    expect(keep, isNot(contains('claude:other')));
  });

  test('descendants are returned for a parent root only', () {
    final leader = lane('leader');
    final task = lane('task', treeParentId: 'leader');
    final phase = lane('phase', treeParentId: 'claude:task');

    final descendants = sessionDescendants(
      [leader, task, phase],
      leader,
      parentOf: (lane) => sessionParentIdFor(lane, useTreeParentId: true),
    );

    expect(descendants.map((lane) => lane.id), ['claude:task', 'claude:phase']);
    expect(
      sessionDescendants(
        [leader, task, phase],
        phase,
        parentOf: (lane) => sessionParentIdFor(lane, useTreeParentId: true),
      ),
      isEmpty,
    );
  });

  test('bridge display edges (standalone and inferred sprint) nest under the leader', () {
    final leader = lane('ses_leader', backend: AgentBackendId.opencode);
    final standalone = lane('ses_standalone', backend: AgentBackendId.opencode);
    final sprint = lane('ses_sprint', backend: AgentBackendId.opencode);
    final state = LaneState(
      lanes: {
        for (final row in [leader, standalone, sprint]) row.id: row,
      },
      displayParents: {
        'opencode:ses_standalone': 'opencode:ses_leader',
        'opencode:ses_sprint': 'opencode:ses_leader',
      },
    );
    final built = buildSessionTree(
      state.lanes.values,
      parentOf: (row) => displaySessionParent(state, row),
    );
    expect(built.roots.map((node) => node.lane.id), ['ses_leader']);
    expect(built['opencode:ses_leader']!.children, hasLength(2));
    // A child removed from the store keeps no row, and the leader stays a root.
    final without = buildSessionTree([
      leader,
    ], parentOf: (row) => displaySessionParent(state, row));
    expect(without.roots.single.lane.id, 'ses_leader');
  });
}
