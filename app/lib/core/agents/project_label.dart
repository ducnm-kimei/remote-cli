String sessionProjectLabel(String directory) {
  final parts = directory.split('/').where((part) => part.isNotEmpty).toList();
  final worktrees = parts.indexOf('.worktrees');
  if (worktrees > 0 && worktrees < parts.length - 1) {
    return parts[worktrees - 1];
  }
  return parts.isEmpty ? '/' : parts.last;
}
