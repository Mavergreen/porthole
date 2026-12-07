# platform: host-agnostic -- runs in the Linux guest or its build
"""Audio control and PCM over one private Porthole socket.

Each frame starts with a one-byte type and a four-byte big-endian payload size.
Type 1 contains a UTF-8 JSON object. Type 2 starts with a four-byte big-endian
stream number followed by 48 kHz signed 16-bit little-endian PCM. Microphones
are mono and outputs are stereo. Session stream numbers are never reused.
"""

from collections import deque
import contextlib
from dataclasses import dataclass
import subprocess
import json
import os
import select
import struct
import time

from porthole_device_endpoints import AudioDevice, PulseEndpoints

HEADER = struct.Struct('!BI')
STREAM_ID = struct.Struct('!I')
MAX_CONTROL = 32 * 1024
MAX_PCM = 3840
# A 640x480 camera frame: BGRA, or NV12 when the session asks for it.
VIDEO_FRAME_SIZES = frozenset({640 * 480 * 4, 640 * 480 * 3 // 2})
MAX_STREAMS = 8
# Queued playback per stream, in 20 ms frames: what a slow peer may fall behind by before the
# oldest sound is dropped. Keeping only the newest frame, as this once did, threw sound away
# whenever the socket was busy, and the Mac played it as gaps.
MAX_QUEUED_PCM = 25


class DeviceWire:
    def __init__(self, sock, video=False):
        self.socket = sock
        self.video = video

    def _read(self, size):
        data = bytearray()
        while len(data) < size:
            chunk = self.socket.recv(size - len(data))
            if not chunk:
                raise EOFError
            data.extend(chunk)
        return data

    def receive(self):
        kind, size = HEADER.unpack(self._read(HEADER.size))
        if kind == 1 and 0 < size <= MAX_CONTROL:
            message = json.loads(self._read(size).decode('utf-8'))
            if isinstance(message, dict):
                return message
        elif ((kind == 2 and not self.video and STREAM_ID.size < size <= STREAM_ID.size + MAX_PCM)
              or (kind == 3 and self.video and size - STREAM_ID.size in VIDEO_FRAME_SIZES)):
            data = self._read(size)
            return STREAM_ID.unpack_from(data)[0], data[STREAM_ID.size:]
        raise ValueError('invalid device frame')

    @staticmethod
    def control_frame(message):
        body = json.dumps(message, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
        if len(body) > MAX_CONTROL:
            raise ValueError('device control message exceeds limit')
        return HEADER.pack(1, len(body)) + body

    def send_control(self, message):
        self.socket.sendall(self.control_frame(message))

    @staticmethod
    def pcm_frame(stream, data):
        if not 0 < len(data) <= MAX_PCM:
            raise ValueError('invalid device PCM length')
        return HEADER.pack(2, STREAM_ID.size + len(data)) + STREAM_ID.pack(stream) + data

    def send_pcm(self, stream, data):
        self.socket.sendall(self.pcm_frame(stream, data))


class AudioWriter:
    def __init__(self, socket):
        self.socket = socket
        self._controls = deque()
        self._pcm = {}
        self._current = None

    @property
    def pending(self):
        return self._current is not None or bool(self._controls) or bool(self._pcm)

    def control(self, message):
        if len(self._controls) >= 64:
            raise ConnectionError('device control queue is full')
        if message['type'] == 'close':
            self._pcm.pop(message['stream'], None)
        self._controls.append(DeviceWire.control_frame(message))

    def pcm(self, stream, data):
        self._pcm.setdefault(stream, deque(maxlen=MAX_QUEUED_PCM)).append(DeviceWire.pcm_frame(stream, data))

    def ready_to_write(self):
        if self._current is None:
            if self._controls:
                self._current = memoryview(self._controls.popleft())
            elif self._pcm:
                # Streams take turns, a frame each, so one can't starve another.
                stream = next(iter(self._pcm))
                frames = self._pcm.pop(stream)
                self._current = memoryview(frames.popleft())
                if frames:
                    self._pcm[stream] = frames
            else:
                return
        try:
            length = self.socket.send(self._current)
        except (BlockingIOError, TimeoutError):
            return
        if length <= 0:
            raise ConnectionError('device peer stopped accepting writes')
        self._current = self._current[length:] if length < len(self._current) else None


@dataclass
class AudioStream:
    device: AudioDevice
    fd: int
    ready: bool = False


class AudioSession:
    def __init__(self, connection, runtime, environment=None):
        self._wire = DeviceWire(connection)
        self._writer = AudioWriter(connection)
        self._runtime = runtime
        self._environment = environment
        self._streams = {}
        self._current = {}
        self._attempted = set()
        self._next_stream = 1
        self._catalog_ready = False
        self._devices = {}

    def _close_stream(self, stream):
        entry = self._streams.pop(stream)
        del self._current[entry.device.pulse_name]
        os.close(entry.fd)

    def _catalog(self, message, pulse):
        if message.get('version') != 1 or not isinstance(message.get('devices'), list):
            raise ValueError('unsupported audio catalog')
        devices = []
        for data in message['devices']:
            if (not isinstance(data, dict) or set(data) - {'kind', 'endpoint_id', 'label', 'system_default'}
                    or not {'kind', 'endpoint_id', 'label'} <= data.keys()):
                raise ValueError('invalid audio device')
            device = AudioDevice(**data)
            device.validate()
            devices.append(device)
        default_names = [device.pulse_name for device in devices if device.kind == 'input' and device.system_default]
        if len(default_names) > 1:
            raise ValueError('duplicate default audio input')
        if not default_names:
            pulse.set_default_input(None)
        desired = {device.pulse_name: device for device in devices}
        if len(desired) != len(devices) or len(desired) > 64:
            raise ValueError('invalid audio device catalog size or identity')
        missing_names = pulse.endpoints.keys() - desired.keys()
        attached = pulse.attached_names() if missing_names else set()
        missing = [pulse.endpoints[name].device for name in missing_names & attached]
        # Holding the old endpoint in place while it is being used prevents
        # PulseAudio rescuing the app's active stream to another device.
        pulse.replace([*devices, *missing])
        if default_names and default_names[0] in pulse.endpoints:
            try:
                pulse.set_default_input(default_names[0])
            except subprocess.SubprocessError:
                pass
        self._devices = desired
        for name, stream in tuple(self._current.items()):
            if name not in desired:
                self._close_stream(stream)
                self._writer.control({'type': 'close', 'stream': stream})
        self._catalog_ready = True
        self._attempted.intersection_update(self._current)
        self._writer.control({'type': 'catalog-ready', 'version': 1})

    def _received(self, message, pulse):
        if isinstance(message, dict) and message.get('type') == 'catalog':
            self._catalog(message, pulse)
            return
        stream = message.get('stream') if isinstance(message, dict) else message[0]
        if type(stream) is not int or not 0 < stream < self._next_stream:
            raise ValueError('unknown audio stream')
        entry = self._streams.get(stream)
        if entry is None:
            return  # A frame sent before the peer received the close.
        if isinstance(message, tuple):
            data = message[1]
            if entry.device.kind != 'input' or not entry.ready or len(data) % 2:
                raise ValueError('invalid audio stream payload')
            with contextlib.suppress(BlockingIOError):
                os.write(entry.fd, data)
        elif message.get('type') == 'opened' and not entry.ready:
            entry.ready = True
        elif message.get('type') == 'close':
            self._close_stream(stream)
        else:
            raise ValueError('invalid audio stream control')

    def _poll_activity(self, pulse):
        pulse.refresh_labels(self._devices)
        active = pulse.active_names()
        self._attempted.intersection_update(active)
        for name, stream in tuple(self._current.items()):
            if name not in active:
                self._close_stream(stream)
                self._writer.control({'type': 'close', 'stream': stream})
        retired = pulse.endpoints.keys() - self._devices.keys()
        if retired:
            attached = pulse.attached_names()
            if retired - attached:
                pulse.replace([*self._devices.values(),
                               *(pulse.endpoints[name].device for name in retired & attached)])
        for name, device in self._devices.items():
            if len(self._streams) >= MAX_STREAMS:
                break
            if name not in active or name in self._attempted:
                continue
            self._attempted.add(name)
            try:
                fd = pulse.open_pcm(device)
            except OSError:
                continue
            stream = self._next_stream
            self._next_stream += 1
            self._current[name] = stream
            self._streams[stream] = AudioStream(device, fd)
            self._writer.control({'type': 'open', 'stream': stream,
                                     'kind': device.kind,
                                     'endpoint_id': device.endpoint_id})

    def run(self, existing_pulse=None):
        peer = self._wire.socket
        peer.settimeout(.5)
        try:
            endpoints = (contextlib.nullcontext(existing_pulse) if existing_pulse
                         else PulseEndpoints(self._runtime, self._environment))
            with endpoints as pulse:
                try:
                    next_poll = 0
                    while True:
                        # Include unacknowledged outputs so their FIFO never backs up.
                        output = {entry.fd: stream for stream, entry in self._streams.items()
                                  if entry.device.kind == 'output'}
                        writers = [peer] if self._writer.pending else []
                        readable, writable, _ = select.select([peer, *output], writers, [], .05)
                        # Each pass takes all the sound that is waiting and sends all the socket
                        # takes: one chunk a pass, with the activity poll (pactl) between passes,
                        # moved sound slower than it plays.
                        for fd in readable:
                            stream = output.get(fd)
                            entry = self._streams.get(stream)
                            while entry is not None:
                                try:
                                    data = os.read(fd, MAX_PCM)
                                except BlockingIOError:
                                    break
                                if entry.ready and data:
                                    self._writer.pcm(stream, data)
                                if len(data) < MAX_PCM:
                                    break
                        while writable and self._writer.pending:
                            self._writer.ready_to_write()
                            _, writable, _ = select.select([], [peer], [], 0)
                        if peer in readable:
                            self._received(self._wire.receive(), pulse)
                        if self._catalog_ready and time.monotonic() >= next_poll:
                            self._poll_activity(pulse)
                            next_poll = time.monotonic() + .1
                finally:
                    try:
                        pulse.set_default_input(None)
                    except (OSError, subprocess.SubprocessError):
                        pass
                    for stream in tuple(self._streams):
                        self._close_stream(stream)
        except (EOFError, ConnectionError):
            pass


def drop_inactive_endpoints(pulse):
    attached = pulse.attached_names()
    pulse.replace([endpoint.device for name, endpoint in pulse.endpoints.items() if name in attached])


def serve_devices(runtime, kind, session_type, audio_endpoints):
    # The app user's runtime directory and socket restrict the connection to
    # this container's desktop session and its launcher relay.
    import errno
    import fcntl
    from pathlib import Path
    import socket
    import sys

    path = Path(runtime) / f'porthole-{kind}.sock'
    with open(path.with_suffix('.lock'), 'a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno in (errno.EAGAIN, errno.EACCES):
                return
            raise
        path.unlink(missing_ok=True)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            os.umask(0o077)
            listener.bind(str(path))
            listener.listen(1)
            listener.settimeout(.25)
            try:
                while True:
                    try:
                        if audio_endpoints:
                            drop_inactive_endpoints(audio_endpoints)
                        peer, _ = listener.accept()
                    except TimeoutError:
                        continue
                    except (OSError, subprocess.SubprocessError) as error:
                        print(f'Porthole {kind} broker stopped: {error}', file=sys.stderr, flush=True)
                        return
                    with peer:
                        try:
                            session = session_type(peer, runtime)
                            if audio_endpoints:
                                session.run(audio_endpoints)
                            else:
                                session.run()
                        except (ValueError, OSError, subprocess.SubprocessError) as error:
                            print(f'Porthole {kind} session closed: {error}', file=sys.stderr, flush=True)
            finally:
                path.unlink(missing_ok=True)


if __name__ == '__main__':
    runtime = os.environ['XDG_RUNTIME_DIR']
    with PulseEndpoints(runtime) as pulse:
        serve_devices(runtime, 'audio', AudioSession, pulse)
