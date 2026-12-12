import os
from pathlib import Path
import subprocess
import unittest

import isolate_env  # noqa: F401  (must run before the bridge is used)


ROOT = Path(__file__).resolve().parents[2]
MESSAGE = ('Không xác thực được với GitHub (thường do chạy ngoài phiên Aqua của macOS hoặc token hết hạn). '
           'Chạy `gh auth status`; nếu từ app thì khởi động lại bridge.')


class GitAuthPreflightTest(unittest.TestCase):
    def preflight(self, code):
        # Mock git before sourcing lib.sh, including both root lookups. Never
        # access the main checkout or a real remote/keychain during these tests.
        script = r'''
git() {
  case "$*" in
    *'rev-parse --show-toplevel') printf '%s\n' "$AUTH_TEST_ROOT" ;;
    *'rev-parse --path-format=absolute --git-common-dir') printf '%s/.git\n' "$AUTH_TEST_ROOT" ;;
    "-C $AUTH_TEST_ROOT ls-remote --exit-code origin HEAD")
      [[ "$GIT_TERMINAL_PROMPT" == 0 ]] || return 99
      printf 'sensitive-output\n'; printf 'sensitive-error\n' >&2
      return "$AUTH_TEST_CODE" ;;
    *) return 98 ;;
  esac
}
source scripts/lib.sh
preflight_git_auth
'''
        # Bash startup warnings from the caller's locale are unrelated to the helper.
        return subprocess.run(['bash', '-c', script], cwd=ROOT, capture_output=True, encoding='utf-8',
                              env=dict(os.environ, AUTH_TEST_ROOT=str(ROOT), AUTH_TEST_CODE=str(code),
                                       GIT_TERMINAL_PROMPT='1', LC_ALL='C'))

    def test_success_is_silent(self):
        result = self.preflight(0)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout + result.stderr, '')

    def test_failure_dies_with_actionable_message_and_no_git_output(self):
        result = self.preflight(128)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, '')
        self.assertIn(MESSAGE, result.stderr)
        self.assertNotIn('sensitive-', result.stderr)
