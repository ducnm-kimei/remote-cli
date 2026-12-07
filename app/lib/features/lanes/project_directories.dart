import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/opencode/opencode_client.dart';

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
  Iterable<String> directories,
) async {
  final bridge = client is MultiAgentClient
      ? client.bridge
      : client is BridgeSessionClient
      ? client.bridge
      : null;
  if (bridge == null) return const [];
  final paths = directories.where((path) => path.isNotEmpty).toSet().toList();
  final result = <OpencodeProject>[];
  try {
    for (var offset = 0; offset < paths.length; offset += 100) {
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
  return result;
}
