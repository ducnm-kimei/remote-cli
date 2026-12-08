import 'opencode_client.dart';

class ProviderActivity {
  ProviderActivity({required Set<String> sessionIds, required this.complete})
    : sessionIds = Set.unmodifiable(sessionIds);

  final Set<String> sessionIds;
  final bool complete;
  int get count => sessionIds.length;
  bool get idle => complete && sessionIds.isEmpty;

  String get description => complete
      ? 'Có $count session đang chạy hoặc chờ quyền/câu hỏi.'
      : '${count == 0 ? 'Chưa xác định được số session đang chạy hoặc chờ quyền/câu hỏi.' : 'Có ít nhất $count session đang chạy hoặc chờ quyền/câu hỏi.'} '
            'Không kiểm tra được toàn bộ session trên server.';

  bool covers(ProviderActivity other) =>
      (!complete || other.complete) && sessionIds.containsAll(other.sessionIds);
}

// Provider disposal affects every instance in the process. Never use the lane
// cache or just the selected project to decide whether it is safe.
Future<ProviderActivity> loadProviderActivity(OpencodeClient client) async {
  var complete = true;
  final active = <String>{};
  final directories = <String?>{null};
  List<OpencodeProject> projects = [];
  try {
    projects = await strictParsing(client.projects);
    for (final project in projects) {
      if (project.worktree.isEmpty) complete = false;
      for (final path in [
        project.worktree,
        project.rootDirectory,
        ...project.sandboxes,
      ]) {
        if (!path.startsWith('/')) {
          complete = false;
        } else {
          directories.add(path);
        }
      }
    }
  } catch (_) {
    complete = false;
  }

  void includeSessions(List<OpencodeSession> sessions) {
    for (final session in sessions) {
      if (session.id.isEmpty || !session.directory.startsWith('/')) {
        complete = false;
      } else {
        directories.add(session.directory);
      }
    }
  }

  try {
    final global = await strictParsing(client.globalSessions);
    if (global != null) {
      includeSessions(global);
    } else {
      if (projects.isEmpty) complete = false;
      // scope=project includes sessions in sibling worktrees, including those
      // opened by `opencode run --attach` and never observed by this app.
      for (final directory in directories.whereType<String>().toList()) {
        try {
          includeSessions(
            await strictParsing(() => client.sessions(directory)),
          );
        } catch (_) {
          complete = false;
        }
      }
    }
  } catch (_) {
    complete = false;
  }

  Future<void> checked(Future<void> Function() read) async {
    try {
      await read();
    } catch (_) {
      complete = false;
    }
  }

  final pending = directories.iterator;
  Future<void> worker() async {
    while (pending.moveNext()) {
      final directory = pending.current;
      await Future.wait([
        checked(() async {
          final statuses = await strictParsing(
            () => client.sessionStatus(directory: directory),
          );
          for (final entry in statuses.entries) {
            // Unknown states are unsafe too; only an explicit idle is idle.
            if (entry.value.type != 'idle') active.add(entry.key);
          }
        }),
        checked(() async {
          final requests = await strictParsing(
            () => client.pendingPermissions(directory: directory),
          );
          active.addAll(requests.map((request) => request.sessionId));
        }),
        checked(() async {
          final requests = await strictParsing(
            () => client.pendingQuestions(directory: directory),
          );
          active.addAll(requests.map((request) => request.sessionId));
        }),
      ]);
    }
  }

  await Future.wait(List.generate(4, (_) => worker()));
  if (active.remove('')) complete = false;
  return ProviderActivity(sessionIds: active, complete: complete);
}
