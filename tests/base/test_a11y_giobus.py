# platform: host-agnostic -- runs in the Linux guest or its build (needs PyGObject and a session bus)
"""porthole_a11y's GioBus against a real D-Bus peer that never answers: a late call is a timeout,
never an error or a made-up record."""

import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import time
import unittest

from gi.repository import Gio, GLib

_path = os.environ.get('PORTHOLE_A11Y_MODULE',
                       str(Path(__file__).resolve().parents[2] / 'base' / 'porthole_a11y.py'))
_spec = importlib.util.spec_from_file_location('porthole_a11y', _path)
a11y = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(a11y)

# A peer on the session bus: /echo answers Echo at once; nothing sent to /hang is ever answered,
# whatever its interface (as an app whose main thread is stuck).
PEER = r'''
from gi.repository import Gio, GLib
xml = "<node><interface name='x.Y'><method name='Echo'><arg type='s' direction='out'/></method></interface></node>"
info = Gio.DBusNodeInfo.new_for_xml(xml).interfaces[0]
def call(conn, sender, path, iface, method, params, invocation):
    invocation.return_value(GLib.Variant('(s)', ('hi',)))
def swallow(conn, message, incoming):
    return None if incoming and message.get_path() == '/hang' else message
def acquired(conn, name):
    conn.register_object('/echo', info, call, None, None)
    conn.add_filter(swallow)
    print('ready', flush=True)
Gio.bus_own_name(Gio.BusType.SESSION, 'x.Hang', 0, acquired, None, None)
GLib.MainLoop().run()
'''
NAME = 'x.Hang'
HANG = (NAME, '/hang', 'x.Y', 'Hang', None, None)
ECHO = (NAME, '/echo', 'x.Y', 'Echo', None, None)


class RealBusTimeouts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.peer = subprocess.Popen([sys.executable, '-c', PEER], stdout=subprocess.PIPE, text=True)
        assert cls.peer.stdout.readline().strip() == 'ready'
        cls.bus = a11y.GioBus(Gio, GLib, os.environ['DBUS_SESSION_BUS_ADDRESS'])

    @classmethod
    def tearDownClass(cls):
        cls.peer.kill()
        cls.peer.wait()
        cls.peer.stdout.close()

    def test_calls_that_never_answer_are_timeouts_in_about_the_deadline(self):
        for _ in range(50):
            start = time.monotonic()
            replies = self.bus.many([HANG] * 3)
            self.assertLess(time.monotonic() - start, 0.5)
            self.assertEqual([type(r) for r in replies], [TimeoutError] * 3, replies)

    def test_an_answer_in_time_is_kept_beside_a_timeout(self):
        echo, hang = self.bus.many([ECHO, HANG])
        self.assertEqual(echo, ('hi',))
        self.assertIsInstance(hang, TimeoutError)

    def test_questions_to_a_hung_app_are_answered_late(self):
        # Late, never gone or an error: the app may still be there (round 7's K1).
        adapter = a11y.AtspiAdapter(self.bus)
        for op in ('element', 'children', 'range_extents'):
            reply = a11y.handle({'id': 1, 'op': op, 'ref': NAME + '/hang', 'start': 0, 'end': 1},
                                adapter)
            self.assertEqual(reply, {'id': 1, 'late': True}, op)


if __name__ == '__main__':
    unittest.main()
