# platform: host-agnostic -- runs in the Linux guest or its build
"""The camera node takes a Mac frame in whichever format its size says."""
import os
import sys
import types
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', '..', 'base'))
# The format rules need no GStreamer; stand in for it where the image's isn't installed.
if 'gi' not in sys.modules:
    gi = types.ModuleType('gi')
    gi.require_version = lambda *_: None
    repository = types.ModuleType('gi.repository')
    repository.Gst = object()
    gi.repository = repository
    sys.modules.setdefault('gi', gi)
    sys.modules.setdefault('gi.repository', repository)

import porthole_camera_endpoint as endpoint  # noqa: E402


class FrameFormat(unittest.TestCase):
    def test_bgra_from_an_older_viewer(self):
        self.assertEqual(endpoint.frame_format(640 * 480 * 4), 'BGRA')

    def test_nv12_when_asked(self):
        self.assertEqual(endpoint.frame_format(640 * 480 * 3 // 2), 'NV12')

    def test_any_other_size_is_refused(self):
        for length in (0, 640 * 480, 640 * 480 * 4 + 1):
            with self.assertRaises(ValueError):
                endpoint.frame_format(length)

    def test_caps_name_the_format_at_the_bridge_size(self):
        self.assertEqual(endpoint.frame_caps('NV12'),
                         'video/x-raw,format=NV12,width=640,height=480,framerate=30/1')


class PushFrame(unittest.TestCase):
    def test_a_frame_reaches_gstreamer_as_bytes(self):
        filled = []

        class Buffer:
            @staticmethod
            def new_allocate(_allocator, size, _params):
                return Buffer()

            def fill(self, offset, data):
                filled.append(data)

        class Source:
            def emit(self, *_):
                return 'ok'

        class Gst:
            SECOND = 1000000000
            FlowReturn = types.SimpleNamespace(OK='ok')

        Gst.Buffer = Buffer
        saved = endpoint.Gst
        endpoint.Gst = Gst
        try:
            camera = object.__new__(endpoint.PipeWireCamera)
            camera._source, camera._format = Source(), 'NV12'
            self.assertTrue(camera.push_frame(bytearray(640 * 480 * 3 // 2)))
        finally:
            endpoint.Gst = saved
        self.assertIs(type(filled[0]), bytes)


if __name__ == '__main__':
    unittest.main()
