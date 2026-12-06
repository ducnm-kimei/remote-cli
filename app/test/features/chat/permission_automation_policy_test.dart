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
    for (final command in [
      'gh auth login',
      'read -s password',
      'eval "git merge main"',
    ]) {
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
