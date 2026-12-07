# platform: host-agnostic -- runs in the Linux guest or its build
import concurrent.futures
import contextlib
import json
import os
import socket
import struct
import time
import subprocess
import unittest

from porthole_device_session import (AudioSession, AudioWriter, DeviceWire, MAX_QUEUED_PCM,
                                     drop_inactive_endpoints)
from porthole_device_endpoints import PulseEndpoints
from test_device_endpoints import isolated_pulse


@contextlib.contextmanager
def socket_pair():
    first, second = socket.socketpair()
    with first, second:
        yield first, second


def stop_player(player):
    player.terminate()
    player.wait(timeout=4)


class SessionTests(unittest.TestCase):
    def test_capture_is_demand_driven_with_exact_endpoint(self):
        wanted_id = 'a' * 64
        other_id = 'b' * 64
        with (isolated_pulse() as (runtime, env), socket_pair() as (mac, linux),
              concurrent.futures.ThreadPoolExecutor() as executor):
            worker = AudioSession(linux, runtime, env)
            running = executor.submit(worker.run)
            mac.settimeout(4)
            host = DeviceWire(mac)
            try:
                host.send_control({'type': 'catalog', 'version': 1, 'devices': [
                    {'kind': 'input', 'endpoint_id': wanted_id, 'label': 'Chosen Mic'},
                    {'kind': 'input', 'endpoint_id': other_id, 'label': 'Other Mic'},
                ]})
                self.assertEqual(host.receive(), {'type': 'catalog-ready', 'version': 1})
                mac.settimeout(.3)
                with self.assertRaises(TimeoutError):
                    host.receive()
                mac.settimeout(4)
                mic = subprocess.Popen([
                    'pacat', '--record', '--raw', '--format=s16le', '--rate=48000',
                    '--channels=1', '--device=porthole_input_' + wanted_id,
                ], env=env, stdout=subprocess.DEVNULL)
                try:
                    opened = host.receive()
                    self.assertEqual(opened['type'], 'open')
                    self.assertEqual(opened['endpoint_id'], wanted_id)
                    self.assertEqual(opened['kind'], 'input')
                    host.send_control({'type': 'opened', 'stream': opened['stream']})
                    host.send_pcm(opened['stream'], b'\x01\x02' * 480)
                finally:
                    mic.terminate()
                    mic.wait(timeout=4)
                self.assertEqual(host.receive(), {'type': 'close', 'stream': opened['stream']})
            finally:
                mac.shutdown(socket.SHUT_RDWR)
                running.result(timeout=6)
                sources = json.loads(subprocess.check_output(['pactl', '-f', 'json', 'list', 'sources'], env=env))
                self.assertEqual(sources, [])

    def test_suspended_recording_never_moves_to_another_mic(self):
        a = 'a' * 64
        b = 'b' * 64
        with (isolated_pulse() as (runtime, env), socket_pair() as (mac, linux),
              concurrent.futures.ThreadPoolExecutor() as executor, PulseEndpoints(runtime, env) as pulse,
              contextlib.ExitStack() as stack):
            running = executor.submit(AudioSession(linux, runtime, env).run, pulse)
            mac.settimeout(3)
            host = DeviceWire(mac)
            catalog = [{'kind': 'input', 'endpoint_id': item, 'label': 'Mic'} for item in (a, b)]
            wanted = 'porthole_input_' + a

            def sources():
                return json.loads(subprocess.check_output(['pactl', '-f', 'json', 'list', 'sources'], env=env))

            try:
                host.send_control({'type': 'catalog', 'version': 1, 'devices': catalog})
                self.assertEqual(host.receive()['type'], 'catalog-ready')
                subprocess.check_call(['pactl', 'set-default-source', 'porthole_input_' + b], env=env)
                mic = stack.enter_context(subprocess.Popen([
                    'pacat', '--record', '--raw', '--format=s16le', '--rate=48000',
                    '--channels=1', '--device=' + wanted,
                ], env=env, stdout=subprocess.DEVNULL))
                stack.callback(stop_player, mic)
                opened = host.receive()
                self.assertEqual(opened['endpoint_id'], a)
                subprocess.check_call(['pactl', 'suspend-source', wanted, '1'], env=env)
                host.send_control({'type': 'catalog', 'version': 1, 'devices': catalog[1:]})
                self.assertEqual(host.receive(), {'type': 'close', 'stream': opened['stream']})
                self.assertEqual(host.receive()['type'], 'catalog-ready')
                self.assertIn(wanted, [item['name'] for item in sources()])
                mac.settimeout(.2)
                with self.assertRaises(TimeoutError):
                    host.receive()
            finally:
                mac.shutdown(socket.SHUT_RDWR)
                running.result(timeout=5)
            drop_inactive_endpoints(pulse)
            self.assertEqual([item['name'] for item in sources()], [wanted])

    def test_two_outputs_remain_independently_routable(self):
        device_ids = ['a' * 64, 'b' * 64]
        markers = [bytes.fromhex('bf0338ec') * 8, bytes.fromhex('13a6196f') * 8]
        with (isolated_pulse() as (runtime, env), socket_pair() as (mac, linux),
              concurrent.futures.ThreadPoolExecutor() as executor, contextlib.ExitStack() as stack):
            running = executor.submit(AudioSession(linux, runtime, env).run)
            mac.settimeout(3)
            host = DeviceWire(mac)
            players = []
            try:
                host.send_control({'type': 'catalog', 'version': 1, 'devices': [
                    {'kind': 'output', 'endpoint_id': device, 'label': 'Speaker'}
                    for device in device_ids
                ]})
                self.assertEqual(host.receive()['type'], 'catalog-ready')
                for device in device_ids:
                    player = stack.enter_context(subprocess.Popen([
                        'pacat', '--playback', '--raw', '--format=s16le', '--rate=48000',
                        '--channels=2', '--latency-msec=30', '--device=porthole_output_' + device,
                    ], env=env, stdin=subprocess.PIPE))
                    stack.callback(stop_player, player)
                    os.set_blocking(player.stdin.fileno(), False)
                    players.append(player)
                mapped = {}
                seen = {}
                deadline = time.monotonic() + 3
                while len(seen) < 2 and time.monotonic() < deadline:
                    for marker, player in zip(markers, players):
                        with contextlib.suppress(BlockingIOError):
                            os.write(player.stdin.fileno(), marker * 120)
                    message = host.receive()
                    if isinstance(message, dict):
                        self.assertEqual(message['type'], 'open')
                        mapped[message['stream']] = device_ids.index(message['endpoint_id'])
                        host.send_control({'type': 'opened', 'stream': message['stream']})
                    else:
                        stream, data = message
                        index = mapped[stream]
                        self.assertTrue(markers[1 - index] not in data)
                        if markers[index] in data:
                            seen[index] = stream
                self.assertEqual(set(seen), {0, 1})
                self.assertNotEqual(seen[0], seen[1])
            finally:
                mac.shutdown(socket.SHUT_RDWR)
                running.result(timeout=6)

    def test_queued_audio_keeps_order_and_partial_frame(self):
        class PartialSender:
            def __init__(self):
                self.data = bytearray()

            def send(self, data):
                count = min(len(data), 3)
                self.data.extend(data[:count])
                return count

        pipe = PartialSender()
        writer = AudioWriter(pipe)
        writer.pcm(1, b'1234')
        writer.ready_to_write()
        writer.pcm(1, b'5678')
        writer.pcm(1, b'90ab')
        writer.control({'type': 'opened', 'stream': 2})
        while writer.pending:
            writer.ready_to_write()
        self.assertEqual(pipe.data, DeviceWire.pcm_frame(1, b'1234') +
                         DeviceWire.control_frame({'type': 'opened', 'stream': 2}) +
                         DeviceWire.pcm_frame(1, b'5678') + DeviceWire.pcm_frame(1, b'90ab'))

    def test_queued_audio_drops_the_oldest_past_its_bound(self):
        class Sender:
            def __init__(self):
                self.data = bytearray()

            def send(self, data):
                self.data.extend(data)
                return len(data)

        pipe = Sender()
        writer = AudioWriter(pipe)
        for i in range(MAX_QUEUED_PCM + 5):
            writer.pcm(1, b'%04d' % i)
        while writer.pending:
            writer.ready_to_write()
        self.assertEqual(pipe.data, b''.join(DeviceWire.pcm_frame(1, b'%04d' % i)
                                             for i in range(5, MAX_QUEUED_PCM + 5)))

    def test_oversized_header_rejected_without_reading_body(self):
        with socket_pair() as (a, b):
            a.sendall(struct.pack('!BI', 1, 999999))
            with self.assertRaises(ValueError):
                DeviceWire(b).receive()

    def test_camera_frames_arrive_as_bgra_or_nv12_and_nothing_else(self):
        for length, accepted in ((640 * 480 * 4, True), (640 * 480 * 3 // 2, True),
                                 (640 * 480 * 2, False)):
            with socket_pair() as (a, b):
                frame = struct.pack('!BII', 3, 4 + length, 7)
                if accepted:
                    with concurrent.futures.ThreadPoolExecutor(1) as writer:
                        sent = writer.submit(a.sendall, frame + bytes(length))
                        stream, data = DeviceWire(b, video=True).receive()
                        sent.result(timeout=5)
                    self.assertEqual((stream, len(data)), (7, length))
                else:
                    a.sendall(frame)
                    with self.assertRaises(ValueError):
                        DeviceWire(b, video=True).receive()


if __name__ == '__main__':
    unittest.main()
