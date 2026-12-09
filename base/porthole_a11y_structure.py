# platform: host-agnostic -- runs in the Linux guest beside porthole_a11y.py; pure, also tested on the Mac
"""Each window's layout, saved between launches so the viewer can show it before the app answers,
and never its content.

A structure is what a window's `subtree` answered, cut down to roles, positions, frames (relative to
the window) and chrome labels: never a field's value, any text, a description, a list row's name or
the window's title. Nodes are keyed by path, because refs change between launches. A path's steps
are each node's AT-SPI role and index among its siblings of that role, plus its label where the
label is kept: `frame/panel[0]/push button[1]=Sign%20In`. The window itself is just its role.

Labels are kept only for KEEP_LABEL_ROLES, and for a `label` that AT-SPI's relation set says
labels (LABEL_FOR, in the record's `label_for`) a node of one of those roles in the same walk.
Where a label sits is no evidence: a chat message just before the compose box is content. Even
then, a label is never kept for a node below a data container (DATA_CONTAINER_ROLES: a list,
table, tree, tab strip or document, whose rows, tabs and buttons are named by what they show),
nor for one of a run of REPEATED_RUN or more siblings of the same role (a signed-in app's
conversation rows, folders and tabs are data, whatever their role).

Structures are held per window key (the window's role and index among its app's windows of that
role), up to PER_KEY each, told apart by a fingerprint of the window's top two levels (their
paths and child counts). The least
recently matched goes first. A structure saved while priming (primed) never takes the place of
one saved from the user's own runs. A save merges with the file as it stands, holding a lock on
its directory meanwhile, so a priming run and the user's running container never write over each
other's structures; what this process evicted stays evicted.
"""

import copy
import fcntl
import hashlib
import json
import os
import sys
import tempfile
import time
from urllib.parse import quote

SCHEMA = 1
PER_KEY = 4
SAVE_EVERY = 60.0      # seconds between writes while the app runs
LOCK_WAIT = 1.0        # seconds a save waits for another process's to finish, then saves unlocked
LOCK_RETRY = 0.02      # seconds between tries for the lock
FINGERPRINT_DEPTH = 2  # levels under the window the fingerprint reads

KEEP_LABEL_ROLES = frozenset((
    'push button', 'toggle button', 'check box', 'radio button', 'combo box', 'menu', 'menu item',
    'check menu item', 'radio menu item', 'menu bar', 'page tab', 'page tab list', 'tool bar',
    'entry', 'password text', 'slider', 'spin button'))
ROLE_ALIASES = {'button': 'push button'}   # libatspi 2.56's name for a push button
DATA_CONTAINER_ROLES = frozenset((
    'list', 'list box', 'table', 'tree', 'tree table', 'page tab list', 'document frame',
    'document web', 'embedded'))
REPEATED_RUN = 3   # siblings of one role in a row: rows of data, not chrome


def _role(record):
    role = record.get('atspi_role') or record.get('role') or 'unknown'
    return ROLE_ALIASES.get(role, role)


def _by_ref(records):
    return {r['ref']: r for r in records}


class _Tree:
    """A walk's records, read once: by ref, each one's index among its held siblings of its
    role, its depth, its path and its kept label. Linear in the records, however many siblings
    share a parent."""

    def __init__(self, records):
        self.by_ref = by_ref = _by_ref(records)
        self.index, self.depth, self.path, self.kept = {}, {}, {}, {}
        self._counts = {}     # parent ref -> {role: held children of that role}
        self._run = {}        # ref -> how many siblings of its role are in a row with it
        self._contained = {}  # ref -> whether it is below a data container
        for parent in records:
            counts, run = {}, []
            for c in parent.get('children') or ():
                kid = by_ref.get(c)
                if kid is None:
                    continue
                role = _role(kid)
                if kid.get('parent') == parent['ref'] and c not in self.index:
                    self.index[c] = counts.get(role, 0)
                counts[role] = counts.get(role, 0) + 1
                if run and _role(by_ref[run[-1]]) != role:
                    self._end_run(run)
                    run = []
                run.append(c)
            self._end_run(run)
            self._counts[parent['ref']] = counts
        for r in records:
            self._resolve(r)

    def _end_run(self, run):
        for c in run:
            self._run[c] = max(self._run.get(c, 0), len(run))

    def _label(self, record):
        if self._contained[record['ref']] or self._run.get(record['ref'], 0) >= REPEATED_RUN:
            return None
        return _chrome_label(record, self.by_ref)

    def _step(self, record, has_parent):
        role = _role(record)
        if not has_parent:
            return role
        i = self.index.get(record['ref'])
        if i is None:   # its parent doesn't list it: after the ones it does
            i = self._counts[record['parent']].get(role, 0)
        step = '%s[%d]' % (role, i)
        label = self.kept[record['ref']]
        return step if label is None else step + '=' + quote(label, safe=' ')

    def _resolve(self, record):
        """Its path and depth, and those of the ancestors not yet known, without recursing."""
        chain, seen, r = [], set(), record
        while r is not None and r['ref'] not in self.path and r['ref'] not in seen:
            seen.add(r['ref'])
            chain.append(r)
            r = self.by_ref.get(r.get('parent'))
        above = r if r is not None and r['ref'] in self.path else None   # None: the top, or a cycle
        # A cycle never reaches the window: what it holds goes under '?', never at the top, where
        # it could take the window's own path.
        cycle = r is not None and above is None
        for r in reversed(chain):
            self._contained[r['ref']] = above is not None and (
                self._contained[above['ref']] or _role(above) in DATA_CONTAINER_ROLES)
            self.kept[r['ref']] = self._label(r)
            if above is None and cycle:
                self.path[r['ref']] = '?/' + self._step(r, True)
                self.depth[r['ref']] = 1
            elif above is None:
                self.path[r['ref']] = self._step(r, False)
                self.depth[r['ref']] = 0
            else:
                self.path[r['ref']] = self.path[above['ref']] + '/' + self._step(r, True)
                self.depth[r['ref']] = self.depth[above['ref']] + 1
            above = r


def kept_label(record, by_ref):
    """The record's label if it may be saved, else None. `by_ref`: the walk's records by ref."""
    records = list(by_ref.values())
    if record['ref'] not in by_ref:
        records.append(record)
    return _Tree(records).kept[record['ref']]


def _chrome_label(record, by_ref):
    """The record's label if its role, or what it labels, is chrome, else None."""
    label = record.get('label')
    if not label or not isinstance(label, str):
        return None
    role = _role(record)
    if role in KEEP_LABEL_ROLES:
        return label
    if role == 'label' and any(t in by_ref and _role(by_ref[t]) in KEEP_LABEL_ROLES
                               for t in record.get('label_for') or ()):
        return label
    return None


def path_of(record, parents):
    """The record's path, through its parents in `parents` (records by ref)."""
    records = list(parents.values())
    if record['ref'] not in parents:
        records.append(record)
    return _Tree(records).path[record['ref']]


def paths(records):
    """{ref: path} for every record."""
    return _Tree(records).path


def fingerprint(records, _tree=None):
    """A digest of the sorted paths, each with its child count, of the window's top two levels
    (the window's own record, whose label is its title, is not one of them). The counts tell
    apart windows of unlabelled panels (Electron's) that differ only in how much they hold. Read
    as a walk that stops there sees them: a label up there whose field is further down isn't kept."""
    tree = _tree or _Tree(records)
    shallow = [r for r in records if tree.depth[r['ref']] <= FINGERPRINT_DEPTH]
    if len(shallow) < len(records):
        tree = _Tree(shallow)
    top = sorted('%s#%d' % (tree.path[r['ref']], len(r.get('children') or ()))
                 for r in shallow if tree.depth[r['ref']] >= 1)
    return hashlib.sha256('\n'.join(top).encode('utf-8')).hexdigest()


def two_levels_known(records, truncated):
    """Whether a breadth-first walk saw all of the top two levels: it ended, or got below them."""
    return bool(records) and (not truncated or any(
        d > FINGERPRINT_DEPTH for d in _Tree(records).depth.values()))


def structure_of(records, _tree=None):
    """The nodes saved for a window's records: no content, frames relative to the window."""
    tree = _tree or _Tree(records)
    by_ref, all_paths = tree.by_ref, tree.path
    root = records[0].get('extents') or [0, 0, 0, 0]
    nodes = []
    for r in records:
        box = r.get('extents') or [0, 0, 0, 0]
        nodes.append({
            'path': all_paths[r['ref']],
            'role': r.get('role'),
            'subrole': r.get('subrole'),
            'label': tree.kept[r['ref']],
            'frame': [box[0] - root[0], box[1] - root[1], box[2], box[3]],
            'children': [all_paths[c] for c in r.get('children', ()) if c in by_ref],
        })
    return nodes


def _log(message):
    sys.stderr.write('porthole-a11y: %s\n' % message)
    sys.stderr.flush()


class StructureStore:
    """The saved structures, in memory and in one JSON file. Entries for a key are in the order
    they were last matched (or remembered), least recent first."""

    def __init__(self, path, clock=time.monotonic, log=_log):
        self.path, self.clock, self.log = path, clock, log
        self.windows = {}       # key -> [{'fingerprint', 'primed', 'nodes'}]
        self._evicted = {}      # key -> fingerprints evicted here since the last write
        self.dirty = False
        self._saved_at = None
        self._warned = False

    def load(self):
        """Read the file; one that is missing, unreadable or of another schema holds nothing."""
        self.windows = self._read()

    def _read(self):
        """The file's windows, or {} for one that is missing, unreadable or of another schema."""
        try:
            with open(self.path, encoding='utf-8') as f:
                data = json.load(f)
        except (OSError, ValueError):
            return {}
        if not isinstance(data, dict) or data.get('schema') != SCHEMA:
            return {}
        windows = data.get('windows')
        if not isinstance(windows, dict):
            return {}
        out = {}
        for key, entries in windows.items():
            if isinstance(entries, list):
                kept = [e for e in entries if isinstance(e, dict) and isinstance(e.get('fingerprint'), str)
                        and isinstance(e.get('nodes'), list)]
                if kept:
                    out[key] = kept[-PER_KEY:]
        return out

    def _merge(self, on_disk):
        """Fold in what another process (the user's container, or a priming run) wrote since this
        one read the file. Entries only on disk go first, as the least recent; for a structure held
        by both, a user's entry is kept over a primed one. Past PER_KEY, primed entries go first."""
        for key, theirs in on_disk.items():
            ours = self.windows.get(key, [])
            mine = {e['fingerprint']: i for i, e in enumerate(ours)}
            gone = self._evicted.get(key, ())
            merged = [e for e in theirs if e['fingerprint'] not in mine
                      and e['fingerprint'] not in gone]
            for entry in ours:
                other = next((e for e in theirs if e['fingerprint'] == entry['fingerprint']), None)
                merged.append(other if other is not None and entry.get('primed') and not other.get('primed')
                              else entry)
            while len(merged) > PER_KEY:
                merged.remove(next((e for e in merged if e.get('primed')), merged[0]))
            self.windows[key] = merged

    def remember(self, window_key, records, primed=False):
        """Save a window's structure from its subtree records (whose top two levels are complete).
        False when it isn't kept: a primed structure finds no room among the user's."""
        if not records:
            return False
        tree = _Tree(records)
        fp = fingerprint(records, tree)
        entries = self.windows.setdefault(window_key, [])
        entry = {'fingerprint': fp, 'primed': primed, 'nodes': structure_of(records, tree)}
        same = next((e for e in entries if e['fingerprint'] == fp), None)
        self._evicted.get(window_key, set()).discard(fp)
        if same is not None:
            if primed and not same.get('primed'):
                return False   # never in place of what the user's own run saved
            entries.remove(same)
        elif len(entries) >= PER_KEY:
            evictable = [e for e in entries if e.get('primed')] if primed else entries
            if not evictable:
                return False
            victim = evictable[0]
            entries.remove(victim)
            self._evicted.setdefault(window_key, set()).add(victim['fingerprint'])
        entries.append(entry)
        self.dirty = True
        return True

    def offer(self, window_key, fingerprint_):
        """The nodes of the structure saved with this fingerprint, or None."""
        entries = self.windows.get(window_key, [])
        entry = next((e for e in entries if e['fingerprint'] == fingerprint_), None)
        if entry is None:
            return None
        if entries[-1] is not entry:
            entries.remove(entry)
            entries.append(entry)
            self.dirty = True
        return copy.deepcopy(entry['nodes'])

    def due(self):
        """Seconds until a write is allowed."""
        if self._saved_at is None:
            return 0.0
        return max(0.0, self._saved_at + SAVE_EVERY - self.clock())

    def save(self, force=False):
        """Write what changed, at most once every SAVE_EVERY unless forced (at quit). True when
        written. A file that can't be written (no volume) leaves the store in memory."""
        if not self.dirty or (not force and self.due() > 0):
            return False
        self._saved_at = self.clock()
        directory = os.path.dirname(self.path) or '.'
        lock = self._lock(directory)
        try:
            return self._write(directory)
        finally:
            if lock is not None:
                os.close(lock)   # and with it the lock

    @staticmethod
    def _lock(directory):
        """An fd holding an exclusive lock on the directory, so that another process's read, merge
        and replace never interleaves with this one's; None where it can't be had within
        LOCK_WAIT, the service's loop waiting no longer than that (then unlocked)."""
        try:
            fd = os.open(directory, os.O_RDONLY)
        except OSError:
            return None
        until = time.monotonic() + LOCK_WAIT
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return fd
            except BlockingIOError:
                if time.monotonic() >= until:
                    break
                time.sleep(LOCK_RETRY)
            except OSError:
                break
        os.close(fd)
        return None

    def _write(self, directory):
        self._merge(self._read())
        data = json.dumps({'schema': SCHEMA, 'windows': self.windows}, separators=(',', ':'))
        tmp = None
        try:
            fd, tmp = tempfile.mkstemp(dir=directory, prefix='.structure.', suffix='.tmp')
            with os.fdopen(fd, 'w', encoding='utf-8') as f:
                os.fchmod(f.fileno(), 0o600)
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, self.path)
        except OSError as e:
            if tmp is not None:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
            if not self._warned:
                self._warned = True
                self.log('saved structure stays in memory: %s' % e)
            return False
        self.dirty = False
        self._evicted = {}
        return True
