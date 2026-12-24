String _cleanPath(String path) {
  final value = path.trim().replaceAll('\\', '/');
  final parts = <String>[];
  for (final part in value.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..' && parts.isNotEmpty && parts.last != '..') {
      parts.removeLast();
    } else if (part != '..' || !value.startsWith('/')) {
      parts.add(part);
    }
  }
  return '${value.startsWith('/') ? '/' : ''}${parts.join('/')}';
}

/// Project identity and new-session destinations share this normalization.
/// Session I/O must continue to use the original session directory.
String normalizeProjectDirectory(
  String directory, {
  String? projectRoot,
  Map<String, String> worktreeRoots = const {},
}) {
  final path = _cleanPath(directory);
  if (projectRoot != null && projectRoot.trim().isNotEmpty) {
    return normalizeProjectDirectory(projectRoot);
  }
  String? mapped;
  var matchLength = -1;
  for (final entry in worktreeRoots.entries) {
    final alias = _cleanPath(entry.key);
    if (alias.isEmpty || alias == '/' && path != '/') continue;
    if ((path == alias || path.startsWith('$alias/')) &&
        alias.length > matchLength) {
      mapped = entry.value;
      matchLength = alias.length;
    }
  }
  final match = RegExp(r'/(?:\.worktrees|\.claude/worktrees)/[^/]+(?:/|$)')
      .firstMatch(path);
  // A more specific conventional project wins over a containing directory.
  if (match != null && match.start > matchLength) {
    return path.substring(0, match.start).isEmpty
        ? '/'
        : path.substring(0, match.start);
  }
  return mapped == null ? path : normalizeProjectDirectory(mapped);
}

String sessionProjectLabel(String directory) {
  final root = normalizeProjectDirectory(directory);
  if (root.isEmpty) return 'Project chưa rõ';
  return root.split('/').where((part) => part.isNotEmpty).lastOrNull ?? '/';
}
