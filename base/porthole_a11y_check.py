#!/usr/bin/env python3
# platform: host-agnostic -- pure; runs in the app's container (docker exec) and on any host in CI
"""porthole_a11y_check: how well VoiceOver can use a Porthole app, reported without any names or text.

A snapshot is a tree of string-free nodes (the service's `snapshot` op, the viewer's own tree, and
what the Mac's accessibility API says from outside all produce them):
    {"ref": str|None, "path": "0/3/1", "role": str, "subrole": str|None, "named": bool,
     "states": [str], "actions": [str], "frame": [x, y, w, h]|None, "attrs": [str],
     "text": {"length": int, "selection": [loc, len]|None, "lines": int|None}|None, "children": [node]}
`path` is child indices from the window ("" for the window); `ref` is the service's opaque ref. Every
string in a node comes from porthole_a11y_vocabulary.json (AX and AT-SPI names), so a toolkit that
puts a label where a name-free field is expected is refused (assert_string_free), and nothing a
report prints can be user content.

Usage:  python3 porthole_a11y_check.py [--json] [--from-reader] < snapshot.json
        python3 porthole_a11y_check.py --protocol
        python3 porthole_a11y_check.py --scramble < records.json
stdin is {"meta", "linux", "outside", "inside", "walk", "cost"}; exits 1 with any finding, 0 with
none, 2 on bad input. With --from-reader, stdin is what `porthole check-a11y` assembles from the
Mac's reader, {"meta", "dump": {"windows": [{"linux", "outside", "inside", ...}]}, "log": {"log",
"stats"}}: each window is checked (one with no linux side is only counted) and its findings carry
its index as `window`. With `--walk` it also holds "walk" (the reader's VoiceOver walk, {"steps",
"restored"}) and "cost" ({"before": the log as read just before the walk}). The findings it adds:
  no-new-phrase          a step (a move, press, Tab or menu) after which VoiceOver had no new phrase:
                         its last phrase was what the look before saw, or empty. It said nothing, or
                         exactly what it said before (two blank lines, each "new line"); the walk
                         can't tell which, and the finding claims no more than that.
  no-new-echo            the same for a keystroke: no new echo of what was typed.
  walk-measured-nothing  VoiceOver didn't start, stopped answering (a look past its time twice,
                         another AppleScript failing other than by its time, or VoiceOver gone), or
                         the walk took no step.
What the walk cost (cost_figures, slow steps among it: an AppleScript that ran past its 20 s and was
waited for) is information. A meta "settled": false (the window was still changing when the
check stopped waiting for it) is said in the report.

With --scramble, stdin is the reader's `record` output, {"windows": [{"records": [service records],
"window": {"size": [w, h]}}]}, and stdout is a fixture per line (tests/fixtures/a11y/README.md), one for
each window with records, scrambled with a fresh random seed (scramble): what is committed holds no
trace of any name, text or value.
"""

import json
import math
import os
import random
import re
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))


def _load(name):
    with open(os.path.join(_HERE, name), encoding='utf-8') as f:
        return json.load(f)


VOCAB = _load('porthole_a11y_vocabulary.json')
AX_NAMES = frozenset(VOCAB['ax_roles'] + VOCAB['ax_subroles'] + VOCAB['ax_attributes'] + VOCAB['ax_actions'])
ROLES = frozenset(VOCAB['atspi_roles'] + VOCAB['ax_roles'])
SUBROLES = frozenset(VOCAB['ax_subroles'])
STATES = frozenset(VOCAB['atspi_states'])
ACTIONS = frozenset(VOCAB['ax_actions'] + VOCAB['atspi_actions'] + [''])   # '' is what blank-action-name finds
ATTRS = frozenset(VOCAB['ax_attributes'])
# What a question log entry may say: the question (an attribute or action name, else "other"), and
# its parameter's kind and its answer's type (PortholeAccessibilityCheck in the viewer).
QUESTIONS = frozenset(VOCAB['ax_attributes'] + VOCAB['ax_actions'] + ['other'])
LOG_WORDS = frozenset(VOCAB['log_words'])
WORDS = frozenset(w for v in VOCAB.values() for w in v)

# The stamp `porthole check-a11y` compares before it dumps or walks anything: bin/porthole carries the
# number it speaks (CHECK_PROTOCOL there) and the app's image carries this one, printed by --protocol.
# Bump both whenever what the reader sends in (--from-reader's input) or what this module prints
# changes shape, so an image that predates the change is told to rebuild, not walked for minutes.
# 2: each walk step says whether VoiceOver had a new phrase (new_phrase) and whether it was slow.
# 3: a walk may end lost-the-front (the act walk couldn't keep the app in front to type into it).
CHECK_PROTOCOL = 3

CHECK_NAMES = ('no-press', 'unnamed-control', 'empty-table', 'dimmed-container', 'value-length-mismatch',
               'nested-text-field', 'blank-action-name', 'unmatched-linux', 'unmatched-mac',
               'inside-outside', 'no-new-phrase', 'no-new-echo', 'walk-measured-nothing')
DETAIL_KEYS = ('side', 'role', 'linux_rows', 'mac_rows', 'length', 'parts', 'attr', 'only', 'window', 'step',
               'reason')
FORMAT_WORDS = ('porthole', 'check-a11y', 'findings', 'no')

NODE_KEYS = frozenset(('ref', 'path', 'role', 'subrole', 'named', 'states', 'actions', 'frame', 'attrs',
                       'text', 'children'))
TEXT_KEYS = frozenset(('length', 'selection', 'lines'))
# new_phrase: VoiceOver said something since the look before (the same again included);
# phrase_length is that new phrase's length, 0 with none, and empty says it is 0. slow: an
# AppleScript of the step ran past its timeout and was waited for.
STEP_KEYS = frozenset(('n', 'phrase_length', 'empty', 'new_phrase', 'slow', 'ref', 'questions', 'cpu_ms'))
OPTIONAL_STEP_KEYS = frozenset(('kind',))
STEP_KINDS = frozenset(VOCAB['step_kinds'])
# Why a walk measured nothing (walk-measured-nothing): the reader's own "ended" (VoiceOver didn't
# start, or stopped answering; or, acting, the app couldn't be kept in front), else no-steps.
WALK_ENDINGS = frozenset(VOCAB['walk_endings'])
READER_WALK_ENDINGS = WALK_ENDINGS - {'no-steps'}
QUESTION_KEYS = frozenset(('t', 'ref', 'q', 'param', 'answer', 'length', 'empty'))
# The service's refs: a unique bus name + a D-Bus object path. The path's elements may name the app
# (GTK4: /org/gnome/TextEditor/a11y/<hex id>); that identifies the app, it is not user content.
REF = re.compile(r':[0-9]+\.[0-9]+(/[A-Za-z0-9_]+)+\Z')
PATH = re.compile(r'^([0-9]+(/[0-9]+)*)?$')
KEY = re.compile(r'^[a-z][a-z0-9_]*$')

# What a user acts on, by AT-SPI role and AX role.
LINUX_CONTROLS = frozenset(('push button', 'button', 'check box', 'radio button', 'toggle button',
                            'combo box', 'link', 'menu item', 'check menu item', 'radio menu item',
                            'slider', 'spin button', 'page tab', 'entry', 'password text'))
MAC_CONTROLS = frozenset(('AXButton', 'AXCheckBox', 'AXRadioButton', 'AXPopUpButton', 'AXMenuButton',
                          'AXComboBox', 'AXLink', 'AXMenuItem', 'AXMenuBarItem', 'AXSlider',
                          'AXIncrementor', 'AXTextField', 'AXTextArea', 'AXDisclosureTriangle'))
LINUX_LISTS = frozenset(('list', 'list box', 'table', 'tree', 'tree table'))
LINUX_ROWS = frozenset(('list item', 'table row', 'tree item'))
MAC_LISTS = frozenset(('AXList', 'AXTable', 'AXOutline'))
LINUX_FIELDS = frozenset(('entry', 'text', 'password text'))
MAC_FIELDS = frozenset(('AXTextField', 'AXTextArea'))
# porthole_a11y.ROLE_MAP's roles that aren't AXGroup: the rest the viewer shows as groups.
LINUX_NON_GROUPS = frozenset((
    'entry', 'password text', 'text', 'push button', 'button', 'check box', 'radio button', 'combo box',
    'link', 'label', 'static', 'image', 'list', 'list box', 'table', 'table row', 'tree', 'tree table',
    'tree item', 'table cell', 'page tab', 'page tab list', 'slider', 'scroll pane', 'menu bar', 'menu',
    'popup menu', 'menu item', 'check menu item', 'radio menu item'))
# Groups the viewer keeps for their AT-SPI role alone; a landmark too, which is what it is.
LINUX_KEPT_GROUPS = frozenset(('table', 'list', 'list box', 'list item', 'tree', 'tree table', 'tree item',
                               'table cell', 'landmark'))
PRESS_ACTIONS = frozenset(('click', 'press', 'activate', 'jump', 'toggle', 'open', 'expand', 'collapse',
                           'check', 'uncheck', 'select'))   # as porthole_a11y.PRESS_ACTIONS


def _number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def _strings(v, allowed):
    return isinstance(v, list) and all(isinstance(s, str) and s in allowed for s in v)


def _node_ok(n):
    if not isinstance(n, dict) or set(n) != NODE_KEYS:
        return False
    text = n['text']
    return ((n['ref'] is None or (isinstance(n['ref'], str) and REF.match(n['ref'])))
            and isinstance(n['path'], str) and PATH.match(n['path']) is not None
            and isinstance(n['role'], str) and n['role'] in ROLES
            and (n['subrole'] is None or (isinstance(n['subrole'], str) and n['subrole'] in SUBROLES))
            and isinstance(n['named'], bool)
            and _strings(n['states'], STATES) and _strings(n['actions'], ACTIONS)
            and _strings(n['attrs'], ATTRS)
            and (n['frame'] is None or (isinstance(n['frame'], list) and len(n['frame']) == 4
                                        and all(_number(x) for x in n['frame'])))
            and (text is None or (isinstance(text, dict) and set(text) == TEXT_KEYS
                                  and _int(text['length'])
                                  and (text['lines'] is None or _int(text['lines']))
                                  and (text['selection'] is None
                                       or (isinstance(text['selection'], list) and len(text['selection']) == 2
                                           and all(_int(x) for x in text['selection'])))))
            and isinstance(n['children'], list))


def assert_string_free(node):
    """Raise ValueError(path) at the first node holding anything outside the schema's vocabulary.
    The path is built from child indices, never from the node's own strings."""
    stack = [(node, [])]
    while stack:
        n, at = stack.pop()
        if not _node_ok(n):
            raise ValueError('/'.join(at))
        stack.extend((c, at + [str(i)]) for i, c in reversed(list(enumerate(n['children']))))


def _ref_ok(r):
    return r is None or (isinstance(r, str) and REF.match(r) is not None)


def _question_ok(e):
    return (isinstance(e, dict) and set(e) == QUESTION_KEYS and _int(e['t']) and _ref_ok(e['ref'])
            and isinstance(e['q'], str) and e['q'] in QUESTIONS
            and (e['param'] is None or (isinstance(e['param'], str) and e['param'] in LOG_WORDS))
            and isinstance(e['answer'], str) and e['answer'] in LOG_WORDS
            and (e['length'] is None or _int(e['length'])) and isinstance(e['empty'], bool))


def _step_ok(s):
    if not isinstance(s, dict):
        return False
    keys = set(s)
    if not (STEP_KEYS <= keys <= (STEP_KEYS | OPTIONAL_STEP_KEYS)):
        return False
    if 'kind' in s and not (isinstance(s['kind'], str) and s['kind'] in STEP_KINDS):
        return False
    return (all(_int(s[k]) and s[k] >= 0 for k in ('n', 'phrase_length', 'cpu_ms'))
            and all(isinstance(s[k], bool) for k in ('empty', 'new_phrase', 'slow'))
            and s['empty'] == (s['phrase_length'] == 0) and (s['new_phrase'] or s['phrase_length'] == 0)
            and _ref_ok(s['ref'])
            and isinstance(s['questions'], list) and all(_question_ok(e) for e in s['questions']))


def assert_walk_string_free(walk):
    """Raise ValueError('walk') unless the reader's walk ({"steps", "restored"}, and "ended" when
    VoiceOver cut it short) holds only counts, refs, and question log words: VoiceOver's phrases are
    only ever their lengths."""
    if not (isinstance(walk, dict) and {'steps', 'restored'} <= set(walk) <= {'steps', 'restored', 'ended'}
            and isinstance(walk['restored'], bool) and isinstance(walk['steps'], list)
            and ('ended' not in walk or (isinstance(walk['ended'], str) and walk['ended'] in READER_WALK_ENDINGS))
            and all(_step_ok(s) for s in walk['steps'])):
        raise ValueError('walk')


def _step_findings(check_name, walk, windows, wanted, passed=()):
    """Collect walk step findings matching `wanted` across `windows` ([(index or None, linux, mac)]),
    skipping elements whose role is in `passed`."""
    assert_walk_string_free(walk)
    indexed = [(index, _index(mac) if mac is not None else {}, _index(linux) if linux is not None else {})
               for index, linux, mac in windows]
    found = []
    for s in walk['steps']:
        if not wanted(s):
            continue
        at = None
        for index, macs, linuxes in indexed:
            m, n = macs.get(s['ref']), linuxes.get(s['ref'])
            if m is not None or n is not None:
                at = (index, m, n)
                break
        if at is None:
            found.append({'check': check_name, 'path': '', 'detail': {'step': s['n']}})
            continue
        index, m, n = at
        if (m is not None and m['role'] in passed) or (n is not None and n['role'] in passed):
            continue
        f = _finding(check_name, m if m is not None else n, step=s['n'], role=(m or n)['role'])
        if index is not None:
            f['detail']['window'] = index
        found.append(f)
    return found


def no_new_phrase_steps(walk, windows, known):
    """no-new-phrase findings: each non-keystroke step after which VoiceOver had no new phrase (empty:
    none, or an empty one), at the element its cursor was on as the first of `windows` ([(index or
    None, linux, mac)]) holding its ref has it, unless its role there is a pass-over one; one on
    nothing they hold is reported at no path."""
    return _step_findings('no-new-phrase', walk, windows,
                          lambda s: s['empty'] and s.get('kind') != 'keystroke',
                          passed=set(known.get('pass_over_roles', ())))


def no_new_echo_steps(walk, windows):
    """no-new-echo findings: each keystroke step after which VoiceOver had no new phrase (no echo)."""
    return _step_findings('no-new-echo', walk, windows,
                          lambda s: s['empty'] and s.get('kind') == 'keystroke')


def walk_measured_nothing(walk):
    """A walk-measured-nothing finding, with its reason, when VoiceOver didn't start or stopped
    answering (the reader's "ended"), or the walk took no step; else none. A walk that measured
    nothing is never reported as no findings."""
    assert_walk_string_free(walk)
    reason = walk.get('ended') or (None if walk['steps'] else 'no-steps')
    return [{'check': 'walk-measured-nothing', 'path': '', 'detail': {'reason': reason}}] if reason else []


def walk_figures(walk):
    """The walk, told as counts: steps, silent ones (no new phrase, or an empty one), and whether
    VoiceOver was put back."""
    assert_walk_string_free(walk)
    return {'steps': len(walk['steps']), 'silent': sum(1 for s in walk['steps'] if s['empty']),
            'restored': walk['restored']}


def cost_figures(walk, before, after):
    """What the walk cost the viewer: VoiceOver's questions (from the question log), the service's
    questions and requests (the viewer's stats before and after), and the viewer's CPU, in all and per
    step, as whole numbers. slowest_request_ms is the slowest since the viewer started."""
    assert_walk_string_free(walk)
    steps = walk['steps']
    n = len(steps)

    def delta(key):
        a, b = (after or {}).get(key, 0), (before or {}).get(key, 0)
        return max(0, a - b) if _number(a) and _number(b) else 0

    def per(total):
        return int(round(total / n)) if n else 0

    asked = [len(s['questions']) for s in steps]
    cpu = [s['cpu_ms'] for s in steps]
    requests = delta('requests')
    worst = (after or {}).get('worst_request_ms', 0)
    return {'steps': n, 'questions': sum(asked), 'questions_per_step': per(sum(asked)),
            'most_questions_in_a_step': max(asked or [0]), 'service_questions': delta('count'),
            'requests': requests, 'requests_per_step': per(requests), 'cpu_ms': sum(cpu),
            'cpu_ms_per_step': per(sum(cpu)), 'most_cpu_ms_in_a_step': max(cpu or [0]),
            'slowest_request_ms': int(round(worst)) if _number(worst) else 0, 'stalls': delta('stalls'),
            'slow_steps': sum(1 for s in steps if s['slow'])}


def _walk(node):
    """Every node, depth first in document order, without recursion (a tree may be any depth)."""
    stack = [node]
    while stack:
        n = stack.pop()
        yield n
        stack.extend(reversed(n['children']))


def _index(root):
    """Nodes by ref (the first one wins), skipping nodes with none."""
    found = {}
    for n in _walk(root):
        if n['ref'] is not None:
            found.setdefault(n['ref'], n)
    return found


def _carries_something(n, in_editable):
    """Whether a Linux node holds anything a reader could use, so that having no Mac element loses
    it. Mirrors the viewer's isPointless (PortholeAccessibilityElement.m), which shows a node that
    holds nothing as its children, in its place: anything inside an editable region that doesn't
    take focus (its text is the region's); a group with no name, focus, press or text that isn't a
    list's, table's or outline's part or a landmark; and a table row that only groups rows."""
    focus = 'focusable' in n['states'] or 'focused' in n['states']
    if in_editable and not focus:
        return False
    if n['role'] == 'table row':
        return not n['children'] or not all(c['role'] == 'table row' for c in n['children'])
    if n['role'] in LINUX_NON_GROUPS or n['role'] in LINUX_KEPT_GROUPS:
        return True
    return (n['named'] or focus or bool(PRESS_ACTIONS.intersection(n['actions']))
            or n['text'] is not None)


def _walk_editable(root):
    """(node, whether a node holding it is editable), every node, as _walk."""
    stack = [(root, False)]
    while stack:
        n, inside = stack.pop()
        yield n, inside
        below = inside or 'editable' in n['states']
        stack.extend((c, below) for c in reversed(n['children']))


def _finding(check, node, **detail):
    return {'check': check, 'path': node['path'], 'detail': detail}


def _side_checks(root, side, controls, fields, lists_rows=None):
    """The checks one tree answers alone. side is 'linux' or 'mac'."""
    out = {name: [] for name in ('unnamed-control', 'dimmed-container', 'value-length-mismatch',
                                 'nested-text-field', 'blank-action-name')}
    for n in _walk(root):
        role = n['role']
        if role in controls and not n['named']:
            out['unnamed-control'].append(_finding('unnamed-control', n, side=side, role=role))
        # What VoiceOver says, not the app's raw state: the viewer never dims a container.
        if (side == 'mac' and role not in controls and n['states'] and 'enabled' not in n['states']):
            out['dimmed-container'].append(_finding('dimmed-container', n, side=side, role=role))
        if '' in n['actions']:
            out['blank-action-name'].append(_finding('blank-action-name', n, side=side, role=role))
        if n['text'] is not None and ('editable' in n['states'] or role in fields):
            parts = [c['text']['length'] for c in n['children'] if c['text'] is not None]
            if parts and sum(parts) != n['text']['length']:
                out['value-length-mismatch'].append(_finding(
                    'value-length-mismatch', n, side=side, length=n['text']['length'], parts=sum(parts)))
        if role in fields:
            stack = list(n['children'])
            while stack:
                d = stack.pop(0)
                if d['role'] in fields:
                    out['nested-text-field'].append(_finding('nested-text-field', d, side=side,
                                                             role=d['role']))
                else:
                    stack.extend(d['children'])
    return out


def _known_pairs(known):
    return {(k['attr'], k.get('role')) for k in known.get('inside_outside', ())}


def run_checks(linux, outside, inside, known, walk=None):
    """The findings, grouped by check in CHECK_NAMES order, each group in tree order. The Mac view is
    outside when there is one, else inside; checks that need the outside itself are skipped without it.
    With the reader's walk, no-new-phrase, no-new-echo and walk-measured-nothing too, in step order."""
    for tree in (linux, outside, inside):
        if tree is not None:
            assert_string_free(tree)
    mac = outside if outside is not None else inside
    by_check = {name: [] for name in CHECK_NAMES}
    passed = set(known.get('pass_over_roles', ()))

    for side, root, controls, fields in (('linux', linux, LINUX_CONTROLS, LINUX_FIELDS),
                                         ('mac', mac, MAC_CONTROLS, MAC_FIELDS)):
        if root is None:
            continue
        for name, found in _side_checks(root, side, controls, fields).items():
            by_check[name].extend(found)

    if mac is not None:
        theirs, ours = _index(mac), _index(linux)
        for n, in_editable in _walk_editable(linux):
            m = theirs.get(n['ref']) if n['ref'] is not None else None
            if m is None:
                if n['ref'] is not None and n['role'] not in passed and _carries_something(n, in_editable):
                    by_check['unmatched-linux'].append(_finding('unmatched-linux', n, role=n['role']))
                continue
            if PRESS_ACTIONS.intersection(n['actions']) and 'AXPress' not in m['actions']:
                by_check['no-press'].append(_finding('no-press', n, role=n['role']))
            if n['role'] in LINUX_LISTS:
                rows = sum(1 for c in n['children'] if c['role'] in LINUX_ROWS)
                mac_rows = sum(1 for c in m['children'] if c['role'] == 'AXRow')
                if rows and not mac_rows:
                    by_check['empty-table'].append(_finding('empty-table', n, linux_rows=rows,
                                                            mac_rows=mac_rows))
        if outside is not None:
            for m in _walk(outside):
                if m['ref'] is not None and m['ref'] not in ours and m['role'] not in passed:
                    by_check['unmatched-mac'].append(_finding('unmatched-mac', m, role=m['role']))

    if outside is not None and inside is not None:
        skip, outers = _known_pairs(known), _index(outside)
        for i in _walk(inside):
            o = outers.get(i['ref']) if i['ref'] is not None else None
            if o is None:
                continue
            for attr, only in sorted([(a, 'inside') for a in set(i['attrs']) - set(o['attrs'])]
                                     + [(a, 'outside') for a in set(o['attrs']) - set(i['attrs'])]):
                if (attr, None) in skip or (attr, i['role']) in skip:
                    continue
                by_check['inside-outside'].append(_finding('inside-outside', i, attr=attr,
                                                           role=i['role'], only=only))
    if walk is not None:
        by_check['no-new-phrase'] = no_new_phrase_steps(walk, [(None, linux, mac)], known)
        by_check['no-new-echo'] = no_new_echo_steps(walk, [(None, linux, mac)])
        by_check['walk-measured-nothing'] = walk_measured_nothing(walk)
    return [f for name in CHECK_NAMES for f in by_check[name]]


def _plain(value):
    """A meta/extra value: an int, a bool, a vocabulary word, or a dict of those under plain keys."""
    if isinstance(value, dict):
        for k, v in value.items():
            if not (isinstance(k, str) and KEY.match(k)):
                raise ValueError('key')
            _plain(v)
    elif isinstance(value, bool) or _int(value):
        pass
    elif not (isinstance(value, str) and value in WORDS):
        raise ValueError('value')


def _lines(prefix, d, out):
    for k in sorted(d):
        if isinstance(d[k], dict):
            out.append('%s%s:' % (prefix, k))
            _lines(prefix + '  ', d[k], out)
        else:
            out.append('%s%s: %s' % (prefix, k, str(d[k]).lower() if isinstance(d[k], bool) else d[k]))


def _finding_ok(f):
    return (isinstance(f, dict) and set(f) == {'check', 'path', 'detail'}
            and isinstance(f['check'], str) and f['check'] in CHECK_NAMES
            and isinstance(f['path'], str) and PATH.match(f['path']) is not None
            and isinstance(f['detail'], dict) and all(k in DETAIL_KEYS for k in f['detail']))


def format_report(meta, findings, extra):
    """The report as text. meta, extra and each finding hold counts and vocabulary words only, else
    ValueError."""
    _plain(meta)
    _plain(extra)
    for f in findings:
        if not _finding_ok(f):
            raise ValueError('finding')
        _plain(f['detail'])
    out = ['porthole check-a11y']
    _lines('  ', meta, out)
    _lines('  ', extra, out)
    if meta.get('settled') is False:
        out.append("the window hadn't settled")
    out.append('findings: %d' % len(findings) if findings else 'no findings')
    for f in findings:
        out.append('%s %s %s' % (f['check'], f['path'] or '-', ' '.join(
            '%s=%s' % (k, f['detail'][k]) for k in sorted(f['detail']))))
    return '\n'.join(out) + '\n'


def _from_reader(snap):
    """(meta, findings, extra) from the shape bin/porthole assembles around the reader's output."""
    windows = snap['dump']['windows']
    if not isinstance(windows, list) or not all(isinstance(w, dict) for w in windows):
        raise ValueError('shape')
    known, findings, without = _load('porthole_a11y_known.json'), [], 0
    for i, w in enumerate(windows):
        if w.get('linux') is None:
            without += 1
            continue
        if not isinstance(w['linux'], dict):
            raise ValueError('shape')
        for f in run_checks(w['linux'], w.get('outside'), w.get('inside'), known):
            f['detail']['window'] = i
            findings.append(f)
    logged = snap.get('log') or {}
    counts = dict(logged.get('stats') or {})
    counts['entries'] = len(logged.get('log') or ())
    extra = {'windows': len(windows), 'without_linux': without, 'log': counts}
    walk = snap.get('walk')
    if walk is not None:
        macs = [(i, w['linux'], w.get('outside') if w.get('outside') is not None else w.get('inside'))
                for i, w in enumerate(windows)]
        for tree in (t for _, linux, mac in macs for t in (linux, mac) if t is not None):
            assert_string_free(tree)
        findings.extend(no_new_phrase_steps(walk, macs, known))
        findings.extend(no_new_echo_steps(walk, macs))
        findings.extend(walk_measured_nothing(walk))
        before = ((snap.get('cost') or {}).get('before') or {}).get('stats') or {}
        extra['walk'] = walk_figures(walk)
        extra['cost'] = cost_figures(walk, before, logged.get('stats') or {})
    return snap.get('meta') or {}, findings, extra


# --- fixtures: a window's records as the viewer holds them, scrambled -----------------------------------

KEEP_CHARS = frozenset(('\n', '￼', '@'))   # a line break, a block, a mention's mark
EMOJI_MARK = '\U0001F600'   # what every emoji (and an emoji image's name) becomes
EMOJI_RANGES = ((0x1F000, 0x1FAFF), (0x2300, 0x23FF), (0x2600, 0x27BF), (0x2B00, 0x2BFF), (0xA9, 0xA9),
                (0xAE, 0xAE))
EMOJI_TRAILERS = frozenset(['️'] + [chr(c) for c in range(0x1F3FB, 0x1F400)])   # presentation, skin tone
ZWJ = '‍'
PLACEHOLDER = 'x'
MAX_RUN = 4   # siblings of one role in a row that a fixture keeps
SCRAMBLED_KEYS = ('label', 'description', 'value', 'placeholder')
FIXTURE_REF = ':1.1/node/%d'


def _is_emoji(c):
    return any(lo <= ord(c) <= hi for lo, hi in EMOJI_RANGES)


def _scrambled(s, rng, cuts=()):
    """(the text scrambled, where each of its offsets 0..len(s) falls in that). Its whole length is
    drawn once, between 1 and twice its own, and shared out at random among its stretches of plain
    text (between kept characters and the offsets in `cuts`: where a part starts or ends, a caret or a
    selection's end), each getting at least 1: no string keeps its length, no stretch its share, and an
    offset that matters keeps no place in its line. A line break, an object character and a mention's
    mark stay themselves, and an emoji (with what joins or modifies it, short of a cut) becomes the one
    emoji mark."""
    tokens, i = [], 0   # tokens: (start, end, the kept character or None for a stretch)
    while i < len(s):
        c = s[i]
        if c in KEEP_CHARS or _is_emoji(c):
            j = i + 1
            if c not in KEEP_CHARS:   # an emoji: its modifiers and joined emoji fold into it
                while j < len(s) and j not in cuts and (
                        s[j] in EMOJI_TRAILERS
                        or (s[j] == ZWJ and j + 1 < len(s) and j + 1 not in cuts and _is_emoji(s[j + 1]))):
                    j += 2 if s[j] == ZWJ else 1
            tokens.append((i, j, c if c in KEEP_CHARS else EMOJI_MARK))
            i = j
            continue
        j = i
        while j < len(s) and s[j] not in KEEP_CHARS and not _is_emoji(s[j]) and (j == i or j not in cuts):
            j += 1
        tokens.append((i, j, None))
        i = j
    stretches = sum(1 for t in tokens if t[2] is None)
    kept = len(tokens) - stretches
    budget = max(stretches, rng.randint(1, 2 * len(s)) - kept) if s else 0
    # Each stretch 1, the rest shared out where random cut points fall.
    points = sorted(rng.randint(0, budget - stretches) for _ in range(stretches - 1)) if stretches else []
    shares = [b - a + 1 for a, b in zip([0] + points, points + [budget - stretches])]
    out, offs = [], []
    for start, end, ch in tokens:
        at = len(out)
        if ch is not None:
            out.append(ch)
            offs.extend([at] + [at + 1] * (end - start - 1))
        else:
            m, k = shares.pop(0), end - start
            out.extend(PLACEHOLDER * m)
            offs.extend(at + (t * m) // k for t in range(k))
    offs.append(len(out))
    return ''.join(out), offs


def _trimmed(records):
    """The records reachable from the first along children that have records, no run of more than
    MAX_RUN siblings of one role in a row among them, but within a flat region, whose text holds every
    part; each record's kept children, and how many were cut."""
    by_ref = {}
    for r in records:
        by_ref.setdefault(r['ref'], r)
    kids, cut, kept = {}, {}, {records[0]['ref']}
    stack = [(records[0]['ref'], bool(records[0].get('flat')))]
    while stack:
        at, flat = stack.pop()
        listed, run, last, cut[at] = [], 0, object(), 0
        for c in by_ref[at].get('children') or ():
            if c not in by_ref or c in kept:
                continue
            role = (by_ref[c].get('atspi_role'), by_ref[c].get('role'))
            run = run + 1 if role == last else 1
            last = role
            if run > MAX_RUN and not flat:
                cut[at] += 1
                continue
            listed.append(c)
            kept.add(c)
            stack.append((c, flat or bool(by_ref[c].get('flat'))))
        kids[at] = listed
    out, seen = [], set()
    for r in records:
        if r['ref'] in kept and r['ref'] not in seen:
            seen.add(r['ref'])
            out.append((r, kids[r['ref']], cut[r['ref']]))
    return out


def _flat_parts(kept, by_ref):
    """For each flat region's text, where its parts' texts lie in it: part ref -> (region ref, start),
    found in document order, each part within the one holding it."""
    kids = {r['ref']: k for r, k, _ in kept}
    found = {}

    def place(ref, text, region, lo, hi):
        for c in kids.get(ref, ()):
            value = by_ref[c].get('value')
            at = text.find(value, lo, hi) if isinstance(value, str) and value else -1
            if at < 0:
                place(c, text, region, lo, hi)
                continue
            found[c] = (region, at)
            place(c, text, region, at, at + len(value))
            lo = at + len(value)

    for r, _, _ in kept:
        if r.get('flat') and isinstance(r.get('value'), str) and r['ref'] not in found:
            place(r['ref'], r['value'], r['ref'], 0, len(r['value']))
    return found


WINDOW = (800, 600)   # every fixture's window: its real size is no part of it


def _split(start, size, weights):
    """(start, size) of each part of a span shared out by weight, in order: the first starts where
    the span does, each next exactly where the one before ends (as a double's own sum has it), and
    the last ends where the span does or, where no double's sum lands there, one step short: nothing
    is rounded, nothing left between, and no part reaches outside the span."""
    end, total, parts, at, done = start + size, sum(weights), [], start, 0.0
    for i, weight in enumerate(weights):
        done += weight
        to = end if i == len(weights) - 1 else start + size * (done / total)
        length = to - at
        while at + length < to:   # a double's sum may land a step off: walk the length to it,
            length = math.nextafter(length, math.inf)
        while at + length > to:   # and never past it, which would be outside the span
            length = math.nextafter(length, 0.0)
        parts.append((at, length))
        at += length
    return parts


def _made_up_frames(kept, rng):
    """ref -> a frame made up for each record, none of its real geometry kept: the window WINDOW at
    the origin; an only child its parent's frame exactly; siblings their parent's frame shared out
    among them in their order (down at even depths, along at odd ones) at random weights, with no gap
    and nothing rounded, each right across it the other way. So depth alone never shrinks a frame,
    only branching does. A record without a frame has none; its children share out what was its."""
    by_ref = {r['ref']: (r, kids) for r, kids, _ in kept}
    frames = {}
    stack = [(kept[0][0]['ref'], [0, 0, WINDOW[0], WINDOW[1]], 0)]
    while stack:
        ref, frame, depth = stack.pop()
        r, kids = by_ref[ref]
        framed = isinstance(r.get('extents'), list) and len(r['extents']) == 4
        if framed:
            frames[ref] = frame
            depth += 1
        if len(kids) == 1:
            stack.append((kids[0], list(frame), depth))
        elif kids:
            axis = depth % 2   # 1 (y, down) for the children of the window, then 0 (x, along), and so on
            parts = _split(frame[axis], frame[axis + 2], [rng.uniform(1, 3) for _ in kids])
            for kid, (at, length) in zip(kids, parts):
                box = list(frame)
                box[axis], box[axis + 2] = at, length
                stack.append((kid, box, depth))
    return frames


def _offsets(r, at=0):
    """The offsets in a record's text that must fall between stretches: its caret and selection's ends,
    `at` on (where the record's text starts in its region's)."""
    out = set()
    if _int(r.get('caret')) and r['caret'] >= 0:
        out.add(at + r['caret'])
    sel = r.get('selection')
    if isinstance(sel, list) and len(sel) == 2 and all(_int(x) for x in sel):
        out.update(at + max(0, x) for x in sel)
    return out


def _word(word, words):
    return word if word is None or word in words else 'other'


def scramble(records, seed):
    """A window's records (the service's, as the viewer holds them, the window's first) fit to commit.
    Every string of text (label, description, value, placeholder, and anything unknown) is scrambled
    on its own (_scrambled), but a flat region's parts, whose texts are cut from the region's scrambled
    text where they lay in it; lengths, carets and selections follow the text, and a password's length
    is random up to twice its own. Refs are renumbered; a role, subrole, AT-SPI role, state or action
    name outside the vocabulary is "other". Children without a record are left out, and runs of more
    than MAX_RUN siblings of one role cut to MAX_RUN, but within a flat region. The input is unchanged."""
    if not records:
        return []
    rng = random.Random(seed)
    kept = _trimmed(records)
    by_ref = {r['ref']: r for r, _, _ in kept}
    refs = {r['ref']: FIXTURE_REF % i for i, (r, _, _) in enumerate(kept)}
    parts = _flat_parts(kept, by_ref)
    frames = _made_up_frames(kept, rng)
    # Each flat region's text first, broken wherever a part of it starts or ends or has a caret or a
    # selection's end: each stretch between is drawn alone, and each part with text keeps some.
    region_text = {}   # region ref -> (scrambled text, offsets)
    for r, _, _ in kept:
        if r.get('flat') and isinstance(r.get('value'), str) and r['ref'] not in parts:
            cuts = _offsets(r)
            for part, (region, at) in parts.items():
                if region == r['ref']:
                    cuts.update((at, at + len(by_ref[part]['value'])))
                    cuts.update(_offsets(by_ref[part], at))
            region_text[r['ref']] = _scrambled(r['value'], rng, cuts)

    def text(v):
        return _scrambled(v, rng)[0] if isinstance(v, str) else v

    def anything(v):
        if isinstance(v, list):
            return [anything(x) for x in v]
        if isinstance(v, dict):
            return {k: anything(x) for k, x in v.items()}
        return text(v)

    out = []
    for r, kids, cut in kept:
        n = {k: anything(v) for k, v in r.items()
             if k not in SCRAMBLED_KEYS + ('ref', 'parent', 'children', 'label_for', 'role', 'subrole',
                                           'atspi_role', 'states', 'actions', 'length', 'caret', 'selection')}
        for k in ('length', 'caret', 'selection'):
            if k in r:
                n[k] = r[k]
        for k, words in (('role', VOCAB['ax_roles']), ('subrole', VOCAB['ax_subroles']),
                         ('atspi_role', VOCAB['atspi_roles'])):
            if k in r:
                n[k] = _word(r[k], words)
        if 'states' in r:
            n['states'] = [_word(x, STATES) for x in r['states'] or ()]
        for k in ('label', 'description', 'placeholder'):
            if k in r:
                n[k] = text(r[k])
        if 'actions' in r:
            n['actions'] = [a if isinstance(a, str) and (a == '' or a.lower() in ACTIONS) else 'other'
                            for a in r['actions'] or ()]
        value = r.get('value')
        if isinstance(value, str):
            if r['ref'] in parts:
                region, at = parts[r['ref']]
                whole, offs = region_text[region]
                base = offs[at]
                scrambled = whole[base:offs[at + len(value)]]
                local = [offs[at + i] - base for i in range(len(value) + 1)]
            elif r['ref'] in region_text:
                scrambled, local = region_text[r['ref']]
            else:
                scrambled, local = _scrambled(value, rng, _offsets(r))
            n['value'] = scrambled
            if r.get('length') is not None:
                n['length'] = len(scrambled)
            if _int(r.get('caret')) and r['caret'] >= 0:
                n['caret'] = local[min(r['caret'], len(value))]
            if isinstance(r.get('selection'), list) and len(r['selection']) == 2 and all(_int(x) for x in r['selection']):
                n['selection'] = [local[max(0, min(x, len(value)))] for x in r['selection']]
        else:
            if 'value' in r:
                n['value'] = value
            if _int(r.get('length')) and r['length'] > 0:   # a password: no text to follow
                n['length'] = rng.randint(1, 2 * r['length'])
        if 'extents' in r:
            n['extents'] = frames.get(r['ref'], r['extents'] if r['extents'] is None else None)
        n['ref'] = refs[r['ref']]
        if 'parent' in r:
            n['parent'] = refs.get(r['parent'])
        n['children'] = [refs[c] for c in kids]
        if _int(r.get('child_count')):
            n['child_count'] = max(0, r['child_count'] - cut)
        if 'label_for' in r:
            n['label_for'] = [refs[t] for t in r['label_for'] or () if t in refs]
        out.append(n)
    return out


def _scramble_reader(snap, seed=None):
    """The fixtures, one per window with records, from the reader's `record` output."""
    windows = snap['windows']
    if not isinstance(windows, list):
        raise ValueError('shape')
    pick = random.SystemRandom()
    fixtures = []
    for w in windows:
        records, size = w['records'], w['window']['size']
        if not isinstance(records, list) or not all(isinstance(r, dict) and isinstance(r.get('ref'), str)
                                                    for r in records):
            raise ValueError('shape')
        if not (isinstance(size, list) and len(size) == 2 and all(_number(x) for x in size)):
            raise ValueError('shape')
        if records:
            fixtures.append({'records': scramble(records, pick.getrandbits(64) if seed is None else seed),
                             'window': {'size': list(WINDOW)}})
    return fixtures


def main(argv, stdin, stdout, stderr):
    args = argv[1:]
    if args == ['--protocol']:
        stdout.write('%d\n' % CHECK_PROTOCOL)
        return 0
    if args == ['--scramble']:
        try:
            fixtures = _scramble_reader(json.load(stdin))
        except (ValueError, TypeError, AttributeError, KeyError):
            stderr.write('bad records\n')
            return 2
        for f in fixtures:
            stdout.write(json.dumps(f, ensure_ascii=False, sort_keys=True) + '\n')
        return 0
    if any(a not in ('--json', '--from-reader') for a in args):
        stderr.write('usage: porthole_a11y_check.py [--json] [--from-reader] | --scramble | --protocol\n')
        return 2
    try:
        snap = json.load(stdin)
        if not isinstance(snap, dict):
            raise ValueError('shape')
        if '--from-reader' in args:
            meta, findings, extra = _from_reader(snap)
        else:
            if not isinstance(snap.get('linux'), dict):
                raise ValueError('shape')
            meta = snap.get('meta') or {}
            extra = {k: snap[k] for k in ('walk', 'cost') if snap.get(k) is not None}
            walk = extra.get('walk') if isinstance(extra.get('walk'), dict) and 'restored' in extra['walk'] else None
            if walk is not None:   # the reader's walk itself, not a summary of one
                extra['walk'] = walk_figures(walk)
            findings = run_checks(snap['linux'], snap.get('outside'), snap.get('inside'),
                                  _load('porthole_a11y_known.json'), walk=walk)
        text = format_report(meta, findings, extra)
    except Exception as e:   # anything else (a RecursionError, say) is a bad snapshot too, never findings
        where = e.args[0] if isinstance(e, ValueError) and e.args and re.fullmatch(r'[0-9/]*', str(e.args[0])) else None
        # The class and message of a shape error name fields and types, never a value from the input;
        # of any other error, only its class is said.
        shape = isinstance(e, (ValueError, TypeError, AttributeError, KeyError))
        said = '' if where is not None or not shape else (': %s' % e if str(e) else '')
        stderr.write('bad snapshot%s: %s%s\n' % (' at path ' + (where or '(window)') if where is not None else '',
                                                 type(e).__name__, said))
        return 2
    if '--json' in args:
        stdout.write(json.dumps({'meta': meta, 'findings': findings, 'extra': extra}, sort_keys=True) + '\n')
    else:
        stdout.write(text)
    return 1 if findings else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv, sys.stdin, sys.stdout, sys.stderr))
