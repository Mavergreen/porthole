# platform: host-agnostic -- runs in the Linux guest or its build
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
import sys
import tempfile


@dataclass(frozen=True)
class AudioDevice:
    kind: str
    endpoint_id: str
    label: str
    system_default: bool = False

    @property
    def pulse_name(self):
        return f'porthole_{self.kind}_{self.endpoint_id}'

    def validate(self):
        if self.kind not in ('input', 'output') or type(self.system_default) is not bool:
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
        self._default_input = None
        self._previous_input = None

    def _pactl(self, *args):
        return subprocess.run(['pactl', *args], env=self._env, timeout=4, check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True).stdout

    def set_default_input(self, name):
        if self._default_input == name:
            return
        try:
            current = self._pactl('get-default-source').strip()
        except subprocess.CalledProcessError:
            current = None
        if name:
            if current != self._default_input:
                self._previous_input = current
            if current != name:
                self._pactl('set-default-source', name)
        elif current == self._default_input and self._previous_input:
            self._pactl('set-default-source', self._previous_input)
        self._default_input = name
        if name is None:
            self._previous_input = None

    def _add(self, device):
        fifo = self._root / device.pulse_name
        kind = 'source' if device.kind == 'input' else 'sink'
        channels = 1 if kind == 'source' else 2
        index = int(self._pactl(
            'load-module', f'module-pipe-{kind}',
            f'{kind}_name={device.pulse_name}',
            f'{kind}_properties=\'' + module_properties(device.label) + "'",
            f'file="{fifo}"', 'format=s16le', 'rate=48000', f'channels={channels}',
            # Unpaced, a pipe sink renders as fast as its reader drains it (~1000x real time),
            # and the Mac keeps only the first 80 ms. The system clock plays it in real time.
            *(['use_system_clock_for_timing=yes'] if kind == 'sink' else []),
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

        # Ordinary failures in one module should leave the other devices
        # available. Register additions before removing old routes.
        for name, device in desired.items():
            if name in self.endpoints:
                continue
            try:
                self.endpoints[name] = self._add(device)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                print(f'Porthole could not register {device.kind} {device.label}: {error}', file=sys.stderr)
        for name in tuple(self.endpoints):
            if name not in desired:
                self._remove(self.endpoints[name])
                del self.endpoints[name]

    def refresh_labels(self, devices):
        renamed = [endpoint for name, endpoint in self.endpoints.items()
                   if name in devices and endpoint.device.label != devices[name].label]
        if not renamed:
            return
        attached = self.attached_names()
        for endpoint in renamed:
            name = endpoint.device.pulse_name
            if name in attached:
                continue
            device = devices[name]
            self._remove(endpoint)
            del self.endpoints[name]
            try:
                self.endpoints[name] = self._add(device)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                print(f'Porthole could not rename {device.kind} {device.label}: {error}', file=sys.stderr)
                self.endpoints[name] = self._add(endpoint.device)

    def open_pcm(self, device):
        endpoint = self.endpoints[device.pulse_name]
        if device.kind == 'output':
            mode = os.O_RDONLY
        else:
            mode = os.O_WRONLY
        return os.open(endpoint.fifo, mode | os.O_NONBLOCK | os.O_NOFOLLOW)

    def active_names(self):
        kinds = {'sources' if endpoint.device.kind == 'input' else 'sinks'
                 for endpoint in self.endpoints.values()}
        return {item['name'] for kind in kinds
                for item in json.loads(self._pactl('-f', 'json', 'list', kind))
                if item['name'] in self.endpoints and item['state'].lower() == 'running'}

    def attached_names(self):
        names = set()
        for kind, stream_type in (('sources', 'source-outputs'), ('sinks', 'sink-inputs')):
            direction = 'input' if kind == 'sources' else 'output'
            if not any(endpoint.device.kind == direction for endpoint in self.endpoints.values()):
                continue
            endpoints = {item['index']: item['name']
                         for item in json.loads(self._pactl('-f', 'json', 'list', kind))
                         if item['name'] in self.endpoints}
            stream_endpoint = 'source' if kind == 'sources' else 'sink'
            for item in json.loads(self._pactl('-f', 'json', 'list', stream_type)):
                if item[stream_endpoint] in endpoints:
                    names.add(endpoints[item[stream_endpoint]])
        return names

    def active(self, device):
        return device.pulse_name in self.active_names()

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
