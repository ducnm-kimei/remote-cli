import 'opencode_client.dart';

class OpencodeSessionSnapshot {
  const OpencodeSessionSnapshot({
    required this.sessions,
    required this.statuses,
    required this.permissions,
    required this.questions,
  });

  final List<OpencodeSession> sessions;
  final Map<String, OpencodeSessionStatus> statuses;
  final List<PendingRequest> permissions;
  final List<PendingRequest> questions;
}

// Directory discovery is a compatibility path for v1. Bridge and v2 snapshots
// retain their native global list/status behavior in the lanes controller.
Future<OpencodeSessionSnapshot> loadOpencodeSnapshot(
  OpencodeClient client,
  List<OpencodeProject> projects,
) async {
  var sessions = await client.globalSessions();
  if (sessions == null) {
    final directories = {
      for (final project in projects) ...[
        project.worktree,
        project.rootDirectory,
        ...project.sandboxes,
      ],
    }..remove('');
    final failures = <({Object error, StackTrace stack})>[];
    final lists = await _inDirectories(directories, (directory) async {
      try {
        return await client.sessions(directory);
      } catch (error, stack) {
        // Stale/deleted sandboxes must not hide the other directories.
        failures.add((error: error, stack: stack));
        return <OpencodeSession>[];
      }
    });
    if (directories.isNotEmpty && failures.length == directories.length) {
      Error.throwWithStackTrace(failures.first.error, failures.first.stack);
    }
    sessions = {
      for (final session in lists.expand((rows) => rows)) session.id: session,
    }.values.toList();
  }

  final byDirectory = <String, List<OpencodeSession>>{};
  for (final session in sessions) {
    final directory = session.directory.isNotEmpty
        ? session.directory
        : projects
                  .where((project) => project.id == session.projectId)
                  .firstOrNull
                  ?.worktree ??
              '';
    if (directory.isNotEmpty) {
      (byDirectory[directory] ??= []).add(session);
    }
  }
  final statuses = <String, OpencodeSessionStatus>{};
  final permissions = <PendingRequest>[];
  final questions = <PendingRequest>[];
  // Only directories with discovered sessions need live state. This avoids
  // initializing every empty/deleted sandbox on each refresh.
  await _inDirectories(byDirectory.keys, (directory) async {
    try {
      await Future.wait([
        client.sessionStatus(directory: directory).then(statuses.addAll),
        client
            .pendingPermissions(directory: directory)
            .then(permissions.addAll),
        client.pendingQuestions(directory: directory).then(questions.addAll),
      ]);
    } catch (_) {
      // Keep stored sessions visible, but never infer successful completion from
      // unavailable live state (including permission/question failures).
      for (final session in byDirectory[directory]!) {
        if (statuses[session.id]?.isBusy != true) {
          statuses[session.id] = const OpencodeSessionStatus(type: 'error');
        }
      }
    }
  });
  return OpencodeSessionSnapshot(
    sessions: sessions,
    statuses: statuses,
    permissions: permissions,
    questions: questions,
  );
}

Future<List<T>> _inDirectories<T>(
  Iterable<String> directories,
  Future<T> Function(String) load,
) async {
  final pending = directories.iterator;
  final results = <T>[];
  Future<void> worker() async {
    while (pending.moveNext()) {
      results.add(await load(pending.current));
    }
  }

  // At most four directory lists, or four groups of three live-state requests.
  await Future.wait(List.generate(4, (_) => worker()));
  return results;
}
