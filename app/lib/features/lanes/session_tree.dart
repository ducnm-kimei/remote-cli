import '../../core/agents/agent_backend_id.dart';
import 'lane_state.dart';

String relationId(String backend, String id) {
  final prefix = '$backend:';
  final native = id.startsWith(prefix) ? id.substring(prefix.length) : id;
  return backend == 'codex' && native.startsWith('cdx:')
      ? '$prefix${native.substring(4)}'
      : '$prefix$native';
}

Map<String, dynamic> relationRef(String key) {
  final split = key.indexOf(':');
  return {'backend': key.substring(0, split), 'id': key.substring(split + 1)};
}

String laneRelationId(Lane lane) => relationId(lane.backend.name, lane.id);

/// A lane plus its resolved parent/children for display only.
class SessionNode {
  SessionNode(this.lane);

  final Lane lane;
  SessionNode? parent;
  final List<SessionNode> children = [];
  String? orphanParent;

  String get key => laneRelationId(lane);
  bool get isRoot => parent == null;
  bool get isOrphan => parent == null && orphanParent != null;

  int get depth {
    var value = 0;
    var current = parent;
    while (current != null) {
      value++;
      current = current.parent;
    }
    return value;
  }

  Iterable<SessionNode> get descendants sync* {
    for (final child in children) {
      yield child;
      yield* child.descendants;
    }
  }
}

class SessionTree {
  const SessionTree(this.roots, this.nodes);

  final List<SessionNode> roots;
  final Map<String, SessionNode> nodes;

  SessionNode? operator [](String key) => nodes[key];

  /// Keys of every matching node plus all of its ancestors. The caller decides
  /// how to render the kept ancestors, so a search never drops a parent.
  Set<String> keepSearchMatches(bool Function(Lane lane) matches) {
    final keep = <String>{};
    for (final node in nodes.values) {
      if (!matches(node.lane)) continue;
      SessionNode? current = node;
      while (current != null) {
        if (!keep.add(current.key)) break;
        current = current.parent;
      }
    }
    return keep;
  }
}

/// Normalizes an id that may be a bare native id or already carry a backend
/// prefix (`claude:...`, `opencode:...`).
String sessionParentRelationKey(Lane child, String raw) =>
    parentRelationId(child.backend, raw);

String parentRelationId(AgentBackendId childBackend, String raw) {
  final id = raw.trim();
  final split = id.indexOf(':');
  if (split > 0) {
    final prefix = id.substring(0, split);
    final backend = AgentBackendId.parse(prefix);
    if (backend != null) return relationId(backend.name, id);
    if (prefix == 'cdx') return relationId(AgentBackendId.codex.name, id);
    if (prefix == 'agy') return relationId(AgentBackendId.antigravity.name, id);
  }
  if (id.startsWith('ses_')) {
    return relationId(AgentBackendId.opencode.name, id);
  }
  return relationId(childBackend.name, id);
}

String? sessionParentIdFor(Lane lane, {required bool useTreeParentId}) =>
    useTreeParentId ? lane.treeParentId : lane.parentSessionId;

List<String> displaySessionParentCandidates(LaneState state, Lane lane) {
  final candidates = <String>[];
  final ownKey = laneRelationId(lane);
  final displayParent = state.displayParents[ownKey];
  void add(String? raw) {
    final value = raw?.trim();
    if (value == null || value.isEmpty) return;
    final key = sessionParentRelationKey(lane, value);
    if (key == ownKey) return;
    if (candidates.any(
      (existing) => sessionParentRelationKey(lane, existing) == key,
    )) {
      return;
    }
    candidates.add(value);
  }

  add(lane.treeParentId);
  add(displayParent);
  if (!lane.treeParentVerified ||
      lane.treeParentId != null ||
      displayParent != null) {
    add(lane.parentSessionId);
  }
  return candidates;
}

String? displaySessionParent(LaneState state, Lane lane) =>
    displaySessionParentCandidates(state, lane).firstOrNull;

/// Retain parent rows beyond the ordinary visible window for already listed
/// children. Matching uses this server's qualified session identities only.
Iterable<Lane> withSessionAncestors(LaneState state, Iterable<Lane> listed) {
  final byId = {
    for (final lane in state.lanes.values) laneRelationId(lane): lane,
  };
  final visible = {for (final lane in listed) laneRelationId(lane): lane};
  for (final lane in visible.values.toList()) {
    var current = lane;
    while (true) {
      Lane? row;
      String? key;
      for (final parent in displaySessionParentCandidates(state, current)) {
        final candidate = byId[sessionParentRelationKey(current, parent)];
        if (candidate != null) {
          key = sessionParentRelationKey(current, parent);
          row = candidate;
          break;
        }
      }
      if (row == null || key == null || visible.containsKey(key)) break;
      visible[key] = row;
      current = row;
    }
  }
  return visible.values;
}

/// An archived ancestor may provide context for a live descendant, while
/// keeping its archived state and its own activity counters unchanged.
SessionTree visibleSessionTree(
  LaneState state,
  Iterable<Lane> lanes, {
  required bool Function(Lane lane) archived,
}) {
  String? parentOf(Lane lane) => displaySessionParent(state, lane);
  List<String> parentCandidatesOf(Lane lane) =>
      displaySessionParentCandidates(state, lane);
  final complete = buildSessionTree(
    lanes,
    parentOf: parentOf,
    parentCandidatesOf: parentCandidatesOf,
  );
  final context = <String>{};
  for (final node in complete.nodes.values) {
    if (!node.lane.isRunning && !node.lane.isWaiting) continue;
    if (archived(node.lane)) continue;
    SessionNode? parent = node.parent;
    while (parent != null && context.add(parent.key)) {
      parent = parent.parent;
    }
  }
  return buildSessionTree(
    complete.nodes.values
        .where((node) => context.contains(node.key) || !archived(node.lane))
        .map((node) => node.lane),
    parentOf: parentOf,
    parentCandidatesOf: parentCandidatesOf,
  );
}

Iterable<SessionNode> sessionTreeRows(SessionTree tree) sync* {
  for (final root in tree.roots) {
    yield root;
    yield* root.descendants;
  }
}

SessionTree buildSessionTree(
  Iterable<Lane> lanes, {
  required String? Function(Lane lane) parentOf,
  List<String> Function(Lane lane)? parentCandidatesOf,
}) {
  final nodes = <String, SessionNode>{};
  for (final lane in lanes) {
    final key = laneRelationId(lane);
    if (key.isEmpty || nodes.containsKey(key)) continue;
    nodes[key] = SessionNode(lane);
  }

  for (final entry in nodes.entries) {
    final lane = entry.value.lane;
    final candidates = parentCandidatesOf?.call(lane) ?? [?parentOf(lane)];
    String? orphanParent;
    SessionNode? resolved;
    for (final raw in candidates) {
      if (raw.trim().isEmpty) continue;
      final parentKey = sessionParentRelationKey(lane, raw);
      if (parentKey == entry.key) continue;
      final parent = nodes[parentKey];
      if (parent == null) {
        orphanParent ??= raw;
        continue;
      }
      resolved = parent;
      break;
    }
    if (resolved != null) {
      entry.value.parent = resolved;
    } else if (orphanParent != null) {
      entry.value.orphanParent = orphanParent;
    }
  }

  // Break cycles deterministically by detaching the first node of the cycle,
  // so lanes that merely point into the cycle keep their closest valid parent.
  for (final node in nodes.values.toList()) {
    final path = <SessionNode>[];
    final seenAt = <String, int>{};
    SessionNode? current = node;
    while (current != null) {
      final repeat = seenAt[current.key];
      if (repeat != null) {
        path[repeat].parent = null;
        break;
      }
      seenAt[current.key] = path.length;
      path.add(current);
      current = current.parent;
    }
  }

  final roots = <SessionNode>[];
  for (final node in nodes.values) {
    final parent = node.parent;
    if (parent == null) {
      roots.add(node);
    } else {
      parent.children.add(node);
    }
  }

  int compare(SessionNode a, SessionNode b) {
    final order = compareLanes(a.lane, b.lane);
    return order != 0 ? order : a.key.compareTo(b.key);
  }

  roots.sort(compare);
  for (final node in nodes.values) {
    node.children.sort(compare);
  }
  return SessionTree(List.unmodifiable(roots), Map.unmodifiable(nodes));
}

/// Descendants of [root] in the same order the UI renders them.
List<Lane> sessionDescendants(
  Iterable<Lane> lanes,
  Lane root, {
  required String? Function(Lane lane) parentOf,
}) {
  final tree = buildSessionTree(lanes, parentOf: parentOf);
  final node = tree[laneRelationId(root)];
  if (node == null) return const [];
  return [for (final child in node.descendants) child.lane];
}
