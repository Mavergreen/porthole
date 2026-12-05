# platform: host-agnostic -- runs in the Linux guest or its build
"""Pack just the synthetic Electron probe, using the documented ASAR envelope."""
import json
from pathlib import Path
import struct
import sys
contents={'package.json':b'{"name":"porthole-chooser-probe","version":"1.0.0","main":"index.js"}', 'index.js':(Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).with_name('electron.js')).read_bytes()}
files={}; offset=0
for name,data in contents.items():
    files[name]={'size':len(data),'offset':str(offset)}; offset+=len(data)
header=json.dumps({'files':files},separators=(',',':')).encode()
pickle_size=(len(header)+7)&~3
archive=struct.pack('<IIII',4,pickle_size+4,pickle_size,len(header))+header+b'\0'*(pickle_size-4-len(header))+b''.join(contents.values())
Path(sys.argv[1]).write_bytes(archive)
