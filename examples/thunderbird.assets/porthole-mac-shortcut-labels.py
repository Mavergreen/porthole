#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Thunderbird image's build
"""Make Thunderbird advertise Mac keystrokes, as Mac Thunderbird does.

The preset makes Meta Gecko's accelerator (ui.key.accelKey), and the viewer sends Command as
Meta, so every shortcut is a Command shortcut. Thunderbird still labels them the Linux way:
"Ctrl+K" in the search box, "Shift+Ctrl+N" in a tooltip. Its text already has the Mac labels,
chosen by platform. This rewrites the archive's text so the Linux build picks them:

  - Gecko's own modifier names (platformKeys.properties): the Mac glyphs, unseparated.
  - Fluent PLATFORM() selections whose variants name keystrokes: the macos variant.
  - .nonmac/.mac pairs of the same string: the .mac text.
  - ShortcutUtils, which builds tooltips' shortcuts: it names the accelerator Command when
    Meta is the accelerator, as on macOS.

Only text that names keystrokes changes. A PLATFORM() selection about anything else (the
Finder, the Dock) keeps the Linux wording, since that is what the app does here.

    porthole-mac-shortcut-labels.py OMNI_JA
"""

import os
import re
import sys
import tempfile
import zipfile

PLATFORM_KEYS = 'chrome/en-US/locale/en-US/global-platform/%s/platformKeys.properties'
KEYSTROKE = re.compile('[⌘⌥⇧⌃]')   # ⌘ ⌥ ⇧ ⌃


def mac_fluent(text):
    """Select the macos variant of each PLATFORM() selection that names keystrokes."""
    out, count, pos = [], 0, 0
    for match in re.finditer(r'\{\s*PLATFORM\(\)\s*->', text):
        start = match.start()
        if start < pos:
            continue
        depth, end = 0, start
        for end in range(start, len(text)):
            depth += {'{': 1, '}': -1}.get(text[end], 0)
            if depth == 0:
                break
        block = text[start:end + 1]
        out.append(text[pos:start])
        if KEYSTROKE.search(block) and re.search(r'^\s*\[macos\]', block, re.M):
            block = block.replace('PLATFORM()', '"macos"', 1)
            count += 1
        out.append(block)
        pos = end + 1
    out.append(text[pos:])
    text = ''.join(out)

    def pair(m):
        nonlocal count
        mac = re.search(r'^(\s*)\.%smac = (.*)$' % re.escape(m.group(2)), text, re.M)
        if not mac:
            return m.group(0)
        count += 1
        return '%s.%snonmac = %s' % (m.group(1), m.group(2), mac.group(2))
    text = re.sub(r'^(\s*)\.(\w*)nonmac = (.*)$', pair, text, flags=re.M)
    return text, count


def mac_dtd(text):
    count = 0

    def pair(m):
        nonlocal count
        mac = re.search(r'<!ENTITY %s\.mac "([^"]*)">' % re.escape(m.group(1)), text)
        if not mac:
            return m.group(0)
        count += 1
        return '<!ENTITY %s.nonmac "%s">' % (m.group(1), mac.group(1))
    return re.sub(r'<!ENTITY ([\w.-]+)\.nonmac "[^"]*">', pair, text), count


SHORTCUT_UTILS = 'modules/ShortcutUtils.sys.mjs'
SHORTCUT_UTILS_EDITS = (
    # ShortcutUtils names "accel" Control on every OS but macOS, whatever ui.key.accelKey says,
    # and its object is frozen, so it is taught here.
    ('    return AppConstants.platform == "macosx";\n',
     '    return AppConstants.platform == "macosx" ||\n'
     '      Services.prefs.getIntPref("ui.key.accelKey", 0) == 224;\n'),
    ('    if (elemMod.match("accel")) {\n      if (Services.appinfo.OS == "Darwin") {\n',
     '    if (elemMod.match("accel")) {\n      if (this.metaKeyIsCommandKey()) {\n'),
)


def mac_shortcut_utils(text):
    for old, new in SHORTCUT_UTILS_EDITS:
        if text.count(old) != 1:
            raise SystemExit('porthole-mac-shortcut-labels: %s changed; review %r'
                             % (SHORTCUT_UTILS, old.strip()))
        text = text.replace(old, new)
    return text


def rewrite(entries):
    """entries: {name: bytes}. Returns the changed ones and how many labels changed."""
    changed, count = {}, 0
    mac_keys = entries.get(PLATFORM_KEYS % 'mac')
    if mac_keys is None or PLATFORM_KEYS % 'unix' not in entries:
        raise SystemExit('porthole-mac-shortcut-labels: no platformKeys.properties to rewrite')
    changed[PLATFORM_KEYS % 'unix'] = mac_keys
    count += 1
    if SHORTCUT_UTILS in entries:
        changed[SHORTCUT_UTILS] = mac_shortcut_utils(entries[SHORTCUT_UTILS].decode()).encode()
        count += 1
    for name, data in entries.items():
        if name.endswith('.ftl') and (b'PLATFORM()' in data or b'nonmac' in data):
            text, n = mac_fluent(data.decode('utf-8'))
        elif name.endswith('.dtd') and b'.nonmac' in data:
            text, n = mac_dtd(data.decode('utf-8'))
        else:
            continue
        if n:
            changed[name] = text.encode('utf-8')
            count += n
    return changed, count


def main(argv):
    if len(argv) != 1:
        print(__doc__.strip().splitlines()[-1].strip(), file=sys.stderr)
        return 2
    path = os.path.realpath(argv[0])
    with zipfile.ZipFile(path) as zin:
        infos = zin.infolist()
        entries = {i.filename: zin.read(i) for i in infos}
    changed, count = rewrite(entries)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.omni.')
    os.close(fd)
    try:
        with zipfile.ZipFile(tmp, 'w') as zout:
            for info in infos:
                zout.writestr(info, changed.get(info.filename, entries[info.filename]),
                              compress_type=info.compress_type)
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise
    print('porthole-mac-shortcut-labels: %d Mac keystroke labels in %d files'
          % (count, len(changed)))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
