import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/permission_automation_policy.dart';
import 'package:remote_cli/core/storage/session_policy_store.dart';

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

  test('questions, login, secret input and explicit deny remain manual', () {
    for (final name in [
      'question',
      'AskUserQuestion',
      'login',
      'input_secret',
      'credentials',
    ]) {
      expect(
        shouldAutoApprove(
          const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
          PermissionRequest(id: 'p', sessionId: 's', permission: name),
        ),
        isFalse,
      );
    }
    for (final command in ['gh auth login', 'read -s password']) {
      expect(
        permissionKind(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: 'bash',
            metadata: {'command': command},
          ),
        ),
        AutomatedPermissionKind.manual,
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
  });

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
    'env -S "git merge x"': AutomatedPermissionKind.manual,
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
        sample.value == AutomatedPermissionKind.access,
      );
      expect(
        shouldAutoApprove(
          const SessionPermissionPolicy(autoAccess: true, autoMerge: true),
          request,
        ),
        sample.value != AutomatedPermissionKind.manual,
      );
      if (sample.value == AutomatedPermissionKind.manual) {
        expect(permissionManualReason(request), isNotNull);
      }
    });
  }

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
