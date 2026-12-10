import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/permission_automation_policy.dart';
import 'package:remote_cli/core/storage/session_policy_store.dart';

import 'shell_command_fixture.dart';

void main() {
  for (final command in [
    'git merge feature',
    'git -C /project merge --no-ff feature',
    'git -c core.editor=true merge feature',
    'gh pr merge 12',
    'gh --repo owner/repo pr merge 12 --squash',
    'scripts/ship.sh 019',
    './scripts/ship.sh 019',
    '/project/scripts/ship.sh 019',
    'bash scripts/ship.sh 019',
    'cd /project && git merge feature',
    'flutter test; gh pr merge 12',
    'bash -lc "git merge feature"',
    'env CI=1 git merge feature',
    'sudo -u developer git merge feature',
    'env -u DEBUG git merge feature',
    'git \\\n merge feature',
  ]) {
    test('recognizes executable merge: $command', () {
      expect(isMergeCommand(command), isTrue);
    });
  }
  for (final command in [
    'git merge-base main HEAD',
    'git branch --merged',
    'git branch --no-merged main',
    'echo merge',
    'echo "git merge feature"',
    "printf '%s' 'gh pr merge 12'",
    'git log --grep=merge',
    'rg "git merge" README.md',
    'cat scripts/ship.sh',
    'git merge --abort',
    'git merge --quit',
    'gh pr merge --help',
    '# git merge feature\ngit status',
    'some-merge-helper main',
    'git "merge-base" HEAD main',
    'git --help merge',
    'command -v git merge',
  ]) {
    test('does not classify text or inspection as merge: $command', () {
      expect(isMergeCommand(command), isFalse);
    });
  }

  test(
    'tool equivalents and nested bridge command metadata are recognized',
    () {
      expect(
        permissionKind(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: 'mcp__github__merge_pull_request',
          ),
        ),
        AutomatedPermissionKind.merge,
      );
      expect(
        permissionKind(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: 'Bash',
            metadata: {
              'input': {'command': 'gh pr merge 12'},
            },
          ),
        ),
        AutomatedPermissionKind.merge,
      );
      expect(
        permissionKind(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: 'read',
            metadata: {'filepath': '/project/merge.txt'},
          ),
        ),
        AutomatedPermissionKind.access,
      );
    },
  );

  test(
    'questions and explicit deny remain manual; Auto access takes the rest',
    () {
      for (final name in ['question', 'AskUserQuestion']) {
        expect(
          shouldAutoApprove(
            const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
            PermissionRequest(id: 'p', sessionId: 's', permission: name),
          ),
          isFalse,
        );
      }
      for (final name in ['login', 'input_secret', 'credentials']) {
        expect(
          shouldAutoApprove(
            const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
            PermissionRequest(id: 'p', sessionId: 's', permission: name),
          ),
          isTrue,
        );
      }
      for (final command in ['gh auth login', 'read -s password']) {
        final request = PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'bash',
          metadata: {'command': command},
        );
        expect(permissionKind(request), AutomatedPermissionKind.manual);
        expect(
          shouldAutoApprove(
            const SessionPermissionPolicy(autoAccess: true),
            request,
          ),
          isTrue,
        );
      }
      expect(
        permissionKind(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: 'read',
            metadata: {'effect': 'deny'},
          ),
        ),
        AutomatedPermissionKind.manual,
      );
    },
  );

  test('timeline labels never include tool input', () {
    expect(
      autoPermissionLabel(
        PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'Bash',
          metadata: {'command': 'git merge private-branch'},
        ),
      ),
      'git merge',
    );
    expect(
      autoPermissionLabel(
        PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'Read',
          metadata: {'file_path': '/private/input'},
        ),
      ),
      'Read',
    );
  });

  test('deny always takes precedence, including nested command input', () {
    for (final key in ['effect', 'decision']) {
      for (final nested in [false, true]) {
        final metadata = <String, dynamic>{
          key: 'deny',
          'command': 'git merge x',
        };
        final request = PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'Bash',
          metadata: nested ? {'input': metadata} : metadata,
        );
        expect(permissionManualReason(request), PermissionManualReason.denied);
        expect(
          shouldAutoApprove(
            const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
            request,
          ),
          isFalse,
        );
      }
    }
  });

  final samples = <String, AutomatedPermissionKind>{
    workshopInspectionCommand: AutomatedPermissionKind.access,
    r'for f in *.txt; do wc -l "$f"; done': AutomatedPermissionKind.access,
    r'while read -r l; do echo "$l"; done < file':
        AutomatedPermissionKind.access,
    'if [ -f a ]; then cat a; else echo no; fi': AutomatedPermissionKind.access,
    'if test -f a; then cat a; elif test -f b; then cat b; else pwd; fi':
        AutomatedPermissionKind.access,
    r'case $x in a) ls;; *) pwd;; esac': AutomatedPermissionKind.access,
    'case x in (a|b) ls;; c) pwd;& *) echo done; esac':
        AutomatedPermissionKind.access,
    'f() { ls; }; f': AutomatedPermissionKind.access,
    r'function f() { local x=$(pwd); export X="git merge x"; ls; }; f':
        AutomatedPermissionKind.access,
    r'git worktree list | while IFS= read -r w; do git -C "$w" status --short; done':
        AutomatedPermissionKind.access,
    'until test -f a; do ls; done': AutomatedPermissionKind.access,
    '{ ls; (pwd && cat a); }': AutomatedPermissionKind.access,
    r'if [[ -f a && $x != "git merge" ]]; then cat a; fi':
        AutomatedPermissionKind.access,
    'read -r line': AutomatedPermissionKind.access,
    r'while IFS= read -r token; do echo "$token"; done < file':
        AutomatedPermissionKind.access,
    r'cat file | while read -sp "Label" line; do echo "$line"; done':
        AutomatedPermissionKind.access,
    r'while read -s line; do echo "$line"; done <<< data':
        AutomatedPermissionKind.access,
    r'for b in a b; do git merge $b; done': AutomatedPermissionKind.merge,
    'if true; then gh pr merge 1; fi': AutomatedPermissionKind.merge,
    r'git worktree list | while read -r w; do git -C "$w" merge x; done':
        AutomatedPermissionKind.merge,
    'case x in a) git merge x;; *) pwd;; esac': AutomatedPermissionKind.merge,
    'f() { git merge x; }; f': AutomatedPermissionKind.merge,
    r'for f in $(git merge x); do echo "$f"; done':
        AutomatedPermissionKind.merge,
    r'for b in a b; do if [ -n "$b" ]; then git merge "$b"; fi; done':
        AutomatedPermissionKind.merge,
    'if false; then pwd; elif true; then gh pr merge 1; else ls; fi':
        AutomatedPermissionKind.merge,
    r'f() { local b=$(git merge x); }; f': AutomatedPermissionKind.merge,
    r'export RESULT=$(gh pr merge 1)': AutomatedPermissionKind.merge,
    r'while IFS= read -r w; do case "$w" in a) git merge-base a b;; *) git status;; esac; done < file':
        AutomatedPermissionKind.access,
    r'if true; then printf "%s" "$(for f in a; do pwd; done)"; fi':
        AutomatedPermissionKind.access,
    'echo "if then for do done"; echo "while"': AutomatedPermissionKind.access,
    r'case "$x" in "git merge") echo ok;; esac': AutomatedPermissionKind.access,
    'if true; then echo "git merge x"; fi': AutomatedPermissionKind.access,
    'while true; do git merge-base --is-ancestor a b; git branch --merged; done':
        AutomatedPermissionKind.access,
    'read -p "Password: " p': AutomatedPermissionKind.manual,
    'read -rs pw': AutomatedPermissionKind.manual,
    'read token': AutomatedPermissionKind.manual,
    'read -r api_key': AutomatedPermissionKind.manual,
    'while true; do read -s x; done': AutomatedPermissionKind.manual,
    'cat file | while read -s x < /dev/tty; do echo ok; done':
        AutomatedPermissionKind.manual,
    'while true; do ls': AutomatedPermissionKind.manual,
    'if true; then ls': AutomatedPermissionKind.manual,
    'for f in a; do ls; fi': AutomatedPermissionKind.manual,
    'case x in a) ls;;': AutomatedPermissionKind.manual,
    '{ ls;': AutomatedPermissionKind.manual,
    'f() { ls;': AutomatedPermissionKind.manual,
    r'$cmd arg': AutomatedPermissionKind.manual,
    r'if true; then $cmd arg; fi': AutomatedPermissionKind.manual,
    r'case x in a) echo $(read -s pw);; esac': AutomatedPermissionKind.manual,
    'while true; do ls; done |': AutomatedPermissionKind.manual,
    '(ls;': AutomatedPermissionKind.manual,
    'git commit -m "\$(cat <<\'EOF\'\nDocument git merge without running it\nEOF\n)"':
        AutomatedPermissionKind.access,
    "cat > f <<'EOF'\ngit merge x\n\$(git merge y)\nEOF":
        AutomatedPermissionKind.access,
    "tee f <<'EOF'\ngh pr merge 12\nEOF": AutomatedPermissionKind.access,
    'echo "\$(date)"': AutomatedPermissionKind.access,
    'ls `pwd`': AutomatedPermissionKind.access,
    'ls -la': AutomatedPermissionKind.access,
    'npm test': AutomatedPermissionKind.access,
    r'cd "$HOME" && npm test 2>&1 | tee results':
        AutomatedPermissionKind.access,
    "eval 'npm test'": AutomatedPermissionKind.access,
    'git merge x': AutomatedPermissionKind.merge,
    'echo \$(git merge x)': AutomatedPermissionKind.merge,
    'echo `gh pr merge 12`': AutomatedPermissionKind.merge,
    "bash <<'EOF'\ngit merge x\nEOF": AutomatedPermissionKind.merge,
    "sh <<'EOF'\nscripts/ship.sh 047\nEOF": AutomatedPermissionKind.merge,
    "source /dev/stdin <<'EOF'\ngh pr merge 12\nEOF":
        AutomatedPermissionKind.merge,
    "cat <<'EOF' | bash\ngit merge x\nEOF": AutomatedPermissionKind.merge,
    'cat <<EOF\n\$(git merge x)\nEOF': AutomatedPermissionKind.merge,
    'eval "git merge x"': AutomatedPermissionKind.merge,
    'time -p git merge x': AutomatedPermissionKind.merge,
    '! git merge x': AutomatedPermissionKind.merge,
    'git -C 2 > /dev/null merge x': AutomatedPermissionKind.merge,
    r'eval "$VAR"': AutomatedPermissionKind.manual,
    r'bash -c "$VAR"': AutomatedPermissionKind.manual,
    'read -s pw': AutomatedPermissionKind.manual,
    'echo \$(read -s pw)': AutomatedPermissionKind.manual,
    "bash <<'EOF'\ngh auth login\nEOF": AutomatedPermissionKind.manual,
    'echo "unterminated': AutomatedPermissionKind.manual,
    'echo \$(git status': AutomatedPermissionKind.manual,
    "cat <<'EOF'\nmissing terminator": AutomatedPermissionKind.manual,
    'npm test &&': AutomatedPermissionKind.manual,
    'echo \$(echo \$(echo \$(echo \$(echo \$(date)))))':
        AutomatedPermissionKind.manual,
  };
  for (final sample in samples.entries) {
    test('shell analysis: ${sample.key}', () {
      final request = PermissionRequest(
        id: 'p',
        sessionId: 's',
        permission: 'Bash',
        metadata: {
          'input': {'command': sample.key},
        },
      );
      expect(permissionKind(request), sample.value);
      expect(
        shouldAutoApprove(
          const SessionPermissionPolicy(autoAccess: true),
          request,
        ),
        sample.value != AutomatedPermissionKind.merge,
      );
      expect(
        shouldAutoApprove(
          const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
          request,
        ),
        isTrue,
      );
      if (sample.value == AutomatedPermissionKind.manual) {
        expect(permissionManualReason(request), isNotNull);
      }
    });
  }

  test('unparsed env split-string still asks as a merge', () {
    final request = PermissionRequest(
      id: 'p',
      sessionId: 's',
      permission: 'Bash',
      metadata: {'command': 'env -S "git merge x"'},
    );
    expect(permissionKind(request), AutomatedPermissionKind.manual);
    expect(
      shouldAutoApprove(
        const SessionPermissionPolicy(autoAccess: true),
        request,
      ),
      isFalse,
    );
    expect(
      shouldAutoApprove(
        const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
        request,
      ),
      isTrue,
    );
  });

  test('the bridge and app share one merge case suite', () {
    final candidates = [
      '../bridge/tests/fixtures/permission_automation_cases.json',
      'bridge/tests/fixtures/permission_automation_cases.json',
      '../../bridge/tests/fixtures/permission_automation_cases.json',
    ];
    final path = candidates.firstWhere(
      (candidate) => File(candidate).existsSync(),
      orElse: () => '',
    );
    expect(path, isNotEmpty, reason: 'shared merge fixture not found');
    final cases =
        jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
    for (final row
        in (cases['commands'] as List).cast<Map<String, dynamic>>()) {
      final command = row['command'] as String;
      expect(mergeCommandLabel(command), row['label'], reason: command);
      expect(onlyMergeCommand(command), row['onlyMerge'], reason: command);
    }
    for (final row in (cases['tools'] as List).cast<Map<String, dynamic>>()) {
      final tool = row['tool'] as String;
      expect(
        permissionMergeLabel(
          PermissionRequest(id: 'p', sessionId: 's', permission: tool),
        ),
        row['label'],
        reason: tool,
      );
    }
  });

  test('unclosed control structures explain the shell syntax limitation', () {
    final request = PermissionRequest(
      id: 'p',
      sessionId: 's',
      permission: 'Bash',
      metadata: {'command': 'while true; do ls'},
    );
    expect(permissionManualReason(request), PermissionManualReason.shellSyntax);
    expect(
      permissionManualReason(request)!.label,
      'lệnh có cú pháp shell phức tạp chưa phân tích được an toàn',
    );
  });

  test('a compound merge and access request requires both modes', () {
    final mixed = PermissionRequest(
      id: 'p',
      sessionId: 's',
      permission: 'Bash',
      metadata: {'command': 'cat file.txt && git merge feature'},
    );
    expect(
      shouldAutoApprove(const SessionPermissionPolicy(autoMerge: true), mixed),
      isFalse,
    );
    expect(
      shouldAutoApprove(const SessionPermissionPolicy(autoAccess: true), mixed),
      isFalse,
    );
    expect(
      shouldAutoApprove(
        const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
        mixed,
      ),
      isTrue,
    );
    final navigation = PermissionRequest(
      id: 'p',
      sessionId: 's',
      permission: 'Bash',
      metadata: {'command': 'cd /project && git merge feature'},
    );
    expect(
      shouldAutoApprove(
        const SessionPermissionPolicy(autoMerge: true),
        navigation,
      ),
      isTrue,
    );
  });

  test('Antigravity command fields classify merges without confusing auth branch names with login', () {
    for (final metadata in [
      {'CommandLine': 'git merge feature-auth'},
      {
        'input': {'command_line': 'gh pr merge 12'},
      },
    ]) {
      expect(
        permissionKind(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: 'run_command',
            metadata: metadata,
          ),
        ),
        AutomatedPermissionKind.merge,
      );
    }
    expect(
      permissionKind(
        PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'Bash',
          patterns: ['gh auth login'],
        ),
      ),
      AutomatedPermissionKind.manual,
    );
    expect(
      permissionKind(
        PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'Read',
          metadata: {
            'input': {'file_path': '/auth/readme.md'},
          },
        ),
      ),
      AutomatedPermissionKind.access,
    );
  });
}
