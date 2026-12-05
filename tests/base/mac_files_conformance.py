#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Run only against an explicitly supplied synthetic Mac fixture and volume.
Host creates host.txt, absolute-link, relative-link, folder, denied.txt (root,
mode000). This probe never explores unrelated paths or uses a profile volume.
"""
import os
from pathlib import Path
import sys

root, volume = map(Path, sys.argv[1:])
assert root.name.startswith('porthole-mac-conformance.')
assert volume.name == 'PortholeFixture'
assert (root / 'host.txt').read_bytes() == b'host fixture\n'
assert (root / 'absolute-link').read_bytes() == b'host fixture\n'
assert (root / 'relative-link').read_bytes() == b'host fixture\n'
for base in (root / 'folder', volume):
    for part in ('one', 'two'):
        directory = base / part
        directory.mkdir(exist_ok=True)
        destination = directory / 'naïve space #1;$.pdf'
        for version in (b'first', b'second'):
            with destination.open('wb') as output:
                output.write(version)
                output.flush()
                os.fsync(output.fileno())
            assert destination.read_bytes() == version
        temporary = directory / '.atomic-save'
        temporary.write_bytes(b'atomic replacement')
        os.replace(temporary, destination)
        assert destination.read_bytes() == b'atomic replacement'
        assert not temporary.exists()
    print('PASS live writes, fsync, repeated edits, same basenames, atomic replacement')
for mode in ('rb', 'wb'):
    try:
        with (root / 'denied.txt').open(mode):
            raise AssertionError('guest identity bypassed host permission denial')
    except PermissionError:
        pass
print('PASS host permission denial, including guest uid', os.getuid())
print('PASS relative/absolute symlinks and external volume')
