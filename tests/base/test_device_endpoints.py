# platform: host-agnostic -- runs in the Linux guest or its build
"""Run with an isolated PulseAudio server, never the user's session server."""

import contextlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

from porthole_device_endpoints import AudioDevice, PulseEndpoints


@contextlib.contextmanager
def isolated_pulse():
    with tempfile.TemporaryDirectory() as runtime:
        socket = Path(runtime) / 'pulse.sock'
        directory = Path(runtime) / 'state'
        directory.mkdir()
        env = dict(os.environ, XDG_RUNTIME_DIR=runtime, PULSE_SERVER=f'unix:{socket}',
                   PULSE_STATE_PATH=str(directory))
        daemon = subprocess.Popen([
            'pulseaudio', '-n', '--daemonize=no', '--exit-idle-time=-1',
            '-L', f'module-native-protocol-unix socket={socket} auth-anonymous=1 auth-cookie-enabled=0',
        ], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            for _ in range(75):
                ready = subprocess.run(['pactl', 'info'], env=env, capture_output=True)
                if ready.returncode == 0:
                    break
                if daemon.poll() is not None:
                    raise RuntimeError(daemon.stderr.read().decode())
                time.sleep(.04)
            else:
                raise RuntimeError('isolated PulseAudio did not start')
            yield runtime, env
        finally:
            daemon.terminate()
            daemon.wait(timeout=5)
            daemon.stderr.close()


def stop_process(process):
    process.terminate()
    process.wait(timeout=3)


class EndpointTests(unittest.TestCase):
    def test_exact_labels_reconciliation_and_cleanup(self):
        devices = [
            AudioDevice('output', 'a' * 64, 'USB "Desk" \\ Audio'),
            AudioDevice('output', 'b' * 64, 'USB "Desk" \\ Audio'),
            AudioDevice('input', 'c' * 64, 'Built-in Audio (Mic)'),
        ]
        with isolated_pulse() as (runtime, env):
            def objects(kind):
                return json.loads(subprocess.check_output(['pactl', '-f', 'json', 'list', kind], env=env))
            with PulseEndpoints(runtime, env) as bridge:
                bridge.replace(devices)
                self.assertEqual({s['name']: s['description'] for s in objects('sinks')},
                                 {d.pulse_name: d.label for d in devices[:2]})
                input_devices = [s for s in objects('sources') if s['name'] == devices[2].pulse_name]
                self.assertEqual(len(input_devices), 1)
                self.assertEqual(input_devices[0]['description'], devices[2].label)
                self.assertEqual(input_devices[0]['state'].lower(), 'idle')
                ids = {d.pulse_name: bridge.endpoints[d.pulse_name].index for d in devices}
                bridge.replace(devices[1:])
                self.assertEqual([s['name'] for s in objects('sinks')], [devices[1].pulse_name])
                self.assertEqual(bridge.endpoints[devices[2].pulse_name].index, ids[devices[2].pulse_name])
                self.assertFalse(bridge.active(devices[2]))
            self.assertEqual(objects('sinks'), [])
            self.assertEqual(objects('sources'), [])

    def test_pcm_both_directions_and_capture_demand(self):
        speaker = AudioDevice('output', 'a' * 64, 'Fixture Output')
        mic = AudioDevice('input', 'b' * 64, 'Fixture Input')
        sample = bytes.fromhex('6765a595') * 480
        with isolated_pulse() as (runtime, env), PulseEndpoints(runtime, env) as bridge:
            bridge.replace([speaker, mic])
            self.assertFalse(bridge.active(mic))
            with contextlib.ExitStack() as stack:
                playback = bridge.open_pcm(speaker)
                stack.callback(os.close, playback)
                capture = bridge.open_pcm(mic)
                stack.callback(os.close, capture)
                args = ['pacat', '--raw', '--format=s16le', '--rate=48000']
                record = stack.enter_context(subprocess.Popen(
                    [*args, '--record', '--channels=1', '--latency-msec=25',
                     '--device=' + mic.pulse_name], env=env, stdout=subprocess.PIPE))
                stack.callback(stop_process, record)
                play = stack.enter_context(subprocess.Popen(
                    [*args, '--playback', '--channels=2', '--latency-msec=25',
                     '--device=' + speaker.pulse_name], env=env, stdin=subprocess.PIPE))
                stack.callback(stop_process, play)
                os.set_blocking(play.stdin.fileno(), False)
                os.set_blocking(record.stdout.fileno(), False)
                got_record = b''
                got_playback = b''
                marker = sample[:40]
                for _ in range(65):
                    with contextlib.suppress(BlockingIOError):
                        os.write(play.stdin.fileno(), sample * 2)
                    with contextlib.suppress(BlockingIOError):
                        got_playback += os.read(playback, 8192)
                    with contextlib.suppress(BlockingIOError):
                        os.write(capture, sample)
                    got_record += record.stdout.read(8192) or b''
                    if marker in got_playback and marker in got_record:
                        break
                    time.sleep(.02)
                self.assertTrue(marker in got_playback, f"playback got {len(got_playback)} bytes")
                self.assertTrue(marker in got_record, f"recording got {len(got_record)} bytes")
                self.assertTrue(bridge.active(mic))
            for _ in range(30):
                if not bridge.active(mic):
                    break
                time.sleep(.02)
            self.assertFalse(bridge.active(mic))

    def test_output_reaches_the_mac_in_real_time(self):
        # The Mac plays an output's PCM from a few 20 ms buffers. An unpaced pipe sink hands
        # PulseAudio's whole buffer over at once, so all but its first 80 ms were dropped.
        speaker = AudioDevice('output', 'e' * 64, 'Paced Output')
        second = 48000 * 4
        with isolated_pulse() as (runtime, env), PulseEndpoints(runtime, env) as bridge:
            bridge.replace([speaker])
            playback = bridge.open_pcm(speaker)
            try:
                play = subprocess.Popen(['pacat', '--raw', '--format=s16le', '--rate=48000',
                                         '--channels=2', '--playback', '--device=' + speaker.pulse_name],
                                        env=env, stdin=subprocess.PIPE)
                try:
                    play.stdin.write(b'\x01\x02' * second)   # two seconds of sound
                    play.stdin.flush()
                    got, first = 0, None
                    deadline = time.monotonic() + 3
                    while time.monotonic() < deadline and (first is None or time.monotonic() - first < .5):
                        with contextlib.suppress(BlockingIOError):
                            data = os.read(playback, 65536)
                            if data and first is None:
                                first = time.monotonic()
                            got += len(data)
                        time.sleep(.01)
                    self.assertIsNotNone(first, 'no audio reached the output pipe')
                    self.assertLess(got, second * .9, f'{got} bytes in half a second: not paced')
                finally:
                    stop_process(play)
            finally:
                os.close(playback)

    def test_invalid_manifest_never_changes_working_endpoints(self):
        item = AudioDevice('output', 'd' * 64, 'Speakers')
        with isolated_pulse() as (runtime, env), PulseEndpoints(runtime, env) as bridge:
            bridge.replace([item])
            for invalid in [
                AudioDevice('duplex', 'a' * 64, 'Unsupported'),
                AudioDevice('input', '../path', 'Unsafe endpoint ID'),
                AudioDevice('input', 'c' * 64, 'bad\x00label'),
                item,
            ]:
                with self.assertRaises(ValueError):
                    bridge.replace([item, invalid])
                self.assertEqual(list(bridge.endpoints), [item.pulse_name])


if __name__ == '__main__':
    unittest.main()
