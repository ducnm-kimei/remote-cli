import contextlib
import io
from pathlib import Path
import subprocess
import unittest
from unittest import mock

from test_bridge import rc


class LoginSessionInfoTest(unittest.TestCase):
    def probe(self, manager, security):
        output = io.StringIO()
        with mock.patch.object(rc.sys, 'platform', 'darwin'), \
                mock.patch.object(rc.subprocess, 'run', side_effect=[manager, security]) as run, \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            result = rc.login_session_info(Path(__file__).resolve().parent / "home with spaces")
        self.assertEqual(output.getvalue(), '')
        self.assertNotIn('sensitive-output', str(result))
        return result, run

    def test_aqua_requires_successful_metadata_check(self):
        for code in (0, 1):
            result, run = self.probe(subprocess.CompletedProcess([], 0, 'Aqua\n'),
                                     subprocess.CompletedProcess([], code))
            self.assertEqual(result, {'session': 'Aqua', 'keychain': code == 0})
            self.assertEqual(run.call_args_list[0].args[0], ['launchctl', 'managername'])
            args, kwargs = run.call_args_list[1]
            self.assertEqual(args[0][:2], ['security', 'show-keychain-info'])
            self.assertTrue(args[0][2].endswith('Library/Keychains/login.keychain-db'))
            self.assertEqual(kwargs['stdout'], subprocess.DEVNULL)
            self.assertEqual(kwargs['stderr'], subprocess.DEVNULL)

    def test_background_and_probe_errors_are_conservative_and_silent(self):
        for manager in (subprocess.CompletedProcess([], 0, 'Background\n'),
                        subprocess.CompletedProcess([], 1, 'sensitive-output'),
                        FileNotFoundError('sensitive-output'),
                        subprocess.TimeoutExpired('launchctl', 2, output='sensitive-output')):
            for security in (subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 1),
                             OSError('sensitive-output'), subprocess.TimeoutExpired('security', 2)):
                with self.subTest(manager=type(manager), security=type(security)):
                    result, _ = self.probe(manager, security)
                    self.assertFalse(result['keychain'])

    def test_linux_never_probes_macos_tools(self):
        with mock.patch.object(rc.sys, 'platform', 'linux'), mock.patch.object(rc.subprocess, 'run') as run:
            self.assertEqual(rc.login_session_info(Path(__file__).parent), {'session': 'linux', 'keychain': True})
            run.assert_not_called()
