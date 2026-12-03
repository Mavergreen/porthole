"""Per-app PulseAudio endpoints for a validated Porthole host catalog.

These endpoints are local to the app container. Creating an input does not open
Mac hardware. The media bridge may send PCM only while that source is in use.
"""

from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile


@dataclass(frozen=True)
class AudioDevice:
    kind: str
    endpoint_id: str
    label: str

    @property
    def pulse_name(self):
        return f'porthole_{self.kind}_{self.endpoint_id}'

    def validate(self):
        if self.kind not in ('input', 'output'):
            raise ValueError('unsupported audio device direction')
        if not isinstance(self.endpoint_id, str) or not re.fullmatch(r'[0-9a-f]{64}', self.endpoint_id):
            raise ValueError('invalid audio endpoint identity')
        if (not isinstance(self.label, str) or not self.label
                or len(self.label.encode('utf-8')) > 256
                or any(ord(char) < 32 or ord(char) == 127 for char in self.label)):
            raise ValueError('invalid audio endpoint label')


@dataclass(frozen=True)
class PulseEndpoint:
    device: AudioDevice
    index: int
    fifo: Path


def module_properties(label):
    # PulseAudio parses the module argument, then parses its property list.
    # The outer single quotes protect whitespace; the inner double quotes
    # delimit the property value. The parser consumes the backslash escapes.
    escaped = label.replace('\\', '\\\\').replace('"', '\\"').replace("'", "\\'")
    return 'device.description="' + escaped + '"'


class PulseEndpoints:
    def __init__(self, runtime, environment=None):
        self._temp = tempfile.TemporaryDirectory(prefix='porthole-audio-', dir=runtime)
        self._root = Path(self._temp.name)
        self._env = dict(os.environ if environment is None else environment)
        self.endpoints = {}

    def _pactl(self, *args):
        return subprocess.run(['pactl', *args], env=self._env, timeout=4, check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True).stdout

    def _add(self, device):
        fifo = self._root / device.pulse_name
        kind = 'source' if device.kind == 'input' else 'sink'
        channels = 1 if kind == 'source' else 2
        index = int(self._pactl(
            'load-module', f'module-pipe-{kind}',
            f'{kind}_name={device.pulse_name}',
            f'{kind}_properties=\'' + module_properties(device.label) + "'",
            f'file="{fifo}"', 'format=s16le', 'rate=48000', f'channels={channels}',
        ).strip())
        return PulseEndpoint(device, index, fifo)

    def _remove(self, endpoint):
        self._pactl('unload-module', str(endpoint.index))

    def replace(self, devices):
        if len(devices) > 64:
            raise ValueError('audio device catalog exceeds limit')
        desired = {}
        for device in devices:
            device.validate()
            if device.pulse_name in desired:
                raise ValueError('duplicate audio endpoint identity')
            desired[device.pulse_name] = device

        # Register additions first, so a failed registration does not remove
        # any existing route. A name refresh does not change a stable identity.
        added = {}
        try:
            for name, device in desired.items():
                if name not in self.endpoints:
                    added[name] = self._add(device)
        except (OSError, ValueError, subprocess.SubprocessError):
            for endpoint in added.values():
                self._remove(endpoint)
            raise
        self.endpoints.update(added)
        for name in tuple(self.endpoints):
            if name not in desired:
                self._remove(self.endpoints[name])
                del self.endpoints[name]

    def open_pcm(self, device):
        endpoint = self.endpoints[device.pulse_name]
        if device.kind == 'output':
            mode = os.O_RDONLY
        else:
            mode = os.O_WRONLY
        return os.open(endpoint.fifo, mode | os.O_NONBLOCK | os.O_NOFOLLOW)

    def active(self, device):
        if device.pulse_name not in self.endpoints:
            return False
        category = 'sources' if device.kind == 'input' else 'sinks'
        endpoints = json.loads(self._pactl('-f', 'json', 'list', category))
        return any(item['name'] == device.pulse_name and item['state'].lower() == 'running'
                   for item in endpoints)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        first_error = None
        try:
            for endpoint in self.endpoints.values():
                try:
                    self._remove(endpoint)
                except (OSError, subprocess.SubprocessError) as error:
                    if first_error is None:
                        first_error = error
        finally:
            self.endpoints.clear()
            self._temp.cleanup()
        if exc_type is None and first_error is not None:
            raise first_error
