# platform: host-agnostic -- runs in the Linux guest or its build, and on the Mac
"""porthole-cli-session: one long-lived parent per Mac terminal session for an app's CLI."""

import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HELPER = os.environ.get('PORTHOLE_CLI_SESSION_HELPER') or str(
    Path(__file__).resolve().parents[2] / 'base' / 'porthole-cli-session.py')


class CliSessionTests(unittest.TestCase):
    def setUp(self):
        self.runtime = tempfile.TemporaryDirectory()
        self.env = dict(os.environ, XDG_RUNTIME_DIR=self.runtime.name, PORTHOLE_CLI_SESSION_IDLE='1.5')

    def tearDown(self):
        time.sleep(1.8)   # let parents reach their idle exit
        self.runtime.cleanup()

    def run_cli(self, key, *argv, **kwargs):
        return subprocess.run([sys.executable, HELPER, 'run', key, 'Terminal', *argv],
                              env=self.env, capture_output=True, timeout=20, **kwargs)

    def test_calls_from_one_terminal_share_one_parent(self):
        parent = lambda key: self.run_cli(key, 'sh', '-c', 'echo $PPID').stdout.strip()
        first, second = parent('mac-session-1'), parent('mac-session-1')
        self.assertTrue(first.isdigit())
        self.assertEqual(first, second, 'a second call from the same terminal got a new parent')
        self.assertNotEqual(first, parent('mac-session-2'), 'another terminal must get its own parent')

    def test_stdio_bytes_and_exit_status_pass_through(self):
        payload = bytes(range(256)) * 64
        result = self.run_cli('io', 'sh', '-c', 'cat; echo oops >&2; exit 7', input=payload)
        self.assertEqual(result.stdout, payload)
        self.assertEqual(result.stderr, b'oops\n')
        self.assertEqual(result.returncode, 7)

    def test_a_missing_program_says_so(self):
        result = self.run_cli('missing', '/nonexistent/op')
        self.assertEqual(result.returncode, 127)
        self.assertIn(b'/nonexistent/op', result.stderr)

    def test_a_signal_to_the_caller_reaches_the_program(self):
        caller = subprocess.Popen([sys.executable, HELPER, 'run', 'sig', 'Terminal', 'sleep', '30'],
                                  env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        time.sleep(.5)
        caller.send_signal(signal.SIGTERM)
        caller.communicate(timeout=10)
        self.assertEqual(caller.returncode, -signal.SIGTERM)

    def test_the_parent_exits_once_idle(self):
        pid = self.run_cli('idle', 'sh', '-c', 'echo $PPID').stdout.strip()
        time.sleep(2.5)
        self.assertNotEqual(pid, self.run_cli('idle', 'sh', '-c', 'echo $PPID').stdout.strip(),
                            'an idle parent must exit; the next call starts a new one')

    def test_the_session_is_led_by_the_named_parent(self):
        # 1Password identifies a caller by its session and names the session leader's
        # executable, so the long-lived parent must lead the session under its own name.
        leader = Path(self.runtime.name) / 'Mac Terminal'
        leader.symlink_to(sys.executable)
        self.env['PORTHOLE_CLI_SESSION_LEADER'] = str(leader)
        result = self.run_cli('named', sys.executable, '-c',
                              'import os; print(os.getsid(0) == os.getppid())')
        self.assertEqual(result.stdout.strip(), b'True', result.stderr)
        again = self.run_cli('named', 'sh', '-c', 'echo $PPID').stdout.strip()
        first = self.run_cli('named', 'sh', '-c', 'echo $PPID').stdout.strip()
        self.assertEqual(again, first)

    def test_a_bad_session_key_is_refused(self):
        self.assertNotEqual(self.run_cli('../x', 'true').returncode, 0)


if __name__ == '__main__':
    unittest.main()
