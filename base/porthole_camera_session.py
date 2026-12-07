# platform: host-agnostic -- runs in the Linux guest or its build
"""Receive Mac frames on a private camera socket and publish PipeWire nodes."""

from dataclasses import dataclass
import select
import sys
import time
from gi.repository import GLib

from porthole_camera_endpoint import PipeWireCamera, camera_nodes
from porthole_device_session import DeviceWire, serve_devices


@dataclass
class CameraStream:
    endpoint: str
    ready: bool = False


class CameraSession:
    def __init__(self, socket, runtime):
        self._wire = DeviceWire(socket, video=True)
        self._nodes = {}
        self._labels = {}
        self._streams = {}
        self._attempted = set()
        self._retry_at = {}
        self._next_stream = 1

    def _close_stream(self, stream, tell_peer):
        self._streams.pop(stream)
        if tell_peer:
            self._wire.send_control({'type': 'close', 'stream': stream})

    def _catalog(self, message):
        items = message.get('devices')
        if message.get('version') != 1 or not isinstance(items, list) or len(items) > 16:
            raise ValueError('invalid camera catalog')
        desired = {}
        for item in items:
            if not isinstance(item, dict) or item.keys() != {'kind', 'endpoint_id', 'label'}:
                raise ValueError('invalid camera device')
            endpoint = item['endpoint_id']
            if item['kind'] != 'camera' or not isinstance(endpoint, str) or endpoint in desired:
                raise ValueError('invalid camera identity')
            desired[endpoint] = item['label']
        for stream, binding in tuple(self._streams.items()):
            if binding.endpoint not in desired or desired[binding.endpoint] != self._labels[binding.endpoint]:
                self._close_stream(stream, True)
        for endpoint, node in tuple(self._nodes.items()):
            if endpoint not in desired or desired[endpoint] != self._labels[endpoint]:
                node.close()
                del self._nodes[endpoint]
                self._attempted.discard(endpoint)
        self._labels = desired
        self._retry_at = {endpoint: when for endpoint, when in self._retry_at.items() if endpoint in desired}
        self._ensure_nodes()
        self._wire.send_control({'type': 'catalog-ready', 'version': 1})

    def _ensure_nodes(self):
        now = time.monotonic()
        for endpoint, label in self._labels.items():
            node = self._nodes.get(endpoint)
            if now < self._retry_at.get(endpoint, 0):
                continue
            try:
                if node:
                    node.check_error()
                else:
                    self._nodes[endpoint] = PipeWireCamera(endpoint, label)
                    self._retry_at.pop(endpoint, None)
            except (RuntimeError, GLib.Error) as error:
                if node:
                    node.close()
                    del self._nodes[endpoint]
                self._retry_at[endpoint] = now + 2
                print(f'Porthole camera {label}: {error}', file=sys.stderr, flush=True)

    def _receive(self, message):
        if isinstance(message, dict) and message.get('type') == 'catalog':
            self._catalog(message)
            return
        stream = message.get('stream') if isinstance(message, dict) else message[0]
        if type(stream) is not int or not 0 < stream < self._next_stream:
            raise ValueError('unknown camera stream')
        binding = self._streams.get(stream)
        if not binding:
            return
        if isinstance(message, tuple) and binding.ready:
            if not self._nodes[binding.endpoint].push_frame(message[1]):
                self._close_stream(stream, True)
        elif isinstance(message, dict) and message.get('type') == 'opened' and not binding.ready:
            binding.ready = True
        elif isinstance(message, dict) and message.get('type') == 'close':
            self._close_stream(stream, False)
            # The native camera became unavailable. Remove the live node so
            # its consumer sees the disconnect instead of stale black frames.
            node = self._nodes.pop(binding.endpoint, None)
            if node:
                node.close()
            self._attempted.discard(binding.endpoint)
            self._retry_at[binding.endpoint] = time.monotonic() + 2
        else:
            raise ValueError('invalid camera stream message')

    def _poll(self):
        self._ensure_nodes()
        states = camera_nodes() if self._nodes else {}
        active = {endpoint for endpoint, node in self._nodes.items() if states.get(node.name) == 'running'}
        self._attempted.intersection_update(active)
        for stream, binding in tuple(self._streams.items()):
            if binding.endpoint not in active:
                self._close_stream(stream, True)
        for endpoint in active - self._attempted:
            if len(self._streams) >= 2:
                break
            self._attempted.add(endpoint)
            stream = self._next_stream
            self._next_stream += 1
            self._streams[stream] = CameraStream(endpoint)
            # NV12 keeps 15 frames a second within what the container link carries; a viewer that
            # predates it ignores the request and sends BGRA, which the node also takes.
            self._wire.send_control({'type': 'open', 'stream': stream, 'kind': 'camera',
                                     'endpoint_id': endpoint, 'format': 'nv12'})

    def run(self):
        peer = self._wire.socket
        peer.settimeout(.5)
        next_poll = 0
        try:
            while True:
                readable, _, _ = select.select([peer], [], [], .05)
                # Take everything already waiting before anything slower (the node poll runs
                # pw-dump): one message per pass let Mac frames queue in the socket, and the
                # camera ran seconds behind.
                while readable:
                    self._receive(self._wire.receive())
                    readable, _, _ = select.select([peer], [], [], 0)
                if self._labels and time.monotonic() >= next_poll:
                    self._poll()
                    next_poll = time.monotonic() + .15
        except (EOFError, ConnectionError):
            pass
        finally:
            for node in self._nodes.values():
                node.close()


if __name__ == '__main__':
    import os
    serve_devices(os.environ['XDG_RUNTIME_DIR'], 'camera', CameraSession, None)
