import 'dart:convert';

import '../../core/agents/multi_agent_client.dart';
import '../../core/agents/project_label.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/storage/secure_store.dart';

List<OpencodeProject> mergeProjectDirectories(
  Iterable<OpencodeProject> projects,
) {
  final merged = <String, OpencodeProject>{};
  for (final project in projects) {
    final old = merged[project.id];
    merged[project.id] = old == null || old.worktree != project.worktree
        ? project
        : OpencodeProject(
            id: project.id,
            worktree: project.worktree,
            projectRoot: project.projectRoot ?? old.projectRoot,
            sandboxes: {...old.sandboxes, ...project.sandboxes}.toList(),
          );
  }
  return merged.values.toList();
}

/// Optional metadata from the server. Older bridges keep path-based grouping.
Future<List<OpencodeProject>> resolveProjectDirectories(
  OpencodeClient client,
  Iterable<String> directories, {
  SecureStore? store,
  String? serverId,
  Iterable<OpencodeProject> knownProjects = const [],
}) async {
  final bridge = client is MultiAgentClient
      ? client.bridge
      : client is BridgeSessionClient
      ? client.bridge
      : null;
  final key = 'ui.project-roots.v1.${serverId ?? ''}';
  final remembered = <String, OpencodeProject>{};
  try {
    final raw = await store?.read(key);
    if (raw != null) {
      for (final row in (jsonDecode(raw) as List).whereType<Map>()) {
        final project = OpencodeProject.fromJson(jsonObject(row));
        remembered[project.id] = project;
      }
    }
  } catch (_) {
    // Root metadata is optional; a damaged cache cannot hide sessions.
  }
  for (final project in knownProjects) {
    final root = normalizeProjectDirectory(
      project.worktree,
      projectRoot: project.projectRoot,
    );
    // Plain project lists are refreshed independently. Persist aliases only;
    // retaining every ordinary directory would resurrect removed projects.
    if (root.isEmpty ||
        project.worktree == root &&
            project.sandboxes.isEmpty &&
            !project.id.startsWith('project-root:')) {
      continue;
    }
    final id = 'project-root:$root';
    final old = remembered[id];
    remembered[id] = OpencodeProject(
      id: id,
      worktree: root,
      sandboxes: {
        ...?old?.sandboxes,
        if (project.worktree != root) project.worktree,
        ...project.sandboxes,
      }.toList(),
    );
  }
  final paths = directories.where((path) => path.isNotEmpty).toSet().toList();
  final result = <OpencodeProject>[];
  try {
    for (
      var offset = 0;
      bridge != null && offset < paths.length;
      offset += 100
    ) {
      final rows = await bridge.request(
        'POST',
        '/projects/resolve',
        body: {
          'directories': paths.sublist(
            offset,
            (offset + 100).clamp(0, paths.length),
          ),
        },
      );
      if (rows is List) {
        result.addAll(
          rows.whereType<Map>().map(
            (row) => OpencodeProject.fromJson(jsonObject(row)),
          ),
        );
      }
    }
  } catch (_) {
    // Missing project metadata must not block native sessions or the outbox.
  }
  final merged = mergeProjectDirectories([...remembered.values, ...result]);
  try {
    await store?.write(
      key,
      jsonEncode([
        for (final project in merged)
          {
            'id': project.id,
            'worktree': project.worktree,
            'sandboxes': project.sandboxes,
          },
      ]),
    );
  } catch (_) {
    // The current snapshot still has the resolved mapping if storage is offline.
  }
  return merged;
}
