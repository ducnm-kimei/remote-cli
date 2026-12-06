import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../core/storage/session_policy_store.dart';

const autoMergeInstruction =
    'Người dùng đã đồng ý merge phần việc được giao sau khi các kiểm tra và '
    'review của project đều đạt. Hãy thực hiện trong phạm vi công việc được giao, '
    'không hỏi lại “có merge không?”. Vẫn phải tuân thủ các bước kiểm tra và review. '
    'Đồng ý này chỉ áp dụng cho session đã bật Auto merge, không kế thừa sang '
    'session mới, fork hoặc handoff.';

String promptWithAutoMerge(String text, {required bool enabled}) =>
    enabled ? '${text.trim()}\n\n$autoMergeInstruction'.trim() : text;

enum AutomatedPermissionKind { access, merge, manual }

bool isMergeCommand(String command) => mergeCommandLabel(command) != null;

// Parse executable positions, keeping quoted arguments intact. In particular,
// `echo "git merge x"`, merge-base and --merged are not merge operations.
String? mergeCommandLabel(String command, [int depth = 0]) {
  if (depth > 4) return null;
  final commands = _shellCommands(command);
  if (commands == null) return null;
  for (final words in commands) {
    final label = _mergeWordsLabel(words, depth);
    if (label != null) return label;
  }
  return null;
}

String? _mergeWordsLabel(List<String> words, int depth) {
  final index = _commandStart(words);
  if (index >= words.length) return null;
  final executable = words[index].split('/').last;
  final args = words.sublist(index + 1);
  if (const {'sh', 'bash', 'zsh', 'dash'}.contains(executable)) {
    final option = args.indexWhere(
      (arg) => RegExp(r'^-[a-z]*c[a-z]*$').hasMatch(arg),
    );
    if (option >= 0 && option + 1 < args.length) {
      final nested = mergeCommandLabel(args[option + 1], depth + 1);
      if (nested != null) return nested;
    } else if (args.isNotEmpty && _shipScript(args.first)) {
      return 'scripts/ship.sh';
    }
  }
  if (_shipScript(words[index])) return 'scripts/ship.sh';
  if (executable == 'git') {
    final subcommand = _subcommand(args, const {
      '-C',
      '-c',
      '--git-dir',
      '--work-tree',
    });
    if (subcommand != null &&
        args[subcommand] == 'merge' &&
        !args.take(subcommand).any(const {'--help', '-h'}.contains) &&
        !args
            .skip(subcommand + 1)
            .any(const {'--abort', '--quit', '--help', '-h'}.contains)) {
      return 'git merge';
    }
  }
  if (executable == 'gh') {
    final subcommand = _subcommand(args, const {'-R', '--repo', '--hostname'});
    if (subcommand != null &&
        args[subcommand] == 'pr' &&
        args.length > subcommand + 1 &&
        args[subcommand + 1] == 'merge' &&
        !args.take(subcommand).any(const {'--help', '-h'}.contains) &&
        !args.skip(subcommand + 2).any(const {'--help', '-h'}.contains)) {
      return 'gh pr merge';
    }
  }
  return null;
}

int _commandStart(List<String> words) {
  var index = 0;
  while (index < words.length) {
    if (RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=').hasMatch(words[index])) {
      index++;
      continue;
    }
    final wrapper = words[index].split('/').last;
    if (!const {'env', 'sudo', 'command', 'exec'}.contains(wrapper)) break;
    index++;
    while (index < words.length && words[index].startsWith('-')) {
      final option = words[index++];
      if (wrapper == 'command' && const {'-v', '-V'}.contains(option)) {
        return words.length;
      }
      if (option == '--') break;
      if (const {
        '-u',
        '-g',
        '-h',
        '-p',
        '-C',
        '-T',
        '-D',
        '-R',
        '-a',
        '--user',
        '--group',
        '--unset',
        '--chdir',
      }.contains(option)) {
        index++;
      }
    }
  }
  return index;
}

bool _shipScript(String word) =>
    word == 'scripts/ship.sh' || word.endsWith('/scripts/ship.sh');

int? _subcommand(List<String> args, Set<String> valueOptions) {
  for (var index = 0; index < args.length; index++) {
    final arg = args[index];
    if (valueOptions.contains(arg)) {
      index++;
    } else if (!arg.startsWith('-')) {
      return index;
    }
  }
  return null;
}

List<List<String>>? _shellCommands(String source) {
  final result = <List<String>>[];
  var words = <String>[];
  var word = StringBuffer();
  String? quote;
  var started = false;
  void finishWord() {
    if (started) words.add(word.toString());
    word = StringBuffer();
    started = false;
  }

  void finishCommand() {
    finishWord();
    if (words.isNotEmpty) result.add(words);
    words = [];
  }

  for (var index = 0; index < source.length; index++) {
    final char = source[index];
    if (char == r'\' && quote != "'") {
      if (++index >= source.length) return null;
      if (source[index] == '\n') continue;
      word.write(source[index]);
      started = true;
    } else if (quote != null) {
      if (char == quote) {
        quote = null;
      } else {
        word.write(char);
      }
    } else if (char == '"' || char == "'") {
      quote = char;
      started = true;
    } else if (char == '#' && !started) {
      while (index < source.length && source[index] != '\n') {
        index++;
      }
      finishCommand();
    } else if (';|&\n()'.contains(char)) {
      finishCommand();
    } else if (RegExp(r'\s').hasMatch(char)) {
      finishWord();
    } else {
      word.write(char);
      started = true;
    }
  }
  if (quote != null) return null;
  finishCommand();
  return result;
}

String? _toolMergeLabel(String tool) => switch (tool.toLowerCase()) {
  'git_merge' || 'git.merge' => 'git merge',
  'merge_pull_request' ||
  'github.merge_pull_request' ||
  'mcp__github__merge_pull_request' ||
  'gh_pr_merge' => 'gh pr merge',
  _ => null,
};

String? permissionMergeLabel(PermissionRequest request) {
  final tool = _toolMergeLabel(request.permission);
  if (tool != null) return tool;
  final metadata = request.metadata;
  final input = jsonObject(metadata['input']);
  for (final command in [
    metadata['command'],
    metadata['cmd'],
    metadata['command_line'],
    metadata['CommandLine'],
    metadata['commandLine'],
    input['command'],
    input['cmd'],
    input['command_line'],
    input['CommandLine'],
    input['commandLine'],
    if (const {
      'bash',
      'shell',
      'execute',
      'run_command',
    }.contains(request.permission.toLowerCase()))
      ...request.patterns,
  ].whereType<String>()) {
    final label = mergeCommandLabel(command);
    if (label != null) return label;
  }
  return null;
}

AutomatedPermissionKind permissionKind(PermissionRequest request) {
  if (request.metadata['effect'] == 'deny' ||
      request.metadata['decision'] == 'deny' ||
      request.metadata['requiresSecret'] == true ||
      request.metadata['requiresLogin'] == true) {
    return AutomatedPermissionKind.manual;
  }
  final name = request.permission.toLowerCase();
  final type =
      '${request.metadata['type'] ?? ''} ${request.metadata['kind'] ?? ''}';
  if (RegExp(
    r'question|askuser|ask_user|secret|password|credential|login|log_in|oauth|authenticate|sign_in',
  ).hasMatch('$name $type')) {
    return AutomatedPermissionKind.manual;
  }
  final commands = [
    request.metadata['command'],
    request.metadata['cmd'],
    request.metadata['command_line'],
    request.metadata['CommandLine'],
    request.metadata['commandLine'],
    for (final key in [
      'command',
      'cmd',
      'command_line',
      'CommandLine',
      'commandLine',
    ])
      jsonObject(request.metadata['input'])[key],
    if (const {'bash', 'shell', 'execute', 'run_command'}.contains(name))
      ...request.patterns,
  ].whereType<String>();
  if (commands.any(_requiresUserInput)) {
    return AutomatedPermissionKind.manual;
  }
  return permissionMergeLabel(request) != null
      ? AutomatedPermissionKind.merge
      : AutomatedPermissionKind.access;
}

bool _requiresUserInput(String command, [int depth = 0]) {
  if (depth > 4) return true;
  if (RegExp(r'\$\(|`|\beval\b|<<').hasMatch(command)) return true;
  final commands = _shellCommands(command);
  if (commands == null) return true;
  for (final words in commands) {
    final index = _commandStart(words);
    if (index >= words.length) continue;
    if (words[index].contains(r'$')) return true;
    final executable = words[index].split('/').last.toLowerCase();
    if (const {
      'read',
      'login',
      'signin',
      'passwd',
      'getpass',
    }.contains(executable)) {
      return true;
    }
    if (const {
          'gh',
          'glab',
          'claude',
          'opencode',
          'antigravity',
          'gcloud',
          'az',
          'aws',
        }.contains(executable) &&
        words
            .skip(index + 1)
            .any(const {'login', 'signin', 'sign-in'}.contains)) {
      return true;
    }
    if (const {'sh', 'bash', 'zsh', 'dash'}.contains(executable)) {
      final option = words.indexWhere(
        (word) => RegExp(r'^-[a-z]*c[a-z]*$').hasMatch(word),
      );
      if (option >= 0 &&
          option + 1 < words.length &&
          _requiresUserInput(words[option + 1], depth + 1)) {
        return true;
      }
    }
  }
  return false;
}

bool shouldAutoApprove(
  SessionPermissionPolicy policy,
  PermissionRequest request,
) => switch (permissionKind(request)) {
  AutomatedPermissionKind.access => policy.autoAccess,
  AutomatedPermissionKind.merge =>
    policy.autoMerge && (policy.autoAccess || _onlyMergeRequest(request)),
  AutomatedPermissionKind.manual => false,
};

String autoPermissionLabel(PermissionRequest request) =>
    permissionMergeLabel(request) ??
    (RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{0,47}$').hasMatch(request.permission)
        ? request.permission
        : 'công cụ');

bool _onlyMergeRequest(PermissionRequest request) {
  final metadata = request.metadata;
  final input = jsonObject(metadata['input']);
  final commands = [
    for (final source in [metadata, input])
      for (final key in [
        'command',
        'cmd',
        'command_line',
        'CommandLine',
        'commandLine',
      ])
        if (source[key] is String) source[key] as String,
  ];
  if (commands.isEmpty && _toolMergeLabel(request.permission) == null) {
    commands.addAll(request.patterns);
  }
  return commands.every(_onlyMergeCommand);
}

bool _onlyMergeCommand(String command, [int depth = 0]) {
  if (depth > 4) return false;
  final commands = _shellCommands(command);
  if (commands == null || commands.isEmpty) return false;
  return commands.every((words) {
    final index = _commandStart(words);
    if (index >= words.length) return false;
    final executable = words[index].split('/').last;
    if (executable == 'cd') return true;
    if (const {'sh', 'bash', 'zsh', 'dash'}.contains(executable)) {
      final option = words.indexWhere(
        (word) => RegExp(r'^-[a-z]*c[a-z]*$').hasMatch(word),
      );
      if (option >= 0 && option + 1 < words.length) {
        return _onlyMergeCommand(words[option + 1], depth + 1);
      }
    }
    return _mergeWordsLabel(words, depth) != null;
  });
}
