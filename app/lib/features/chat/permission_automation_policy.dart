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

enum PermissionManualReason {
  question('cần bạn trả lời câu hỏi'),
  credentials('yêu cầu nhập mật khẩu/đăng nhập'),
  denied('yêu cầu có quyết định từ chối (deny)'),
  unsafeCommand('không phân tích được lệnh một cách an toàn');

  const PermissionManualReason(this.label);
  final String label;
}

bool isMergeCommand(String command) => mergeCommandLabel(command) != null;

// Parse executable positions, keeping quoted arguments intact. In particular,
// `echo "git merge x"`, merge-base and --merged are not merge operations.
String? mergeCommandLabel(String command, [int depth = 0]) {
  return _analyzeShell(command, depth).mergeLabel;
}

String? _mergeWordsLabel(List<String> words, int depth) {
  final index = _commandStart(words);
  if (index < 0 || index >= words.length) return null;
  final executable = words[index].split('/').last;
  final args = words.sublist(index + 1);
  if (_shells.contains(executable)) {
    if (args.isNotEmpty && _shipScript(args.first)) {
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
    if (!const {
      'env',
      'sudo',
      'command',
      'exec',
      'builtin',
      '!',
      'time',
      'nohup',
    }.contains(wrapper)) {
      break;
    }
    index++;
    while (index < words.length && words[index].startsWith('-')) {
      final option = words[index++];
      if (wrapper == 'env' &&
          (option.startsWith('-S') || option.startsWith('--split-string'))) {
        return -1;
      }
      if (wrapper == 'command' && const {'-v', '-V'}.contains(option)) {
        return words.length;
      }
      if (option == '--') break;
      if ((wrapper == 'sudo' &&
              const {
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
              }.contains(option)) ||
          (wrapper == 'env' &&
              const {'-u', '--unset', '-C', '--chdir'}.contains(option))) {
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

const _shells = {'sh', 'bash', 'zsh', 'dash', 'ksh'};
const _unsafeShell = _ShellAnalysis(
  reason: PermissionManualReason.unsafeCommand,
);

class _ShellAnalysis {
  const _ShellAnalysis({this.mergeLabel, this.reason, this.onlyMerge = false});
  final String? mergeLabel;
  final PermissionManualReason? reason;
  final bool onlyMerge;
}

_ShellAnalysis _combine(List<_ShellAnalysis> results) => _ShellAnalysis(
  mergeLabel: results.map((r) => r.mergeLabel).whereType<String>().firstOrNull,
  reason: results
      .map((r) => r.reason)
      .whereType<PermissionManualReason>()
      .firstOrNull,
  onlyMerge: results.isNotEmpty && results.every((r) => r.onlyMerge),
);

_ShellAnalysis _analyzeShell(String source, [int depth = 0]) {
  if (depth > 4) return _unsafeShell;
  try {
    return _ShellParser(source, depth).parse();
  } on FormatException {
    return _unsafeShell;
  }
}

typedef _ShellWord = ({String text, bool dynamic});

class _ShellCommand {
  final words = <_ShellWord>[];
  final substitutions = <_ShellAnalysis>[];
  final documents = <({String body, bool expand})>[];
  _ShellCommand? pipedFrom;
  bool redirectedInput = false;

  _ShellAnalysis analyze(int depth) {
    final text = words.map((w) => w.text).toList();
    final start = _commandStart(text);
    if (start < 0) return _unsafeShell;
    if (start >= words.length) {
      return _combine([
        ...substitutions,
        for (final document in documents.where((d) => d.expand))
          _ShellParser(document.body, depth + 1).expansions(),
      ]);
    }
    if (words[start].dynamic) return _unsafeShell;
    final executable = text[start].split('/').last.toLowerCase();
    final args = words.sublist(start + 1);
    if (const {
          'read',
          'login',
          'signin',
          'passwd',
          'getpass',
        }.contains(executable) ||
        (const {
              'gh',
              'glab',
              'claude',
              'opencode',
              'antigravity',
              'gcloud',
              'az',
              'aws',
            }.contains(executable) &&
            args.any(
              (w) => const {'login', 'signin', 'sign-in'}.contains(w.text),
            ))) {
      return const _ShellAnalysis(reason: PermissionManualReason.credentials);
    }
    // These constructs need a full shell grammar. Never guess executable positions.
    if (const {
      'if',
      'then',
      'else',
      'fi',
      'for',
      'while',
      'until',
      'do',
      'done',
      'case',
      'esac',
      'function',
      '{',
      '}',
    }.contains(executable)) {
      return _unsafeShell;
    }
    final results = [...substitutions];
    final shell = _shells.contains(executable);
    final evaluates = executable == 'eval';
    final sources = const {'source', '.'}.contains(executable);
    var onlyMerge = false;
    final option = shell
        ? args.indexWhere((w) => RegExp(r'^-[a-z]*c[a-z]*$').hasMatch(w.text))
        : -1;
    if (option >= 0) {
      if (option + 1 >= args.length || args[option + 1].dynamic) {
        return _unsafeShell;
      }
      final nested = _analyzeShell(args[option + 1].text, depth + 1);
      results.add(nested);
      onlyMerge = nested.onlyMerge;
    } else if (evaluates && args.isNotEmpty) {
      if (args.any((w) => w.dynamic)) return _unsafeShell;
      final nested = _analyzeShell(
        args.map((w) => w.text).join(' '),
        depth + 1,
      );
      results.add(nested);
      onlyMerge = nested.onlyMerge;
    } else if (shell || evaluates || sources) {
      final input = [...documents, ...?pipedFrom?.documents];
      if (input.isNotEmpty) {
        final nested = _combine([
          for (final document in input)
            // An expanding shell program may change its executable positions.
            if (document.expand && RegExp(r'\$|`').hasMatch(document.body))
              _unsafeShell
            else
              _analyzeShell(document.body, depth + 1),
        ]);
        results.add(nested);
        onlyMerge = nested.onlyMerge;
      } else if (sources ||
          redirectedInput ||
          pipedFrom != null ||
          args.any((w) => w.dynamic)) {
        return _unsafeShell;
      } else {
        final label = _mergeWordsLabel(text, depth);
        results.add(_ShellAnalysis(mergeLabel: label));
        onlyMerge = label != null;
      }
    } else {
      // Variable git/gh subcommands could hide a merge. Branch/path arguments may vary.
      if (const {'git', 'gh'}.contains(executable)) {
        final subcommand = _subcommand(
          args.map((w) => w.text).toList(),
          executable == 'git'
              ? const {'-C', '-c', '--git-dir', '--work-tree'}
              : const {'-R', '--repo', '--hostname'},
        );
        if (subcommand != null &&
            (args[subcommand].dynamic ||
                (executable == 'gh' &&
                    args[subcommand].text == 'pr' &&
                    args.length > subcommand + 1 &&
                    args[subcommand + 1].dynamic))) {
          return _unsafeShell;
        }
      }
      final label = _mergeWordsLabel(text, depth);
      results.add(_ShellAnalysis(mergeLabel: label));
      onlyMerge = label != null || executable == 'cd';
    }
    // A data heredoc is not a program. Only unquoted heredocs execute substitutions.
    if (!shell && !evaluates && !sources) {
      for (final document in documents.where((d) => d.expand)) {
        results.add(_ShellParser(document.body, depth + 1).expansions());
      }
    }
    final combined = _combine(results);
    return _ShellAnalysis(
      mergeLabel: combined.mergeLabel,
      reason: combined.reason,
      onlyMerge: onlyMerge && substitutions.every((r) => r.onlyMerge),
    );
  }
}

class _HereDocument {
  _HereDocument(this.command, this.delimiter, this.expand, this.stripTabs);
  final _ShellCommand command;
  final String delimiter;
  final bool expand, stripTabs;
}

// A bounded shell reader, never an interpreter. It distinguishes executable
// substitutions and shell stdin from literal arguments and heredoc data.
class _ShellParser {
  _ShellParser(this.source, this.depth, [this.index = 0]);
  final String source;
  final int depth;
  int index;
  String? _end;
  final _documents = <_HereDocument>[];
  bool get ended => index >= source.length;
  String get char => source[index];
  Never invalid() => throw const FormatException('Unsupported shell syntax');

  _ShellAnalysis parse({String? end}) {
    if (depth > 4) invalid();
    _end = end;
    final commands = <_ShellCommand>[];
    var command = _ShellCommand();
    var needsCommand = false;
    void finish() {
      if (command.words.isNotEmpty ||
          command.substitutions.isNotEmpty ||
          command.redirectedInput) {
        commands.add(command);
      }
      command = _ShellCommand();
    }

    while (!ended) {
      if (char == end) {
        if (_documents.isNotEmpty || needsCommand) invalid();
        index++;
        finish();
        return _combine(commands.map((c) => c.analyze(depth)).toList());
      }
      if (char == ' ' || char == '\t' || char == '\r') {
        index++;
      } else if (source.startsWith('\\\n', index)) {
        index += 2;
      } else if (char == '#') {
        while (!ended && char != '\n') {
          index++;
        }
      } else if (char == '\n') {
        index++;
        if (!needsCommand) finish();
        _readDocuments();
      } else if (';|&'.contains(char)) {
        final separator = char;
        if (command.words.isEmpty && command.substitutions.isEmpty) invalid();
        final previous = command;
        index++;
        final doubled = !ended && char == separator;
        if (doubled) index++;
        needsCommand = separator == '|' || (separator == '&' && doubled);
        finish();
        if (separator == '|' && !doubled) command.pipedFrom = previous;
      } else if (char == '(') {
        final nested = _ShellParser(source, depth + 1, index + 1);
        command.substitutions.add(nested.parse(end: ')'));
        index = nested.index;
        needsCommand = false;
      } else if (char == ')') {
        invalid();
      } else if (char == '<' || char == '>') {
        _redirect(command);
      } else {
        command.words.add(_word(command));
        needsCommand = false;
      }
    }
    if (end != null || needsCommand || _documents.isNotEmpty) invalid();
    finish();
    return _combine(commands.map((c) => c.analyze(depth)).toList());
  }

  _ShellWord _word(_ShellCommand command) {
    final text = StringBuffer();
    String? quote;
    var dynamic = false;
    var started = false;
    while (!ended) {
      if (quote == null && (char == _end || ' \t\r\n;|&()<>'.contains(char))) {
        break;
      }
      started = true;
      if (char == r'\' && quote != "'") {
        index++;
        if (ended) invalid();
        if (_end == '`' && char == '`') invalid();
        if (char != '\n') {
          // In double quotes, only shell-special characters lose their slash.
          if (quote == '"' && !'\$`"\\'.contains(char)) text.write(r'\');
          text.write(char);
        }
        index++;
      } else if (char == quote) {
        quote = null;
        index++;
      } else if (quote == null && (char == '"' || char == "'")) {
        quote = char;
        index++;
      } else if (quote != "'" &&
          (source.startsWith(r'$(', index) || char == '`')) {
        command.substitutions.add(_substitution());
        text.write(r'$()');
        dynamic = true;
      } else {
        if (char == r'$' && quote != "'") dynamic = true;
        text.write(char);
        index++;
      }
    }
    if (quote != null || !started) invalid();
    return (text: text.toString(), dynamic: dynamic);
  }

  _ShellAnalysis _substitution() {
    if (source.startsWith(r'$((', index)) invalid();
    final backtick = char == '`';
    final nested = _ShellParser(source, depth + 1, index + (backtick ? 1 : 2));
    final result = nested.parse(end: backtick ? '`' : ')');
    index = nested.index;
    return result;
  }

  _ShellAnalysis expansions() {
    if (depth > 4) return _unsafeShell;
    final results = <_ShellAnalysis>[];
    while (!ended) {
      if (char == r'\') {
        index += 2;
      } else if (source.startsWith(r'$(', index) || char == '`') {
        results.add(_substitution());
      } else {
        index++;
      }
    }
    return _combine(results);
  }

  void _redirect(_ShellCommand command) {
    // File descriptors and redirection targets are not executable arguments.
    if (index > 0 &&
        RegExp(r'\d').hasMatch(source[index - 1]) &&
        command.words.isNotEmpty &&
        RegExp(r'^\d+$').hasMatch(command.words.last.text)) {
      command.words.removeLast();
    }
    final input = char == '<';
    final heredoc =
        source.startsWith('<<', index) && !source.startsWith('<<<', index);
    var stripTabs = false;
    if (heredoc) {
      command.redirectedInput = true;
      index += 2;
      if (!ended && char == '-') {
        stripTabs = true;
        index++;
      }
    } else {
      final operator = char;
      index++;
      if (!ended && (char == operator || char == '&' || char == '|')) index++;
      if (!ended && char == operator) index++;
      if (input) command.redirectedInput = true;
    }
    while (!ended && (char == ' ' || char == '\t')) {
      index++;
    }
    final start = index;
    final target = _word(command);
    if (heredoc) {
      if (target.dynamic || target.text.isEmpty) invalid();
      final raw = source.substring(start, index);
      _documents.add(
        _HereDocument(
          command,
          target.text,
          !RegExp('[\'"\\\\]').hasMatch(raw),
          stripTabs,
        ),
      );
    }
  }

  void _readDocuments() {
    for (final document in _documents) {
      final body = StringBuffer();
      var closed = false;
      while (!ended) {
        final newline = source.indexOf('\n', index);
        final line = source.substring(
          index,
          newline < 0 ? source.length : newline,
        );
        index = newline < 0 ? source.length : newline + 1;
        final value = document.stripTabs
            ? line.replaceFirst(RegExp(r'^\t+'), '')
            : line;
        if (value == document.delimiter) {
          closed = true;
          break;
        }
        body.writeln(value);
      }
      if (!closed) invalid();
      document.command.documents.add((
        body: body.toString(),
        expand: document.expand,
      ));
    }
    _documents.clear();
  }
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
  for (final command in _permissionCommands(request)) {
    final label = mergeCommandLabel(command);
    if (label != null) return label;
  }
  return null;
}

AutomatedPermissionKind permissionKind(PermissionRequest request) {
  if (permissionManualReason(request) != null) {
    return AutomatedPermissionKind.manual;
  }
  return permissionMergeLabel(request) != null
      ? AutomatedPermissionKind.merge
      : AutomatedPermissionKind.access;
}

PermissionManualReason? permissionManualReason(PermissionRequest request) {
  for (final metadata in [
    request.metadata,
    jsonObject(request.metadata['input']),
  ]) {
    if (metadata['effect'] == 'deny' || metadata['decision'] == 'deny') {
      return PermissionManualReason.denied;
    }
    if (metadata['requiresSecret'] == true ||
        metadata['requiresLogin'] == true) {
      return PermissionManualReason.credentials;
    }
  }
  final name = request.permission.toLowerCase();
  final type =
      '${request.metadata['type'] ?? ''} ${request.metadata['kind'] ?? ''}'
          .toLowerCase();
  if (RegExp(r'question|askuser|ask_user').hasMatch('$name $type')) {
    return PermissionManualReason.question;
  }
  if (RegExp(
    r'secret|password|credential|login|log_in|oauth|authenticate|sign_in',
  ).hasMatch('$name $type')) {
    return PermissionManualReason.credentials;
  }
  for (final command in _permissionCommands(request)) {
    final reason = _analyzeShell(command).reason;
    if (reason != null) return reason;
  }
  return null;
}

List<String> _permissionCommands(PermissionRequest request) {
  final commands = [
    for (final source in [
      request.metadata,
      jsonObject(request.metadata['input']),
    ])
      for (final key in [
        'command',
        'cmd',
        'command_line',
        'CommandLine',
        'commandLine',
      ])
        if (source[key] is String) source[key] as String,
  ];
  if (commands.isEmpty &&
      const {
        'bash',
        'shell',
        'execute',
        'run_command',
      }.contains(request.permission.toLowerCase())) {
    commands.addAll(request.patterns);
  }
  return commands.toSet().toList();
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
  final commands = _permissionCommands(request);
  if (commands.isEmpty && _toolMergeLabel(request.permission) == null) {
    commands.addAll(request.patterns);
  }
  return commands.every((command) => _analyzeShell(command).onlyMerge);
}
