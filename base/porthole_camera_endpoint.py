# platform: host-agnostic -- runs in the Linux guest or its build
"""A named userspace PipeWire camera fed with bounded 640x480 frames, BGRA or NV12."""

import json
import re
import subprocess

import gi

gi.require_version('Gst', '1.0')
from gi.repository import Gst


WIDTH = 640
HEIGHT = 480
FPS = 30
FRAME_BYTES = WIDTH * HEIGHT * 4
NV12_FRAME_BYTES = WIDTH * HEIGHT * 3 // 2


def frame_format(length):
    """The format a Mac frame of this many bytes is in. The viewer sends NV12 when asked (it is 2.6
    times smaller, and BGRA saturated the container link); an older viewer always sends BGRA."""
    formats = {FRAME_BYTES: 'BGRA', NV12_FRAME_BYTES: 'NV12'}
    if length not in formats:
        raise ValueError('invalid camera frame size')
    return formats[length]


def frame_caps(pixel_format):
    return f'video/x-raw,format={pixel_format},width={WIDTH},height={HEIGHT},framerate={FPS}/1'


class PipeWireCamera:
    def __init__(self, endpoint_id, label):
        if not isinstance(endpoint_id, str) or not re.fullmatch(r'[0-9a-f]{64}', endpoint_id):
            raise ValueError('invalid camera endpoint identity')
        if (not isinstance(label, str) or not label or len(label.encode('utf-8')) > 256
                or any(ord(char) < 32 or ord(char) == 127 for char in label)):
            raise ValueError('invalid camera label')
        Gst.init(None)
        self.name = f'porthole_camera_{endpoint_id}'
        self._pipeline = Gst.parse_launch(
            'appsrc name=frames is-live=true format=time do-timestamp=true '
            'max-buffers=2 max-bytes=0 block=false leaky-type=downstream '
            f'caps={frame_caps("BGRA")} '
            '! videoconvert ! video/x-raw,format=I420 ! pipewiresink name=camera mode=provide async=false'
        )
        self._source = self._pipeline.get_by_name('frames')
        self._format = 'BGRA'
        properties = Gst.Structure.new_empty('properties')
        for key, value in {'media.class': 'Video/Source', 'media.role': 'Camera',
                           'node.name': self.name, 'node.description': label}.items():
            properties.set_value(key, value)
        self._pipeline.get_by_name('camera').set_property('stream-properties', properties)
        if self._pipeline.set_state(Gst.State.PLAYING) == Gst.StateChangeReturn.FAILURE:
            self.close()
            raise RuntimeError('could not register PipeWire camera')
        # Preroll with a black frame before the first Linux consumer. It
        # negotiates the node format without starting Mac hardware.
        if not self.push_frame(bytes(FRAME_BYTES)):
            self.close()
            raise RuntimeError('could not prime PipeWire camera')

    def push_frame(self, frame):
        pixel_format = frame_format(len(frame))
        if pixel_format != self._format:
            # Only the source side renegotiates; videoconvert keeps the consumer's format.
            self._source.set_property('caps', Gst.Caps.from_string(frame_caps(pixel_format)))
            self._format = pixel_format
        buffer = Gst.Buffer.new_allocate(None, len(frame), None)
        # bytes, never a bytearray: PyGObject copies a bytearray element by element (40 ms for an
        # NV12 frame, longer than a frame lasts at 30 a second), so frames queued and the picture
        # ran late. bytes go across in one copy (under a millisecond).
        buffer.fill(0, bytes(frame))
        buffer.duration = Gst.SECOND // FPS
        return self._source.emit('push-buffer', buffer) == Gst.FlowReturn.OK

    def check_error(self):
        event = self._pipeline.get_bus().pop_filtered(Gst.MessageType.ERROR)
        if event:
            error, detail = event.parse_error()
            raise RuntimeError(error.message)

    def close(self):
        self._pipeline.set_state(Gst.State.NULL)


def camera_nodes(environment=None, *, porthole_only=True):
    nodes = json.loads(subprocess.check_output(['pw-dump'], env=environment, timeout=2))
    return {item['info']['props']['node.name']: item['info']['state']
            for item in nodes if item['type'] == 'PipeWire:Interface:Node'
            and item['info']['props'].get('media.class') == 'Video/Source'
            and 'node.name' in item['info']['props']
            and (not porthole_only or item['info']['props']['node.name'].startswith('porthole_camera_'))}
