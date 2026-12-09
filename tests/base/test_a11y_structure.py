# platform: host-agnostic -- the guest accessibility service's saved structure, and its wiring
"""porthole_a11y_structure: each window's layout, kept between launches without its content; and
the service's provisional and confirm messages built on it."""

import importlib.util
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import time
import types
import unittest

BASE = Path(__file__).resolve().parents[2] / 'base'
sys.path.insert(0, str(BASE))
import porthole_a11y_structure as structure  # noqa: E402

_spec = importlib.util.spec_from_file_location('porthole_a11y', BASE / 'porthole_a11y.py')
a11y = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(a11y)


def rec(ref, role, label='', parent=None, children=(), extents=(100, 200, 10, 10), value=None,
        mac='AXGroup', subrole=None, label_for=None):
    """A subtree record, as the service's `subtree` answers it."""
    return {'label_for': label_for, 'ref': ref, 'atspi_role': role, 'role': mac, 'subrole': subrole, 'label': label,
            'description': '', 'value': value, 'extents': list(extents), 'states': ['showing'],
            'child_count': len(children), 'actions': [], 'length': None, 'caret': None,
            'selection': None, 'children': list(children), 'parent': parent}


def sign_in(prefix='', title='Sign in to Chat', button='Sign In', text='hunter2'):
    """A sign-in window: frame > panel > (label "Email", entry, password, button, list > item)."""
    p = prefix
    return [
        rec(p + 'w', 'frame', title, 'app', [p + 'pan'], extents=(100, 200, 400, 300)),
        rec(p + 'pan', 'panel', '', p + 'w', [p + 'lab', p + 'em', p + 'pw', p + 'go', p + 'ls']),
        rec(p + 'lab', 'label', 'Email', p + 'pan', value='Email', mac='AXStaticText',
            label_for=[p + 'em']),
        rec(p + 'em', 'entry', 'Email address', p + 'pan', value='alice@example.com', mac='AXTextField'),
        rec(p + 'pw', 'password text', 'Password', p + 'pan', value=text, mac='AXTextField',
            subrole='AXSecureTextField'),
        rec(p + 'go', 'push button', button, p + 'pan', extents=(110, 220, 50, 20), mac='AXButton'),
        rec(p + 'ls', 'list', 'Recent', p + 'pan', [p + 'it'], mac='AXList'),
        rec(p + 'it', 'list item', 'Alice: hi', p + 'ls', mac='AXRow'),
    ]


class Clock:
    def __init__(self, now=1000.0):
        self.now = now

    def __call__(self):
        return self.now


class StoreCase(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, 'structure.json')
        self.clock = Clock()
        self.logged = []

    def tearDown(self):
        self.dir.cleanup()

    def store(self, path=None):
        s = structure.StructureStore(path or self.path, self.clock, log=self.logged.append)
        s.load()
        return s

    def saved_bytes(self, s):
        s.save(force=True)
        with open(self.path, 'rb') as f:
            return f.read()

    def nodes(self, offered):
        return {n['path']: n for n in offered}


class LabelTests(StoreCase):
    def test_keep_label_roles_are_pinned(self):
        self.assertEqual(structure.KEEP_LABEL_ROLES, frozenset((
            'push button', 'toggle button', 'check box', 'radio button', 'combo box', 'menu',
            'menu item', 'check menu item', 'radio menu item', 'menu bar', 'page tab',
            'page tab list', 'tool bar', 'entry', 'password text', 'slider', 'spin button')))

    def test_labels_kept_only_for_chrome_roles(self):
        records = sign_in()
        s = self.store()
        s.remember('frame#0', records)
        held = self.nodes(s.offer('frame#0', structure.fingerprint(records)))
        by_label = {n['label']: n['role'] for n in held.values() if n['label'] is not None}
        self.assertEqual(by_label, {'Sign In': 'AXButton', 'Email address': 'AXTextField',
                                    'Password': 'AXTextField', 'Email': 'AXStaticText'})
        [item] = [n for n in held.values() if n['role'] == 'AXRow']
        self.assertIsNone(item['label'])
        self.assertNotIn(b'Alice: hi', self.saved_bytes(s))
        self.assertNotIn(b'Recent', self.saved_bytes(s))

    def test_label_text_kept_only_with_label_for_relation(self):
        def label(label_for):
            records = sign_in()
            records[2]['label_for'] = label_for
            return structure.kept_label(records[2], {r['ref']: r for r in records})
        self.assertEqual(label(['em']), 'Email')    # AT-SPI says it labels the entry
        self.assertIsNone(label(None))             # just before the entry is no evidence
        self.assertIsNone(label([]))
        self.assertIsNone(label(['it']))           # it labels a list item: not chrome
        self.assertIsNone(label(['elsewhere']))    # it labels something not walked
        records = sign_in()
        records[2]['label_for'] = None
        s = self.store()
        s.remember('frame#0', records)
        self.assertNotIn(b'Email"', self.saved_bytes(s))

    def test_libatspi_button_is_a_push_button(self):
        records = sign_in()
        records[5]['atspi_role'] = 'button'
        self.assertEqual(structure.path_of(records[5], {r['ref']: r for r in records}),
                         structure.path_of(sign_in()[5], {r['ref']: r for r in sign_in()}))


class SignedInContentTests(StoreCase):
    """What a signed-in app shows in its chrome roles: tab titles, conversation rows, a message's
    own buttons. None of it is saved."""

    def saved_labels(self, records):
        s = self.store()
        s.remember('frame#0', records)
        data = self.saved_bytes(s)
        held = s.offer('frame#0', structure.fingerprint(records))
        return data, {n['label'] for n in held if n['label'] is not None}

    def test_tab_titles_are_not_saved(self):
        # Thunderbird: each tab is a page tab named by its folder or the subject it shows.
        records = [
            rec('w', 'frame', 'Inbox - Thunderbird', 'app', ['tabs', 'doc'], extents=(0, 0, 800, 600)),
            rec('tabs', 'page tab list', 'Tabs', 'w', ['t1', 't2']),
            rec('t1', 'page tab', 'Inbox', 'tabs', mac='AXRadioButton'),
            rec('t2', 'page tab', 'Re: lunch on Friday', 'tabs', mac='AXRadioButton'),
            rec('doc', 'document web', '', 'w', ['reply']),
            rec('reply', 'push button', 'Reply to Bob', 'doc', mac='AXButton'),
        ]
        data, labels = self.saved_labels(records)
        for content in (b'Inbox', b'lunch', b'Bob'):
            self.assertNotIn(content, data)
        self.assertEqual(labels, {'Tabs'})

    def test_repeated_rows_are_not_saved(self):
        # Signal: the conversation list is a run of buttons, each named by its contact and preview.
        rows = ['c%d' % i for i in range(5)]
        names = ['Alice: see you at 6', 'Bob: ok', 'Carol: the code is 4411', 'Dan: lol', 'Eve: call me']
        records = [rec('w', 'frame', 'Signal', 'app', ['pan'], extents=(0, 0, 800, 600)),
                   rec('pan', 'panel', '', 'w', ['bar'] + rows),
                   rec('bar', 'tool bar', '', 'pan', ['compose']),
                   rec('compose', 'push button', 'New chat', 'bar', mac='AXButton')] + [
            rec(r, 'push button', n, 'pan', mac='AXButton') for r, n in zip(rows, names)]
        data, labels = self.saved_labels(records)
        for content in (b'Alice', b'see you', b'4411', b'Eve'):
            self.assertNotIn(content, data)
        self.assertEqual(labels, {'New chat'})

    def test_a_first_run_form_keeps_its_labels(self):
        records = [rec('w', 'frame', 'Welcome', 'app', ['pan'], extents=(0, 0, 800, 600)),
                   rec('pan', 'panel', '', 'w', ['lab', 'name', 'ok']),
                   rec('lab', 'label', 'Full name*', 'pan', value='Full name*', mac='AXStaticText',
                       label_for=['name']),
                   rec('name', 'entry', 'Full name*', 'pan', mac='AXTextField'),
                   rec('ok', 'push button', 'OK', 'pan', mac='AXButton')]
        _, labels = self.saved_labels(records)
        self.assertEqual(labels, {'Full name*', 'OK'})


class ContentTests(StoreCase):
    def test_password_text_never_saved(self):
        records = sign_in(text='hunter2')
        records[4]['description'] = 'hunter2'
        s = self.store()
        s.remember('frame#0', records)
        self.assertNotIn(b'hunter2', self.saved_bytes(s))
        self.assertNotIn('hunter2', json.dumps(s.offer('frame#0', structure.fingerprint(records))))

    def test_field_values_never_saved(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        self.assertNotIn(b'alice@example.com', self.saved_bytes(s))

    def test_window_title_never_saved(self):
        records = sign_in(title='Inbox - alice@example.com')
        s = self.store()
        s.remember('frame#0', records)
        data = self.saved_bytes(s)
        self.assertNotIn(b'Inbox', data)
        self.assertNotIn(b'alice@example.com', data)
        self.assertNotIn('Inbox', json.dumps(s.offer('frame#0', structure.fingerprint(records))))


class StoreTests(StoreCase):
    def variant(self, n):
        """A sign-in window whose second level differs, so its fingerprint does."""
        return sign_in(button='Button %d' % n)

    def test_offer_answers_the_held_structure(self):
        records = sign_in()
        s = self.store()
        s.remember('frame#0', records)
        held = s.offer('frame#0', structure.fingerprint(records))
        self.assertEqual([n['path'] for n in held][:2], ['frame', 'frame/panel[0]'])
        root, panel = held[0], held[1]
        self.assertEqual(root['children'], ['frame/panel[0]'])
        self.assertEqual(root['frame'], [0, 0, 400, 300])    # relative to the window
        button = self.nodes(held)['frame/panel[0]/push button[0]=Sign In']
        self.assertEqual(button['frame'], [10, 20, 50, 20])
        self.assertEqual(len(panel['children']), 5)
        self.assertEqual(self.nodes(held)['frame/panel[0]/password text[0]=Password']['subrole'],
                         'AXSecureTextField')

    def test_four_structures_per_key_lru(self):
        s = self.store()
        for n in range(4):
            s.remember('frame#0', self.variant(n))
        self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(self.variant(0))))   # 1 is LRU now
        s.remember('frame#0', self.variant(4))
        self.assertIsNone(s.offer('frame#0', structure.fingerprint(self.variant(1))))
        for n in (0, 2, 3, 4):
            self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(self.variant(n))), n)

    def test_keys_are_apart(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        self.assertIsNone(s.offer('dialog#0', structure.fingerprint(sign_in())))
        self.assertIsNone(s.offer('frame#1', structure.fingerprint(sign_in())))

    def test_fingerprint_mismatch_offers_nothing(self):
        s = self.store()
        s.remember('frame#0', sign_in(button='Sign In'))
        updated = sign_in(button='Continue')   # the app updated; its sign-in screen changed
        self.assertNotEqual(structure.fingerprint(updated), structure.fingerprint(sign_in()))
        self.assertIsNone(s.offer('frame#0', structure.fingerprint(updated)))

    def test_fingerprint_reads_only_the_top_two_levels(self):
        deeper = sign_in()
        deeper[-1]['atspi_role'] = 'push button'   # depth 3 changes, top two levels don't
        self.assertEqual(structure.fingerprint(deeper), structure.fingerprint(sign_in()))

    def test_fingerprint_differs_by_child_counts(self):
        busier = sign_in()
        busier[1]['children'].append('more')   # a panel with one more (hidden) child
        self.assertNotEqual(structure.fingerprint(busier), structure.fingerprint(sign_in()))
        deeper = sign_in()
        deeper[-1]['children'] = ['x']   # depth 3's own children don't count
        self.assertEqual(structure.fingerprint(deeper), structure.fingerprint(sign_in()))

    def test_fingerprint_ignores_title_and_refs(self):
        self.assertEqual(structure.fingerprint(sign_in('x', title='One')),
                         structure.fingerprint(sign_in('y', title='Two')))

    def test_two_levels_are_known_only_when_the_walk_got_past_them(self):
        records = sign_in()
        self.assertTrue(structure.two_levels_known(records, truncated=False))
        self.assertTrue(structure.two_levels_known(records, truncated=True))   # depth 3 reached
        self.assertFalse(structure.two_levels_known(records[:4], truncated=True))

    def test_other_schema_ignored(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        s.save(force=True)
        with open(self.path) as f:
            data = json.load(f)
        data['schema'] = 2
        with open(self.path, 'w') as f:
            json.dump(data, f)
        self.assertIsNone(self.store().offer('frame#0', structure.fingerprint(sign_in())))

    def test_unreadable_file_ignored(self):
        with open(self.path, 'w') as f:
            f.write('{nope')
        self.assertIsNone(self.store().offer('frame#0', structure.fingerprint(sign_in())))

    def test_load_after_save_offers_the_same(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        s.save(force=True)
        fp = structure.fingerprint(sign_in())
        self.assertEqual(self.store().offer('frame#0', fp), s.offer('frame#0', fp))

    def test_paths_survive_ref_change(self):
        s = self.store()
        s.remember('frame#0', sign_in('first-'))
        s.save(force=True)
        live = sign_in('second-')
        by_ref = {r['ref']: r for r in live}
        held = self.store().offer('frame#0', structure.fingerprint(live))
        self.assertEqual(sorted(n['path'] for n in held),
                         sorted(structure.path_of(r, by_ref) for r in live))
        self.assertEqual(structure.paths(live), {r['ref']: structure.path_of(r, by_ref) for r in live})

    def test_paths_linear_in_siblings(self):
        rows = ['r%d' % i for i in range(1998)]
        records = [rec('w', 'frame', 'T', 'app', ['ls']), rec('ls', 'list', '', 'w', rows)] + [
            rec(r, 'list item', 'message %d' % i, 'ls') for i, r in enumerate(rows)]
        started = time.perf_counter()
        all_paths = structure.paths(records)
        self.store().remember('frame#0', records)
        took = time.perf_counter() - started
        self.assertEqual(all_paths['r1997'], 'frame/list[0]/list item[1997]')
        self.assertLess(took, 1.0)   # quadratic took seconds; linear takes about 30 ms, or more on a loaded VM

    def test_a_parent_cycle_is_no_path_from_the_window(self):
        records = [rec('w', 'frame', 'T', 'app', ['p']), rec('p', 'panel', '', 'w'),
                   rec('a', 'frame', '', 'b'), rec('b', 'panel', '', 'a', ['a']), rec('s', 'frame', '', 's')]
        all_paths = structure.paths(records)
        for ref in ('a', 'b', 's'):
            self.assertTrue(all_paths[ref].startswith('?/'), all_paths)
        self.assertEqual(sorted(p for p in all_paths.values() if not p.startswith('?')), ['frame', 'frame/panel[0]'])

    def test_same_role_siblings_are_told_apart_by_index(self):
        records = [rec('w', 'frame', 'T', 'app', ['a', 'b']),
                   rec('a', 'panel', '', 'w'), rec('b', 'panel', '', 'w')]
        self.assertEqual(sorted(structure.paths(records).values()),
                         ['frame', 'frame/panel[0]', 'frame/panel[1]'])

    def test_a_label_cannot_break_out_of_its_step(self):
        records = [rec('w', 'frame', 'T', 'app', ['b']), rec('b', 'push button', 'a/b[1]=c', 'w')]
        self.assertEqual(structure.paths(records)['b'].count('/'), 1)

    def test_file_written_atomically_mode_0600(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        self.assertTrue(s.save(force=True))
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)
        self.assertEqual(os.listdir(self.dir.name), ['structure.json'])   # no temp file left
        with open(self.path) as f:
            self.assertEqual(json.load(f)['schema'], 1)

    def test_save_at_most_once_a_minute(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        self.assertTrue(s.save())
        s.remember('frame#0', self.variant(1))
        self.clock.now += 59
        self.assertFalse(s.save())
        self.assertAlmostEqual(s.due(), 1)
        self.clock.now += 1
        self.assertTrue(s.save())
        self.assertFalse(s.save())   # nothing new to write
        self.clock.now += 120
        self.assertFalse(s.save())

    def test_quit_saves_at_once(self):
        s = self.store()
        s.remember('frame#0', sign_in())
        s.save()
        s.remember('frame#0', self.variant(1))
        self.assertTrue(s.save(force=True))

    def test_missing_directory_keeps_the_store_in_memory_and_logs_once(self):
        s = self.store(os.path.join(self.dir.name, 'missing', 'structure.json'))
        s.remember('frame#0', sign_in())
        self.assertFalse(s.save(force=True))
        s.remember('frame#0', self.variant(1))
        self.assertFalse(s.save(force=True))
        self.assertEqual(len(self.logged), 1)
        self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(sign_in())))

    def test_primed_entries_never_replace_user_entries(self):
        s = self.store()
        for n in range(3):
            s.remember('frame#0', self.variant(n))
        s.remember('frame#0', self.variant(9), primed=True)   # the 4th: room for it
        s.remember('frame#0', self.variant(3))   # a user entry evicts the LRU (variant 0)
        s.remember('frame#0', self.variant(1), primed=True)   # same fingerprint as a user entry
        s.remember('frame#0', self.variant(8), primed=True)   # the primed one goes, not a user one
        for n in (1, 2, 3, 8):
            self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(self.variant(n))), n)
        self.assertIsNone(s.offer('frame#0', structure.fingerprint(self.variant(9))))
        s.remember('frame#0', self.variant(7), primed=True)   # 8 was just matched, but is primed
        self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(self.variant(7))))
        for n in (1, 2, 3):
            self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(self.variant(n))), n)
        for n in (4, 5, 6):
            s.remember('frame#1', self.variant(n))
        s.remember('frame#1', self.variant(0))
        s.remember('frame#1', self.variant(9), primed=True)   # four user entries: no room
        self.assertIsNone(s.offer('frame#1', structure.fingerprint(self.variant(9))))

    def test_save_merges_with_entries_written_by_another_process(self):
        user, prime = self.store(), self.store()   # the user's container and a priming run
        fp = lambda n: structure.fingerprint(self.variant(n))
        user.remember('frame#0', self.variant(1))
        self.assertTrue(user.save(force=True))
        prime.remember('frame#0', self.variant(2), primed=True)
        prime.remember('frame#0', self.variant(1), primed=True)   # the user's, seen while priming
        prime.remember('dialog#0', self.variant(5), primed=True)
        self.assertTrue(prime.save(force=True))
        user.remember('frame#0', self.variant(3))
        self.assertTrue(user.save(force=True))   # knew nothing of the primed entries
        after = self.store()
        for key, n in (('frame#0', 1), ('frame#0', 2), ('frame#0', 3), ('dialog#0', 5)):
            self.assertIsNotNone(after.offer(key, fp(n)), (key, n))
        primed = {e['fingerprint']: e['primed'] for e in after.windows['frame#0']}
        self.assertEqual(primed, {fp(1): False, fp(2): True, fp(3): False})   # the user's stays the user's
        # Four per key still: a primed entry makes way for the user's, never the other way round.
        for n in (6, 7):
            user.remember('frame#0', self.variant(n))
        self.assertTrue(user.save(force=True))
        after = self.store()
        self.assertEqual({e['fingerprint'] for e in after.windows['frame#0']}, {fp(n) for n in (1, 3, 6, 7)})
        self.assertIsNotNone(user.offer('dialog#0', fp(5)))   # what was merged is held from then on

    def test_a_save_never_brings_back_what_this_run_evicted(self):
        s = self.store()
        fp = lambda n: structure.fingerprint(self.variant(n))
        for n in range(3):
            s.remember('frame#0', self.variant(n))
        s.remember('frame#0', self.variant(9), primed=True)
        self.assertTrue(s.save(force=True))
        s.remember('frame#0', self.variant(3))   # four held: the LRU (0) goes
        self.assertTrue(s.save(force=True))
        after = self.store()
        self.assertEqual({e['fingerprint'] for e in after.windows['frame#0']}, {fp(n) for n in (1, 2, 9, 3)})

    def test_a_save_waits_for_another_process_saving(self):
        import fcntl
        import threading
        s = self.store()
        s.remember('frame#0', sign_in())
        held = os.open(self.dir.name, os.O_RDONLY)
        fcntl.flock(held, fcntl.LOCK_EX)
        saved = []
        saving = threading.Thread(target=lambda: saved.append(s.save(force=True)))
        saving.start()
        saving.join(0.3)
        waited = saving.is_alive()
        fcntl.flock(held, fcntl.LOCK_UN)
        os.close(held)
        saving.join(5)
        self.assertTrue(waited)
        self.assertEqual(saved, [True])
        self.assertEqual(os.listdir(self.dir.name), ['structure.json'])

    def test_a_save_waits_for_a_stuck_saver_no_more_than_a_second(self):
        # Another process stopped while holding the lock: the save never blocks the service's loop
        # for longer than a moment, and saves without the lock, as where it can't be had.
        import fcntl
        import threading
        import time
        s = self.store()
        s.remember('frame#0', sign_in())
        held = os.open(self.dir.name, os.O_RDONLY)
        fcntl.flock(held, fcntl.LOCK_EX)
        try:
            saved = []
            started = time.monotonic()
            saving = threading.Thread(target=lambda: saved.append(s.save(force=True)))
            saving.start()
            saving.join(3)
            took = time.monotonic() - started
            self.assertFalse(saving.is_alive())
        finally:
            fcntl.flock(held, fcntl.LOCK_UN)
            os.close(held)
            saving.join()
        self.assertEqual(saved, [True])
        self.assertEqual(os.listdir(self.dir.name), ['structure.json'])
        self.assertGreater(took, 0.5)
        self.assertLess(took, 1.5)

    def test_a_user_run_takes_over_a_primed_entry(self):
        s = self.store()
        s.remember('frame#0', sign_in(), primed=True)
        s.remember('frame#0', sign_in())   # the same structure, seen in the user's own run
        for n in range(4):
            s.remember('frame#0', self.variant(n), primed=True)
        self.assertIsNotNone(s.offer('frame#0', structure.fingerprint(sign_in())))
        self.assertIsNone(s.offer('frame#0', structure.fingerprint(self.variant(0))))


# --- The service ---------------------------------------------------------------------------


class Acc:
    """An accessible, as the core sees it."""
    def __init__(self, ref, role_name, name='', children=(), extents=(100, 200, 10, 10),
                 text=None, states=('showing',), label_for=None):
        self.ref, self.role_name, self.name, self.description = ref, role_name, name, ''
        self.states, self._children, self._text, self.box = set(states), list(children), text, extents
        self.parent, self.alive = None, True
        self.actions, self.caret, self.selection, self.value = [], None, None, None
        if label_for is not None:
            self.label_for = label_for
        for kid in self._children:
            kid.parent = self

    def extents(self):
        return self.box

    @property
    def child_count(self):
        return len(self._children)

    def children(self):
        return list(self._children)

    def text(self):
        return self._text


def live_sign_in(prefix, title='Chat', button='Sign In'):
    p = prefix
    go = Acc(p + 'go', 'push button', button, extents=(110, 220, 50, 20))
    pw = Acc(p + 'pw', 'password text', 'Password', text='hunter2')
    pan = Acc(p + 'pan', 'panel', children=[Acc(p + 'lab', 'label', 'Email', text='Email',
                                                label_for=[p + 'em']),
                                            Acc(p + 'em', 'entry', 'Email address', text='a@b'),
                                            pw, go])
    win = Acc(p + 'w', 'frame', title, children=[pan], extents=(100, 200, 400, 300))
    app = Acc(p + 'app', 'application', children=[win])
    return app, win


class FakeAdapter:
    def __init__(self, app, windows):
        self.app, self.windows, self.objs = app, windows, {}
        self._add(app)

    def _add(self, acc):
        self.objs[acc.ref] = acc
        for kid in acc.children():
            self._add(kid)

    def resolve(self, ref):
        return self.objs.get(ref)

    def window(self, xid, popup=False):
        return self.windows.get(xid)


class FakeGLib:
    def __init__(self):
        self.idle, self.timers = [], []

    def idle_add(self, fn, *args):
        self.idle.append((fn, args))
        return len(self.idle)

    def timeout_add_seconds(self, seconds, fn, *args):
        self.timers.append((seconds, fn, args))
        return len(self.timers)

    def run_idle(self):
        while self.idle:
            fn, args = self.idle.pop(0)
            fn(*args)


class ServiceTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, 'structure.json')
        self.clock = Clock()
        self.sent, self.logged = [], []
        a11y.log = self.logged.append

    def tearDown(self):
        self.dir.cleanup()

    def server(self, app, win, store=None):
        self.glib = FakeGLib()
        self.store = store or structure.StructureStore(self.path, self.clock, log=self.logged.append)
        srv = a11y.Server('/nowhere', FakeAdapter(app, {7: win}), glib=self.glib, registry=None,
                          clock=self.clock, store=self.store)
        srv.send = self.sent.append
        return srv

    def ask(self, srv, **request):
        return srv.answer(json.dumps(dict(request, id=1)).encode())

    def warm(self, srv, win):
        """The viewer's warm-up of a window, which the service remembers once it has replied."""
        reply = self.ask(srv, op='subtree', ref=win.ref, limit=2000)
        self.glib.run_idle()
        return reply

    def test_subtree_reply_is_written_before_remember_runs(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        reply = self.ask(srv, op='subtree', ref=win.ref, limit=2000)
        self.assertTrue(reply['records'])
        self.assertEqual(self.store.windows.get('frame#0', []), [])   # not yet: the reply goes first
        self.glib.run_idle()
        self.assertEqual(len(self.store.windows['frame#0']), 1)

    def test_a_window_with_161_top_level_panels_is_offered(self):
        # Thunderbird's first-launch main window holds 161 panels at its top. The fingerprint walk
        # is bounded by depth, not by a node count that window would pass.
        def thunderbird(prefix):
            kids = [Acc('%sk%d' % (prefix, i), 'panel', children=[Acc('%sk%db' % (prefix, i), 'push button')])
                    for i in range(161)]
            win = Acc(prefix + 'w', 'frame', 'Inbox', children=kids, extents=(0, 0, 800, 600))
            return Acc(prefix + 'app', 'application', children=[win]), win
        app, win = thunderbird('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        srv.quit()
        app, win = thunderbird('b-')
        srv = self.server(app, win)
        srv.start_store()
        self.assertEqual(len(self.ask(srv, op='provisional', xid=7)['records']), 1 + 161 * 2)

    def test_a_label_for_a_field_below_the_top_two_levels_still_matches(self):
        # The fingerprint walk stops at the top two levels, so it never sees a field a label there
        # labels further down; the warm-up that saved the window saw it.
        def form(prefix):
            entry = Acc(prefix + 'em', 'entry', 'Email address')
            pan = Acc(prefix + 'pan', 'panel', children=[
                Acc(prefix + 'lab', 'label', 'Email', label_for=[prefix + 'em']),
                Acc(prefix + 'inner', 'panel', children=[entry])])
            win = Acc(prefix + 'w', 'frame', 'Chat', children=[pan], extents=(0, 0, 400, 300))
            return Acc(prefix + 'app', 'application', children=[win]), win
        app, win = form('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        app, win = form('b-')
        srv = self.server(app, win, store=self.store)
        self.assertTrue(self.ask(srv, op='provisional', xid=7)['records'])

    def test_the_fingerprint_walk_is_short_and_the_confirm_walk_full(self):
        walks = []

        class Recording(FakeAdapter):
            def subtree_rounds(self, root, limit, deadline, depth=None):
                walks.append((limit, deadline, depth))
                return (yield from a11y._walk_rounds(root, limit, depth))
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        app, win = live_sign_in('b-')
        srv = self.server(app, win, store=self.store)
        srv.adapter = Recording(app, {7: win})
        del walks[:]
        self.assertTrue(self.ask(srv, op='provisional', xid=7)['records'])
        self.glib.run_idle()
        self.assertEqual(walks, [(500, 0.25, 2), (2000, a11y.BATCH_DEADLINE, None)])

    def test_subtree_records_carry_the_atspi_role(self):
        app, win = live_sign_in('a-')
        records = self.warm(self.server(app, win), win)['records']
        self.assertEqual([r['atspi_role'] for r in records][:2], ['frame', 'panel'])

    def test_provisional_with_nothing_saved_is_empty(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.assertEqual(self.ask(srv, op='provisional', xid=7), {'id': 1, 'records': []})
        self.assertEqual(self.ask(srv, op='provisional', xid=8), {'id': 1, 'records': []})
        self.glib.run_idle()
        self.assertEqual(self.sent, [])

    def test_a_warmed_window_is_offered_on_the_next_launch_and_confirmed(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        srv.quit()
        self.assertTrue(os.path.exists(self.path))

        app, win = live_sign_in('b-')   # the next launch: new refs, and the window moved
        win.box = (300, 400, 400, 300)
        win._children[0]._children[3].box = (310, 420, 50, 20)
        srv = self.server(app, win)
        srv.start_store()
        reply = self.ask(srv, op='provisional', xid=7)
        panel = win._children[0]
        panel._children[1].alive = False   # the entry is gone by the time it's walked
        panel._children = panel._children[:1] + panel._children[2:]
        held = {r['path']: r for r in reply['records']}
        button = held['frame/panel[0]/push button[0]=Sign In']
        self.assertEqual(button['frame'], [310, 420, 50, 20])   # placed by the live window
        self.assertEqual((button['role'], button['label']), ('AXButton', 'Sign In'))
        self.assertNotIn('hunter2', json.dumps(reply))
        self.assertEqual(self.sent, [])   # confirms come after the reply
        self.glib.run_idle()
        confirms = {e['path']: e for e in self.sent if e['event'] == 'confirm'}
        self.assertEqual(set(confirms), set(held))
        # Each names the window it confirms for: another window may hold the same paths.
        self.assertEqual({e['window'] for e in confirms.values()}, {'b-w'})
        self.assertEqual(confirms['frame/panel[0]/push button[0]=Sign In']['ref'], 'b-go')
        self.assertEqual(confirms['frame/panel[0]/push button[0]=Sign In']['record']['label'], 'Sign In')
        self.assertEqual(confirms['frame']['ref'], 'b-w')
        gone = confirms['frame/panel[0]/entry[0]=Email address']
        self.assertEqual((gone['ref'], gone['record']), (None, None))
        self.assertNotIn('hunter2', json.dumps(self.sent))

    def test_a_confirm_lists_only_the_children_that_are_showing(self):
        # The viewer takes a confirm's list where it holds no warm-up list yet: one that named a
        # hidden child would give the reader an element for it.
        def launch(prefix):
            app, win = live_sign_in(prefix)
            pan = win._children[0]
            pan._children.append(Acc(prefix + 'tip', 'tool tip', 'Forgot?', states=()))
            pan._children[-1].parent = pan
            return app, win
        app, win = launch('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        app, win = launch('b-')
        srv = self.server(app, win, store=self.store)
        self.assertTrue(self.ask(srv, op='provisional', xid=7)['records'])
        self.glib.run_idle()
        panel = next(e for e in self.sent if e['ref'] == 'b-pan')
        self.assertEqual(panel['record']['children'], ['b-lab', 'b-em', 'b-pw', 'b-go'])
        # What the walk remembers still counts every child: the next launch's look counts them so.
        app, win = launch('c-')
        srv = self.server(app, win, store=self.store)
        self.assertTrue(self.ask(srv, op='provisional', xid=7)['records'])

    def test_a_truncated_walk_lists_children_it_never_reached_as_they_came(self):
        # Breadth first, it looked at h (not showing) and took a, then stopped before b, x and y.
        records = [{'ref': 'w', 'parent': None, 'children': ['h', 'a', 'b']},
                   {'ref': 'a', 'parent': 'w', 'children': ['x', 'y']}]
        sent = a11y.showing_children(records, truncated=True)
        self.assertEqual((sent['w']['children'], sent['a']['children']), (['a', 'b'], ['x', 'y']))
        done = a11y.showing_children(records, truncated=False)
        self.assertEqual((done['w']['children'], done['a']['children']), (['a'], []))

    def test_the_confirm_walk_lets_other_requests_in_between_its_rounds(self):
        def big(prefix):
            groups = [Acc('%sg%d' % (prefix, i), 'panel', children=[
                Acc('%sg%db%d' % (prefix, i, j), 'push button') for j in range(30)]) for i in range(10)]
            win = Acc(prefix + 'w', 'frame', 'Big', children=[Acc(prefix + 'pan', 'panel', children=groups)],
                      extents=(0, 0, 800, 600))
            return Acc(prefix + 'app', 'application', children=[win]), win
        app, win = big('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        app, win = big('b-')
        srv = self.server(app, win, store=self.store)
        held = self.ask(srv, op='provisional', xid=7)['records']
        self.assertEqual(len(held), 312)
        fn, args = self.glib.idle.pop(0)
        fn(*args)   # one round of the confirm walk (200 nodes)
        self.assertEqual(self.sent, [])
        self.assertTrue(self.glib.idle)   # the rest waits its turn on the loop
        self.assertEqual(self.ask(srv, op='element', ref='b-g3b4')['element']['ref'], 'b-g3b4')
        self.glib.run_idle()
        self.assertEqual(len([e for e in self.sent if e['event'] == 'confirm' and e['ref']]), len(held))

    def test_a_confirm_walk_a_list_changed_under_is_not_remembered(self):
        # Its rounds pause for the loop, and the app may change a list it walked meanwhile: what it
        # gathered then mixes two states, so it is not saved as the window's structure.
        def big(prefix):
            groups = [Acc('%sg%d' % (prefix, i), 'panel', children=[
                Acc('%sg%db%d' % (prefix, i, j), 'push button') for j in range(30)]) for i in range(10)]
            win = Acc(prefix + 'w', 'frame', 'Big', children=[Acc(prefix + 'pan', 'panel', children=groups)],
                      extents=(0, 0, 800, 600))
            return Acc(prefix + 'app', 'application', children=[win]), win

        def children_changed(ref):
            source = types.SimpleNamespace(app=types.SimpleNamespace(bus_name=ref[:2]), path=ref[2:])
            return types.SimpleNamespace(type='object:children-changed:add', source=source, detail1=0)
        app, win = big('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        remembered, walk = [], [None]
        remember = self.store.remember
        self.store.remember = lambda *a, **k: remembered.append(walk[0]) or remember(*a, **k)
        for changed in (None, 'b-g3'):
            walk[0] = changed
            app, win = big('b-')
            srv = self.server(app, win, store=self.store)
            self.assertTrue(self.ask(srv, op='provisional', xid=7)['records'])
            fn, args = self.glib.idle.pop(0)
            fn(*args)   # one round of the confirm walk
            if changed:
                srv.on_event(children_changed(changed))
            self.glib.run_idle()
            self.assertTrue([e for e in self.sent if e['event'] == 'confirm'])   # confirms all the same
        self.assertEqual(remembered, [None])

    def test_a_window_gone_before_its_confirm_is_all_gone(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        app, win = live_sign_in('b-')
        srv = self.server(app, win, store=self.store)
        held = self.ask(srv, op='provisional', xid=7)['records']
        win.alive = False
        self.glib.run_idle()
        self.assertEqual(len(self.sent), len(held))
        self.assertEqual({(e['ref'], e['record']) for e in self.sent}, {(None, None)})

    def test_a_changed_window_is_not_offered(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        srv.quit()
        app, win = live_sign_in('b-', button='Continue')
        srv = self.server(app, win)
        srv.start_store()
        self.assertEqual(self.ask(srv, op='provisional', xid=7), {'id': 1, 'records': []})

    def test_the_title_is_not_the_window_key(self):
        app, win = live_sign_in('a-', title='Sign in')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        srv.quit()
        app, win = live_sign_in('b-', title='Sign in to your account')
        srv = self.server(app, win)
        srv.start_store()
        self.assertNotEqual(self.ask(srv, op='provisional', xid=7)['records'], [])

    def test_window_key_is_role_and_index_among_the_apps_windows_of_that_role(self):
        _, first = live_sign_in('a-')
        _, second = live_sign_in('b-')
        dialog = Acc('d', 'dialog', 'Prefs')
        hidden = Acc('h', 'frame', 'Hidden', states=())
        app = Acc('app', 'application', children=[first, dialog, hidden, second])
        ad = FakeAdapter(app, {})
        self.assertEqual([a11y.window_key(ad, w) for w in (first, dialog, second)],
                         ['frame#0', 'dialog#0', 'frame#1'])

    def test_a_warmup_of_an_unasked_ref_is_not_remembered(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.warm(srv, win)   # no provisional asked: the service doesn't know it's a window
        srv.quit()
        self.assertFalse(os.path.exists(self.path))

    def test_remembering_saves_at_most_once_a_minute(self):
        app, win = live_sign_in('a-')
        srv = self.server(app, win)
        self.ask(srv, op='provisional', xid=7)
        self.warm(srv, win)
        self.assertTrue(os.path.exists(self.path))
        os.unlink(self.path)
        win._children[0]._children[3].name = 'Log In'
        self.warm(srv, win)
        self.assertFalse(os.path.exists(self.path))
        [(seconds, fn, args)] = self.glib.timers
        self.assertEqual(seconds, 60)
        self.clock.now += 60
        self.assertFalse(fn(*args))
        self.assertTrue(os.path.exists(self.path))

    def test_quit_saves_and_stops(self):
        app, win = live_sign_in('a-')
        stopped = []
        srv = self.server(app, win)
        srv.stop = lambda: stopped.append(True)
        self.ask(srv, op='provisional', xid=7)
        self.store.save = lambda force=False: self.logged.append(('save', force)) or True
        self.assertFalse(srv.on_quit_signal())
        self.assertIn(('save', True), self.logged)
        self.assertEqual(stopped, [True])

    def test_structure_path_defaults_and_is_settable(self):
        self.assertEqual(a11y.parse_args([]),
                         (a11y.SOCKET_PATH, '/var/lib/porthole-a11y/structure.json', False))
        self.assertEqual(a11y.parse_args(['/s.sock', '--structure', '/x/s.json']),
                         ('/s.sock', '/x/s.json', False))
        self.assertEqual(a11y.parse_args(['/s.sock', '--structure', '/x/s.json', '--prime']),
                         ('/s.sock', '/x/s.json', True))


if __name__ == '__main__':
    unittest.main()
