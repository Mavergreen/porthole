# platform: host-agnostic -- contract tests everywhere, real Xvfb checks in Linux
"""Contract and real-Xvfb checks for the common screen-state helper."""
import ctypes as C
import os
from pathlib import Path
import subprocess
import sys
import unittest

HELPER = Path(os.environ.get('PORTHOLE_SCREEN_STATE_HELPER',
              str(Path(__file__).resolve().parents[2] / 'base/porthole-x-screen-state')))


class Contract(unittest.TestCase):
    def run_helper(self, *args, display=':65530'):
        return subprocess.run([sys.executable, str(HELPER), *args],
                              env=dict(os.environ, DISPLAY=display),
                              capture_output=True, text=True, timeout=5)

    def test_invalid_arguments_fail_before_display_lookup(self):
        for args in [(), ('bogus',), ('active', 'extra')]:
            result = self.run_helper(*args)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn('usage:', result.stderr)

    def test_unavailable_display_is_an_actionable_failure(self):
        result = self.run_helper('active')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('cannot open X display', result.stderr)


@unittest.skipUnless(os.environ.get('PORTHOLE_TEST_XVFB'), 'requires isolated Xvfb')
class Xvfb(Contract):
    def test_forced_state_and_zero_idle_timeout(self):
        # Keep a connection open so Xvfb cannot reset after each helper exits.
        x = C.CDLL('libX11.so.6')
        x.XOpenDisplay.restype = C.c_void_p
        x.XDefaultRootWindow.argtypes = [C.c_void_p]
        x.XDefaultRootWindow.restype = C.c_ulong
        x.XGetScreenSaver.argtypes = [C.c_void_p] + [C.POINTER(C.c_int)] * 4
        x.XCloseDisplay.argtypes = [C.c_void_p]
        d = x.XOpenDisplay(None)
        self.assertTrue(d)
        class Info(C.Structure):
            _fields_ = [('window', C.c_ulong), ('state', C.c_int),
                        ('kind', C.c_int), ('til_or_since', C.c_ulong),
                        ('idle', C.c_ulong), ('event_mask', C.c_ulong)]
        ss = C.CDLL('libXss.so.1')
        ss.XScreenSaverQueryInfo.argtypes = [C.c_void_p, C.c_ulong, C.POINTER(Info)]
        try:
            for command, expected in [('active', 1), ('inactive', 0), ('active', 1), ('inactive', 0)]:
                result = self.run_helper(command, display=os.environ['DISPLAY'])
                self.assertEqual(result.returncode, 0, result.stderr)
                info = Info()
                self.assertTrue(ss.XScreenSaverQueryInfo(d, x.XDefaultRootWindow(d), C.byref(info)))
                if expected:
                    self.assertEqual(info.state, 1)
                else:
                    # -s 0 reports ScreenSaverDisabled (3), not ScreenSaverOff (0).
                    self.assertIn(info.state, (0, 3))
                values = [C.c_int() for _ in range(4)]
                x.XGetScreenSaver(d, *(C.byref(v) for v in values))
                self.assertEqual(values[0].value, 0, 'helper must not re-enable idle activation')
        finally:
            x.XCloseDisplay(d)


if __name__ == '__main__':
    unittest.main()
