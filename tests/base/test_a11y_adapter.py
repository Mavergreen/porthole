# platform: host-agnostic -- the guest accessibility service's AT-SPI adapter, against a fake a11y bus
"""porthole_a11y adapter: pipelined D-Bus fetches, window matching, setting values, events and
the socket's answers."""

import importlib.util
import json
import os
from pathlib import Path
import tempfile
import types
import unittest

_spec = importlib.util.spec_from_file_location(
    'porthole_a11y', Path(__file__).resolve().parents[2] / 'base' / 'porthole_a11y.py')
a11y = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(a11y)
_check_spec = importlib.util.spec_from_file_location(
    'porthole_a11y_check', Path(__file__).resolve().parents[2] / 'base' / 'porthole_a11y_check.py')
check = importlib.util.module_from_spec(_check_spec)
_check_spec.loader.exec_module(check)

ROOT, NULL = a11y.ROOT_PATH, a11y.NULL_PATH
BUS = ':1.7'
STATE_BITS = {name: bit for bit, name in enumerate(
    ('enabled', 'sensitive', 'focused', 'focusable', 'selected', 'checked', 'expanded', 'editable',
     'multi line', 'active', 'showing', 'defunct'))}
STATE_BITS['defunct'] = 40   # in the second word, as some real states are


class GLibError(Exception):
    """What PyGObject raises for a failed call: a GLib.Error with a domain and a code."""
    def __init__(self, message, domain='g-dbus-error-quark', code=0):
        super().__init__(message)
        self.message, self.domain, self.code = message, domain, code

    def matches(self, domain, code):
        return (self.domain, self.code) == (domain, code)


IO_ERRORS = 'g-io-error-quark'
CANCELLED, TIMED_OUT = 19, 24   # GIOErrorEnum
VANISHED = GLibError("GDBus.Error:org.freedesktop.DBus.Error.UnknownObject: No such object path")


# A stand-in for the GIO the real GioBus drives, with GDBus's behaviour where it matters: replies
# are dispatched on the calling thread's default main context; a call that never answers stays
# pending until its cancellable is cancelled, and then its callback runs, on the next iteration,
# with "Operation was cancelled"; iterating with nothing to dispatch and no source to wait for
# blocks until a reply or the call's own timeout, which the fake refuses to do.

class _Source:
    def __init__(self, ms):
        self.ms, self.callback, self.context, self.destroyed = ms, None, None, False

    def set_callback(self, callback):
        self.callback = callback

    def attach(self, context):
        self.context = context
        context.sources.append(self)

    def destroy(self):
        self.destroyed = True


class _Context:
    current = None

    def __init__(self):
        self.ready, self.sources = [], []

    def push_thread_default(self):
        _Context.current = self

    def pop_thread_default(self):
        _Context.current = None

    def pending(self):
        return bool(self.ready)

    def iteration(self, may_block):
        if self.ready:
            self.ready.pop(0)()
            return True
        due = [s for s in self.sources if not s.destroyed]
        if may_block and not due:
            raise AssertionError('blocks until a late reply or the call times out (%d ms)'
                                 % a11y.CALL_TIMEOUT_MS)
        if may_block:   # time passes to the deadline; the alarm fires
            if not due[0].callback():
                due[0].destroy()
            return True
        return False


class _Cancellable:
    def __init__(self):
        self.waiting = []

    def cancel(self):
        for then in self.waiting:
            then()
        self.waiting = []


class _Result:
    def __init__(self, value=None, error=None):
        self.value, self.error = value, error

    def unpack(self):
        return self.value


class FakeGLib:
    Error = GLibError
    MainContext = types.SimpleNamespace(new=_Context)

    @staticmethod
    def Variant(sig, args):
        return types.SimpleNamespace(args=args)

    @staticmethod
    def timeout_source_new(ms):
        return _Source(ms)


class FakeGio:
    Cancellable = _Cancellable
    DBusCallFlags = types.SimpleNamespace(NO_AUTO_START=2)
    IOErrorEnum = types.SimpleNamespace(CANCELLED=CANCELLED, TIMED_OUT=TIMED_OUT)

    @staticmethod
    def io_error_quark():
        return IO_ERRORS


class FakeConnection:
    """Answers each call from `answer`: a reply tuple, an exception, or None for no answer ever."""
    def __init__(self, answer):
        self.answer = answer

    def call(self, dest, path, iface, method, params, reply_type, flags, timeout, cancel, done, i):
        context = _Context.current
        outcome = self.answer(dest, path, iface, method, params.args if params else None)
        if outcome is None:
            cancelled = _Result(error=GLibError('Operation was cancelled', IO_ERRORS, CANCELLED))
            cancel.waiting.append(lambda: context.ready.append(lambda: done(self, cancelled, i)))
            return
        result = _Result(error=outcome) if isinstance(outcome, Exception) else _Result(outcome)
        context.ready.append(lambda: done(self, result, i))

    @staticmethod
    def call_finish(result):
        if result.error is not None:
            raise result.error
        return result


def fake_gio_bus(answer):
    bus = a11y.GioBus.__new__(a11y.GioBus)
    bus.Gio, bus.GLib, bus.conn = FakeGio, FakeGLib, FakeConnection(answer)
    return bus


class Node:
    """One object in the fake app."""
    _next = 0

    def __init__(self, role, name='', states=(), extents=(0, 0, 10, 10), children=(), text=None,
                 chars=None, actions=(), value=None):
        Node._next += 1
        self.path = '/org/a11y/atspi/accessible/%d' % Node._next
        self.role, self.name, self.description = role, name, ''
        self.states = set(states)
        self.box = extents
        self.kids = list(children)
        self.parent = None
        for k in self.kids:
            k.parent = self
        self.contents, self.chars = text, chars
        self.caret, self.selection = 0, (0, 0)   # one selection, (start, end); None for none
        self.actions, self.value = list(actions), value
        self.blank_actions = False   # GetActions names every action '' (Chromium)
        self.editable = None
        self.toolkit = None
        self.points_to = None   # a Node GetAccessibleAtPoint answers instead of a child (Chromium)
        self.relations = []     # [(AT-SPI relation type, [Nodes])]
        self.attributes = {}    # GetAttributes' answer
        self.takes_focus = True
        self.log = []
        self.late = set()     # methods (or properties) that miss the deadline
        self.failing = set()  # methods that fail with some other D-Bus error

    @property
    def key(self):
        return (BUS, self.path)


class Editable:
    """EditableText whose direct write takes (or doesn't) and records how it was called."""
    def __init__(self, node, takes=True):
        self.node, self.takes = node, takes
        self.calls = []
        self.set_contents = self._set

    def _set(self, text):
        self.calls.append(('setTextContents', text))
        if self.takes:
            self.node.contents = text
        return True


class FakeBus(a11y.GioBus):
    """The real GioBus over a fake transport that answers AT-SPI calls from Nodes, as Qt does: an
    interface an object lacks answers UnknownObject; a late call never answers at all. Records
    each batch of calls (one round trip each)."""

    def __init__(self, toolkit, *frames):
        self.Gio, self.GLib, self.conn = FakeGio, FakeGLib, FakeConnection(self.answer)
        self.app = Node('application', children=frames)
        self.app.path, self.app.toolkit = ROOT, toolkit
        self.objs = {}
        self._add(self.app)
        self.rounds, self.asked = [], []   # methods per round; every call, as sent

    def _add(self, node):
        self.objs[node.key] = node
        for k in node.kids:
            self._add(k)

    def many(self, calls, deadline=None):
        self.rounds.append([c[3] for c in calls])
        self.asked.extend(calls)
        return super().many(calls, deadline)

    def answer(self, dest, path, iface, method, args):
        try:
            if dest == 'org.a11y.atspi.Registry':
                return ([(BUS, ROOT)],)
            node = self.objs.get((dest, path))
            if node is None or 'gone' in node.states:
                raise VANISHED
            asked = {method, (args or (None,))[-1]}
            if asked & node.late:
                return None
            if asked & node.failing:
                raise GLibError('GDBus.Error:org.freedesktop.DBus.Error.Failed: confused')
            return getattr(self, iface.split('.')[-1] + '_' + method)(node, *(args or ()))
        except GLibError as e:
            return e

    @staticmethod
    def _need(have):
        if not have:
            raise GLibError("GDBus.Error:org.freedesktop.DBus.Error.UnknownObject: No such object path")

    def Properties_Get(self, node, iface, prop):
        if iface == 'org.a11y.atspi.Accessible':
            parent = node.parent
            return ({'Name': node.name, 'Description': node.description, 'ChildCount': len(node.kids),
                     'Parent': parent.key if parent else ('', NULL)}[prop],)
        if iface == 'org.a11y.atspi.Text':
            self._need(node.contents is not None)
            count = len(node.contents) if node.chars is None else node.chars
            return ({'CharacterCount': count, 'CaretOffset': node.caret}[prop],)
        if iface == 'org.a11y.atspi.Value':
            self._need(node.value is not None)
            return (node.value,)
        if iface == 'org.a11y.atspi.Application':
            return (node.toolkit,)
        if iface == 'org.a11y.atspi.Action':
            return ({'NActions': len(node.actions)}[prop],)
        raise AssertionError(iface)

    def Accessible_GetRole(self, node):
        return (node.role,)

    def Accessible_GetState(self, node):
        words = [0, 0]
        for name in node.states:
            if name in STATE_BITS:
                bit = STATE_BITS[name]
                words[bit // 32] |= 1 << (bit % 32)
        return (words,)

    def Accessible_GetRelationSet(self, node):
        return ([(kind, [t.key for t in targets]) for kind, targets in node.relations],)

    def Accessible_GetAttributes(self, node):
        return (dict(node.attributes),)

    def Accessible_GetChildren(self, node):
        return ([k.key for k in node.kids],)

    def Component_GetExtents(self, node, coords):
        return (tuple(node.box),)

    def Component_GrabFocus(self, node):
        node.log.append(('grabFocus',))
        if node.takes_focus:
            node.states.add('focused')
        return (True,)

    def Component_GetAccessibleAtPoint(self, node, x, y, coords):
        node.log.append(('getAccessibleAtPoint', x, y))
        if node.points_to is not None:
            self._add(node.points_to)
            return (node.points_to.key,)
        for kid in node.kids:
            kx, ky, kw, kh = kid.box
            if kx <= x < kx + kw and ky <= y < ky + kh:
                return (kid.key,)
        return (('', NULL),)

    def Action_GetActions(self, node):
        # Chromium answers every action's name empty here; GetName(i) still names it.
        return ([('' if node.blank_actions else a, '', '') for a in node.actions],)

    def Action_GetName(self, node, i):
        return (node.actions[i] if 0 <= i < len(node.actions) else '',)

    def Action_DoAction(self, node, i):
        node.log.append(('doAction', i))
        return (True,)

    def Text_GetText(self, node, start, end):
        self._need(node.contents is not None)
        return (node.contents,)

    def Text_GetNSelections(self, node):
        self._need(node.contents is not None)
        return (0 if node.selection is None else 1,)

    def Text_GetSelection(self, node, i):
        return node.selection or (0, 0)

    def Text_SetCaretOffset(self, node, offset):
        node.log.append(('setCaretOffset', offset))
        return (True,)

    def Text_GetRangeExtents(self, node, start, end, coords):
        node.log.append(('getRangeExtents', start, end))
        x, y, w, h = node.box
        return ((x + 10 * start, y, 10 * (end - start), h),)

    def Text_SetSelection(self, node, i, start, end):
        node.log.append(('setSelection', i, start, end))
        return (True,)

    def EditableText_SetTextContents(self, node, text):
        self._need(node.editable is not None and node.editable.set_contents is not None)
        return (node.editable.set_contents(text),)

    def EditableText_DeleteText(self, node, start, end):
        self._need(node.editable is not None)
        node.editable.calls.append(('deleteText', start, end))
        return (True,)

    def EditableText_InsertText(self, node, position, text, length):
        self._need(node.editable is not None)
        node.editable.calls.append(('insertText', position, text, length))
        return (True,)


class Run:
    """Stands in for subprocess.run: answers xdotool's queries, records every command."""
    def __init__(self, geometry=None, title='', on_type=None):
        self.geometry, self.title, self.on_type = geometry, title, on_type
        self.calls = []

    def __call__(self, argv, **kw):
        self.calls.append((list(argv), kw.get('input')))
        out, status = '', 0
        if argv[1] == 'getwindowgeometry' and self.geometry is None:
            status = 1
        elif argv[1] == 'getwindowgeometry':
            x, y, w, h = self.geometry
            out = 'WINDOW=%s\nX=%d\nY=%d\nWIDTH=%d\nHEIGHT=%d\nSCREEN=0\n' % (argv[-1], x, y, w, h)
        elif argv[1] == 'getwindowname':
            out = self.title + '\n'
        elif argv[1] == 'type' and self.on_type:
            self.on_type(kw.get('input'))
        return types.SimpleNamespace(returncode=status, stdout=out)

    def argvs(self, verb):
        return [(argv, data) for argv, data in self.calls if argv[1] == verb]


def adapter(bus, run=None):
    return a11y.AtspiAdapter(bus, run=run or Run(), sleep=lambda s: None, role_name=lambda r: r,
                             state_bits=STATE_BITS)


def ref(node):
    return BUS + node.path


def count_in_flight(bus):
    """Counts the calls sent into each app and not yet answered: the most at once, per bus name
    (and, under 'all', every app's together). Wraps the fake transport, as the app would see it."""
    worst, flying = {}, {}
    call = bus.conn.call

    def counted(dest, path, iface, method, params, reply_type, flags, timeout, cancel, done, i):
        for key in (dest, 'all'):
            flying[key] = flying.get(key, 0) + 1
            worst[key] = max(worst.get(key, 0), flying[key])

        def landed(conn, result, j):
            for key in (dest, 'all'):
                flying[key] -= 1
            done(conn, result, j)
        call(dest, path, iface, method, params, reply_type, flags, timeout, cancel, landed, i)
    bus.conn.call = counted
    return worst


class _SlowContext(_Context):
    """A main context on a fake clock: each reply lands `rtt` seconds after its call was sent,
    and the round's alarm at its deadline, whichever comes first."""

    def __init__(self, clock):
        super().__init__()
        self.clock, self.due = clock, []   # [(when, order, callback)]

    def pending(self):
        return bool(self.ready)

    def iteration(self, may_block):
        if self.ready:
            self.ready.pop(0)()
            return True
        alarms = [s for s in self.sources if not s.destroyed]
        if not may_block or not (self.due or alarms):
            return False
        reply = min(self.due) if self.due else None
        alarm = alarms[0] if alarms else None
        if alarm is not None and (reply is None or reply[0] > alarm.at):
            self.clock[0] = max(self.clock[0], alarm.at)
            if not alarm.callback():
                alarm.destroy()
            return True
        self.due.remove(reply)
        self.clock[0] = max(self.clock[0], reply[0])
        reply[2]()
        return True


def slow(bus, clock, rtt):
    """Gives the fake transport a round trip of `rtt` seconds a call, on the fake clock `clock`."""
    answer = bus.conn.answer
    order = [0]

    def call(dest, path, iface, method, params, reply_type, flags, timeout, cancel, done, i):
        context = _Context.current
        outcome = answer(dest, path, iface, method, params.args if params else None)
        result = (_Result(error=GLibError('Operation was cancelled', IO_ERRORS, CANCELLED)) if outcome is None
                  else _Result(error=outcome) if isinstance(outcome, Exception) else _Result(outcome))
        order[0] += 1
        entry = (clock[0] + rtt, order[0], lambda: done(bus.conn, result, i))
        context.due.append(entry)

        def cancelled():
            if entry in context.due:
                context.due.remove(entry)
                gone = _Result(error=GLibError('Operation was cancelled', IO_ERRORS, CANCELLED))
                context.ready.append(lambda: done(bus.conn, gone, i))
        cancel.waiting.append(cancelled)
    bus.conn.call = call

    class Source(_Source):
        def attach(self, context):
            self.at = clock[0] + self.ms / 1000.0
            super().attach(context)
    bus.GLib = types.SimpleNamespace(Error=GLibError, Variant=FakeGLib.Variant,
                                     MainContext=types.SimpleNamespace(new=lambda: _SlowContext(clock)),
                                     timeout_source_new=Source)


class GioBusTests(unittest.TestCase):
    """The batch itself: what comes back for a call that answered, failed, or never answered."""

    def test_a_call_that_never_answers_is_a_timeout_beside_the_answers(self):
        outcomes = {'Ok': ('yes',), 'Bad': GLibError('GDBus.Error:x.Failed: no'), 'Hang': None}
        bus = fake_gio_bus(lambda dest, path, iface, method, args: outcomes[method])
        ok, bad, hang = bus.many([(BUS, '/a', 'x.Y', m, None, None) for m in ('Ok', 'Bad', 'Hang')])
        self.assertEqual(ok, ('yes',))
        self.assertIs(bad, outcomes['Bad'])
        self.assertIsInstance(hang, TimeoutError)

    def test_a_call_gdbus_timed_out_is_a_timeout(self):
        expired = GLibError('Timeout was reached', IO_ERRORS, TIMED_OUT)
        bus = fake_gio_bus(lambda *call: expired)
        [reply] = bus.many([(BUS, '/a', 'x.Y', 'Slow', None, None)])
        self.assertIsInstance(reply, TimeoutError)

    def test_no_more_than_the_bound_of_calls_into_one_app_are_in_flight_at_once(self):
        # G1: Qt answers each call on its GUI thread; a round of hundreds sent at once queues them all there.
        # The rest wait their turn, first asked first sent, and every one is answered.
        bus = fake_gio_bus(lambda dest, path, iface, method, args: (path,))
        worst = count_in_flight(bus)
        many = a11y.MAX_IN_FLIGHT
        calls = [(BUS, '/%d' % i, 'x.Y', 'Ok', None, None) for i in range(many * 3 + 5)]
        calls += [(':1.9', '/%d' % i, 'x.Y', 'Ok', None, None) for i in range(many + 5)]
        replies = bus.many(calls)
        self.assertEqual(replies, [(c[1],) for c in calls])
        self.assertEqual(worst[BUS], a11y.MAX_IN_FLIGHT)
        self.assertEqual(worst[':1.9'], a11y.MAX_IN_FLIGHT)   # each app its own bound

    def test_calls_still_waiting_their_turn_at_the_deadline_are_timeouts_never_sent(self):
        sent = []

        def answer(dest, path, iface, method, args):
            sent.append(path)
            return None   # never answers
        bus = fake_gio_bus(answer)
        n = a11y.MAX_IN_FLIGHT + 20
        replies = bus.many([(BUS, '/%d' % i, 'x.Y', 'Hang', None, None) for i in range(n)])
        self.assertEqual([type(r) for r in replies], [TimeoutError] * n)
        self.assertEqual(sent, ['/%d' % i for i in range(a11y.MAX_IN_FLIGHT)])


class AdapterTests(unittest.TestCase):
    def field(self, toolkit='GTK', role='text', text='old', takes=True, chars=None):
        node = Node(role, name='Email', states={'editable', 'focusable'}, text=text, chars=chars)
        node.editable = Editable(node, takes)
        self.bus = FakeBus(toolkit, Node('frame', name='Zoom', children=[node]))
        return node

    def ask(self, ad, request):
        return a11y.handle(request, ad)

    def test_element_is_one_record_in_two_round_trips(self):
        node = self.field()
        node.actions = ['SetFocus']
        out = self.ask(adapter(self.bus), {"id": 1, "op": "element", "ref": ref(node)})['element']
        self.assertEqual((out['role'], out['label'], out['value'], out['length']), ('AXTextField', 'Email', 'old', 3))
        self.assertEqual((out['states'], out['actions']), (['editable', 'focusable'], ['SetFocus']))
        self.assertEqual(len(self.bus.rounds), 2)
        self.assertNotIn('GetAll', [m for r in self.bus.rounds for m in r])

    def test_an_editable_element_of_any_role_is_a_text_record_in_two_round_trips(self):
        # Signal's composer: a contenteditable Chromium calls a section.
        node = self.field(toolkit='Chromium', role='section', text='hello')
        node.states |= {'multi line', 'focused'}
        out = self.ask(adapter(self.bus), {"id": 1, "op": "element", "ref": ref(node)})['element']
        self.assertEqual((out['role'], out['value'], out['length'], out['caret']), ('AXTextArea', 'hello', 5, 0))
        self.assertEqual(len(self.bus.rounds), 2)

    def test_children_are_refs_from_one_call(self):
        a, b = Node('button', name='A'), Node('label', name='B')
        frame = Node('frame', children=[a, b])
        bus = FakeBus('Qt', frame)
        out = self.ask(adapter(bus), {"id": 2, "op": "children", "ref": ref(frame)})
        self.assertEqual(out, {"id": 2, "children": [ref(a), ref(b)]})
        self.assertEqual(sum(r.count('GetChildren') for r in bus.rounds), 1)
        self.assertLessEqual(len(bus.rounds), 2)

    def test_an_interface_the_object_lacks_is_not_gone(self):
        button = Node('button', name='Home', actions=['Press'])
        bus = FakeBus('Qt', Node('frame', children=[button]))
        out = self.ask(adapter(bus), {"id": 3, "op": "text", "ref": ref(button), "start": 0, "end": 1})
        self.assertEqual(out, {"id": 3, "text": None})
        self.assertEqual(self.ask(adapter(bus), {"id": 4, "op": "press", "ref": ref(button)}), {"id": 4, "ok": True})
        self.assertIn(('doAction', 0), button.log)

    def test_a_press_performs_what_activates_never_a_generic_action(self):
        # Chromium lists clickAncestor and showContextMenu on every node; what activates may follow.
        opens = Node('link', name='Docs', actions=['showContextMenu', 'clickAncestor', 'open'])
        inside = Node('static', name='Chat', actions=['showContextMenu', 'clickAncestor'])
        box = Node('check box', name='Mute', actions=['showContextMenu', 'clickAncestor', 'check'])
        tab = Node('page tab', name='Chats', actions=['clickAncestor', 'select'])
        bus = FakeBus('Chromium', Node('frame', children=[opens, inside, box, tab]))
        for node, index in ((opens, 2), (inside, 1), (box, 2), (tab, 1)):
            self.assertEqual(self.ask(adapter(bus), {"id": 5, "op": "press", "ref": ref(node)}), {"id": 5, "ok": True})
            self.assertEqual([e for e in node.log if e[0] == 'doAction'], [('doAction', index)])

    def chromium_buttons(self):
        """Signal's chat buttons as live: GetActions names every action '', GetName(i) names it."""
        chat = Node('button', name='Chat', states={'showing'}, actions=['press', 'showContextMenu', 'clickAncestor'])
        menu = Node('button', name='Menu', states={'showing'}, actions=['showContextMenu', 'press'])
        inside = Node('static', name='Chat', states={'showing'}, actions=['showContextMenu', 'clickAncestor'])
        mute = Node('static', states={'showing'}, actions=['', 'showContextMenu'])   # one GetName can't name
        for node in (chat, menu, inside, mute):
            node.blank_actions = True
        frame = Node('frame', name='Signal', states={'showing', 'active'}, children=[chat, menu, inside, mute])
        return FakeBus('Chromium', frame), frame, chat, menu, inside, mute

    def test_actions_chromium_leaves_unnamed_are_named_one_by_one(self):
        bus, frame, chat, menu, inside, mute = self.chromium_buttons()
        out = self.ask(adapter(bus), {"id": 1, "op": "element", "ref": ref(chat)})['element']
        self.assertEqual(out['actions'], ['press', 'showContextMenu', 'clickAncestor'])
        self.assertEqual(len(bus.rounds), 2)
        self.assertEqual(bus.rounds[1].count('GetName'), 3)   # in one round
        # Review4 M5: GetActions lists one entry an action, so NActions says nothing more.
        self.assertNotIn(('org.a11y.atspi.Action', 'NActions'), [c[5] for c in bus.asked])
        out = self.ask(adapter(bus), {"id": 2, "op": "element", "ref": ref(mute)})['element']
        self.assertEqual(out['actions'], ['showContextMenu'])   # never an empty name
        # A walk names them in its own rounds: one more round at most, for the deepest level.
        bus.rounds.clear()
        out = self.ask(adapter(bus), {"id": 3, "op": "subtree", "ref": ref(frame), "limit": 100})
        by = {r['ref']: r['actions'] for r in out['records']}
        self.assertEqual((by[ref(chat)], by[ref(menu)], by[ref(inside)]),
                         (['press', 'showContextMenu', 'clickAncestor'], ['showContextMenu', 'press'],
                          ['showContextMenu', 'clickAncestor']))
        self.assertNotIn('', [a for r in out['records'] for a in r['actions']])
        self.assertLessEqual(len(bus.rounds), 3)

    def test_a_press_names_chromiums_unnamed_actions_and_performs_the_press(self):
        bus, frame, chat, menu, inside, mute = self.chromium_buttons()
        for node, index in ((chat, 0), (menu, 1), (inside, 1)):
            self.assertEqual(self.ask(adapter(bus), {"id": 5, "op": "press", "ref": ref(node)}), {"id": 5, "ok": True})
            self.assertEqual([e for e in node.log if e[0] == 'doAction'], [('doAction', index)])
        # A press never falls on the context menu, whatever else is unnamed.
        self.ask(adapter(bus), {"id": 6, "op": "press", "ref": ref(mute)})
        self.assertNotIn(('doAction', 1), mute.log)

    def test_a_defunct_or_vanished_object_is_gone(self):
        node = self.field()
        node.states.add('defunct')
        self.assertEqual(self.ask(adapter(self.bus), {"id": 9, "op": "element", "ref": ref(node)}),
                         {"id": 9, "gone": True})
        node.states = {'gone'}
        self.assertEqual(self.ask(adapter(self.bus), {"id": 10, "op": "children", "ref": ref(node)}),
                         {"id": 10, "gone": True})
        self.assertEqual(self.ask(adapter(self.bus), {"id": 11, "op": "element", "ref": "nonsense"}),
                         {"id": 11, "gone": True})

    def test_focus_chain_overlaps_its_round_trips(self):
        field = Node('text', name='Search', states={'focused', 'showing'}, text='abc')
        filler = Node('filler', name='box', children=[field])
        frame = Node('frame', name='Zoom', states={'active', 'showing'}, extents=(0, 0, 50, 50), children=[filler])
        bus = FakeBus('Qt', frame)
        ad = adapter(bus)
        ad.note_focus(field.key)
        out = self.ask(ad, {"id": 1, "op": "focus"})
        self.assertEqual((out['element']['label'], out['element']['value']), ('Search', 'abc'))
        self.assertEqual(out['ancestors'], [
            {'ref': ref(filler), 'role': 'AXGroup', 'subrole': None, 'label': 'box', 'extents': [0, 0, 10, 10]},
            {'ref': ref(frame), 'role': 'AXGroup', 'subrole': None, 'label': 'Zoom', 'extents': [0, 0, 50, 50]}])
        # the field; its text with the filler; the frame. Not one round per question asked.
        self.assertEqual(len(bus.rounds), 3)

    def test_a_deeply_nested_focus_reaches_its_window(self):
        field = Node('entry', name='Reply', states={'focused', 'showing'}, text='')
        inner = field
        for _ in range(100):   # a web page's divs
            inner = Node('section', children=[inner])
        frame = Node('frame', name='Signal', states={'active', 'showing'}, children=[inner])
        ad = adapter(FakeBus('Qt', frame))
        ad.note_focus(field.key)
        out = self.ask(ad, {"id": 1, "op": "focus"})
        self.assertEqual(len(out['ancestors']), 101)
        self.assertEqual(out['ancestors'][-1]['ref'], ref(frame))

    def test_an_ancestry_that_loops_ends(self):
        field = Node('entry', name='Reply', states={'focused', 'showing'}, text='')
        a = Node('section', children=[field])
        b = Node('section', children=[a])
        frame = Node('frame', states={'active', 'showing'}, children=[b])
        bus = FakeBus('Qt', frame)
        b.parent = a   # an app's bug: each is the other's parent
        ad = adapter(bus)
        ad.note_focus(field.key)
        out = self.ask(ad, {"id": 1, "op": "focus"})
        self.assertEqual([x['ref'] for x in out['ancestors']], [ref(a), ref(b)])
        self.assertLess(len(bus.rounds), 10)

    def test_a_very_deep_ancestry_stops_at_the_question_deadline(self):
        # Each level is a round trip on the service's loop: past the deadline, what is known is the
        # answer, so the viewer is told something before it gives up waiting.
        field = Node('entry', name='Reply', states={'focused', 'showing'}, text='')
        inner = field
        for _ in range(600):
            inner = Node('section', children=[inner])
        frame = Node('frame', states={'active', 'showing'}, children=[inner])
        bus = FakeBus('Qt', frame)
        ad = adapter(bus)
        ad.clock = lambda: len(bus.rounds) * 0.010   # each round trip takes 10 ms
        ad.note_focus(field.key)
        out = self.ask(ad, {"id": 1, "op": "focus"})
        self.assertEqual(out['element']['ref'], ref(field))
        self.assertLessEqual(len(bus.rounds), a11y.QUESTION_DEADLINE / 0.010 + 2)

    def test_a_very_deep_hit_stops_at_the_question_deadline(self):
        inner = Node('button', name='Home', states={'showing'})
        for _ in range(600):
            inner = Node('section', states={'showing'}, children=[inner])
        frame = Node('frame', name='Zoom', states={'showing'}, extents=(0, 0, 100, 100), children=[inner])
        bus = FakeBus('Qt', frame)
        ad = adapter(bus, Run(geometry=(0, 0, 100, 100), title='Zoom'))
        self.ask(ad, {"id": 1, "op": "window", "xid": 5})
        bus.rounds.clear()
        ad.clock = lambda: len(bus.rounds) * 0.010
        out = self.ask(ad, {"id": 2, "op": "hit", "xid": 5, "x": 5.0, "y": 5.0})
        self.assertEqual(out['element']['role'], 'AXGroup')
        self.assertLessEqual(len(bus.rounds), a11y.QUESTION_DEADLINE / 0.010 + 2)

    def test_hit_fetches_the_whole_chain_at_once(self):
        button = Node('button', name='Home', extents=(10, 10, 20, 20))
        filler = Node('filler', extents=(0, 0, 40, 40), children=[button])
        frame = Node('frame', name='Zoom', extents=(0, 0, 100, 100), children=[filler])
        bus = FakeBus('Qt', frame)
        ad = adapter(bus, Run(geometry=(0, 0, 100, 100), title='Zoom'))
        self.ask(ad, {"id": 1, "op": "window", "xid": 5})
        bus.rounds.clear()
        out = self.ask(ad, {"id": 2, "op": "hit", "xid": 5, "x": 15.0, "y": 15.0})
        self.assertEqual(out['element']['label'], 'Home')
        self.assertEqual([a['ref'] for a in out['ancestors']], [ref(filler), ref(frame)])
        # each step down asks for the element's record with it: frame, filler, button
        self.assertEqual(len(bus.rounds), 3)
        self.assertEqual(self.ask(ad, {"id": 3, "op": "hit", "xid": 5, "x": 500.0, "y": 15.0}),
                         {"id": 3, "element": None, "ancestors": []})

    def test_a_hit_through_children_that_loop_ends(self):
        # An app's bug: a panel lists its own ancestor, which covers the point, among its children,
        # and the window points astray, so the hit is found through children.
        inner = Node('panel', states={'showing'}, extents=(0, 0, 100, 100))
        outer = Node('panel', states={'showing'}, extents=(0, 0, 100, 100), children=[inner])
        frame = Node('frame', name='Zoom', states={'showing'}, extents=(0, 0, 100, 100), children=[outer])
        frame.points_to = Node('panel', states={'showing'}, extents=(0, 0, 100, 100))
        bus = FakeBus('Qt', frame)
        inner.kids = [outer]
        ad = adapter(bus, Run(geometry=(0, 0, 100, 100), title='Zoom'))
        self.ask(ad, {"id": 1, "op": "window", "xid": 5})
        bus.rounds.clear()
        out = self.ask(ad, {"id": 2, "op": "hit", "xid": 5, "x": 15.0, "y": 15.0})
        self.assertIn(out['element']['ref'], (ref(outer), ref(inner)))
        self.assertLess(len(bus.rounds), 10)

    def test_hit_descends_by_extents_when_the_app_points_outside_its_tree(self):
        # Electron (Signal): the frame answers GetAccessibleAtPoint with an empty panel that is not
        # its child, so following it ends at the whole window. Its real children say where things are.
        search = Node('entry', name='Search', states={'editable', 'showing'}, extents=(16, 50, 299, 28), text='')
        chats = Node('button', name='Chat with Joel', states={'showing'}, extents=(11, 88, 357, 72))
        section = Node('section', states={'showing'}, extents=(0, 0, 380, 683), children=[search, chats])
        doc = Node('document web', name='Signal', states={'showing'}, extents=(0, 0, 1032, 683), children=[section])
        # Over the page lies an empty panel, and beside it one with no size, as in Signal.
        holder = Node('panel', states={'showing'}, extents=(0, 0, 1032, 683),
                      children=[Node('panel', extents=(0, 0, 0, 0)), doc])
        overlay = Node('panel', states={'showing'}, extents=(0, 0, 1032, 683))
        panel = Node('panel', states={'showing'}, extents=(0, 0, 1032, 683), children=[holder, overlay])
        frame = Node('frame', name='Signal', states={'showing', 'active'}, extents=(0, 0, 1032, 683),
                     children=[panel])
        frame.points_to = Node('panel', states={'showing'}, extents=(0, 0, 1032, 683))
        ad = adapter(FakeBus('Chromium', frame), Run(geometry=(0, 0, 1032, 683), title='Signal'))
        self.ask(ad, {"id": 1, "op": "window", "xid": 5})
        out = self.ask(ad, {"id": 2, "op": "hit", "xid": 5, "x": 165.0, "y": 64.0})
        self.assertEqual((out['element']['role'], out['element']['label']), ('AXTextField', 'Search'))
        self.assertEqual([a['ref'] for a in out['ancestors']],
                         [ref(section), ref(doc), ref(holder), ref(panel), ref(frame)])
        # Inside the page, the app answers points again: from the document down, it is asked, which
        # takes a step or two rather than a level of children at a time.
        self.assertIn(('getAccessibleAtPoint', 165, 64), doc.log)
        # ...and the page is remembered, so the next hit test starts there, with no levels to search.
        bus = ad.bus
        bus.rounds.clear()
        out = self.ask(ad, {"id": 3, "op": "hit", "xid": 5, "x": 100.0, "y": 120.0})
        self.assertEqual(out['element']['label'], 'Chat with Joel')
        self.assertNotIn('GetChildren', [m for r in bus.rounds for m in r])
        # A remembered page that is no longer showing (a background tab) doesn't answer hits.
        doc.states.discard('showing')
        bus.rounds.clear()
        self.ask(ad, {"id": 5, "op": "hit", "xid": 5, "x": 165.0, "y": 64.0})
        self.assertIn('GetChildren', [m for r in bus.rounds for m in r])   # searched afresh
        # A point on nothing in particular is the deepest container there, not the stray panel.
        out = self.ask(ad, {"id": 4, "op": "hit", "xid": 5, "x": 700.0, "y": 300.0})
        self.assertEqual(out['element']['ref'], ref(doc))

    def test_a_window_asked_again_is_its_remembered_match_without_running_xdotool(self):
        # Matching runs xdotool (tens of ms under load): an answer the viewer gave up waiting for
        # must still make the next ask quick.
        frame = Node('frame', name='Zoom', states={'active'}, extents=(0, 0, 100, 100))
        bus = FakeBus('Qt', frame)
        run = Run(geometry=(0, 0, 100, 100), title='Zoom')
        ad = adapter(bus, run)
        self.assertEqual(self.ask(ad, {"id": 1, "op": "window", "xid": 5})['ref'], ref(frame))
        run.calls.clear()
        self.assertEqual(self.ask(ad, {"id": 2, "op": "window", "xid": 5})['ref'], ref(frame))
        self.assertEqual(run.calls, [])
        # a remembered window that has closed is matched afresh
        frame.states.add('defunct')
        again = Node('frame', name='Zoom', states={'active'}, extents=(0, 0, 100, 100))
        bus.app.kids.append(again)
        again.parent = bus.app
        bus._add(again)
        self.assertEqual(self.ask(ad, {"id": 3, "op": "window", "xid": 5})['ref'], ref(again))
        self.assertTrue(run.argvs('getwindowgeometry'))

    def test_window_for_unknown_xid_is_null(self):
        bus = FakeBus('Qt', Node('frame', name='Zoom Workplace', extents=(100, 100, 800, 600)))
        run = Run(geometry=(300, 300, 640, 480), title='Zoom Workplace')
        self.assertEqual(self.ask(adapter(bus, run), {"id": 1, "op": "window", "xid": 77}),
                         {"id": 1, "ref": None})
        self.assertEqual(self.ask(adapter(bus, Run()), {"id": 2, "op": "window", "xid": 78}),
                         {"id": 2, "ref": None})

    def test_window_matches_extents_and_title_preferring_the_active_one(self):
        other = Node('frame', name='Zoom Workplace', extents=(0, 0, 240, 65))
        idle = Node('frame', name='Zoom Workplace', extents=(3481, 1686, 1230, 723))
        active = Node('frame', name='Zoom Workplace', states={'active'}, extents=(3482, 1687, 1230, 722))
        retitled = Node('dialog', name='Settings', extents=(3481, 1686, 1230, 723))
        bus = FakeBus('Qt', other, idle, retitled, active)
        run = Run(geometry=(3481, 1686, 1230, 723), title='Zoom Workplace')
        out = self.ask(adapter(bus, run), {"id": 1, "op": "window", "xid": 0x600015})
        self.assertEqual(out['ref'], ref(active))
        self.assertEqual(out['element']['role'], 'AXGroup')
        self.assertEqual(run.argvs('getwindowgeometry')[0][0][-1], str(0x600015))

    def test_a_window_in_device_independent_pixels_matches_and_answers_in_x_pixels(self):
        # Qt at 100 dpi (a device pixel ratio of 100/96) reports extents in its own logical pixels.
        button = Node('button', name='Home', extents=(1788, 1024, 69, 54))
        frame = Node('frame', name='Zoom Workplace', states={'active'}, extents=(1782, 975, 1181, 694),
                     children=[button])
        ad = adapter(FakeBus('Qt', frame), Run(geometry=(1856, 1016, 1230, 723), title='Zoom Workplace'))
        out = self.ask(ad, {"id": 1, "op": "window", "xid": 5})
        self.assertEqual(out['ref'], ref(frame))
        for got, want in zip(out['element']['extents'], (1856, 1016, 1230, 723)):
            self.assertAlmostEqual(got, want, delta=1)
        hit = self.ask(ad, {"id": 2, "op": "hit", "xid": 5, "x": 1870.0, "y": 1080.0})
        self.assertEqual(hit['element']['label'], 'Home')
        self.assertIn(('getAccessibleAtPoint', 1795, 1037), frame.log)
        for got, want in zip(hit['element']['extents'], (1862, 1066, 72, 56)):
            self.assertAlmostEqual(got, want, delta=1)

    def test_a_window_at_its_own_scale_beats_a_proportional_twin(self):
        twin = Node('frame', name='Zoom', states={'active'}, extents=(100, 100, 800, 600))
        exact = Node('frame', name='Zoom', extents=(200, 200, 1600, 1200))
        ad = adapter(FakeBus('Qt', twin, exact), Run(geometry=(200, 200, 1600, 1200), title='Zoom'))
        self.assertEqual(self.ask(ad, {"id": 1, "op": "window", "xid": 5})['ref'], ref(exact))

    def test_popup_window_matches_menu_by_extents(self):
        # A dropdown's menu sits under the main frame, not at the top; a closed one keeps stale
        # extents but isn't showing. A popup's X window has no title to match.
        closed = Node('menu', name='File', extents=(120, 140, 200, 300))
        menu = Node('menu', name='Edit', states={'showing'}, extents=(120, 140, 200, 300),
                    children=[Node('menu item', name='Copy', states={'showing'}, extents=(120, 140, 200, 20))])
        bar = Node('menu bar', states={'showing'}, extents=(100, 100, 800, 20), children=[closed, menu])
        frame = Node('frame', name='Thunderbird', states={'active', 'showing'}, extents=(100, 100, 800, 600),
                     children=[bar])
        bus = FakeBus('GTK', frame)
        ad = adapter(bus, Run(geometry=(120, 140, 200, 300), title=''))
        out = self.ask(ad, {"id": 1, "op": "window", "xid": 9, "popup": True})
        self.assertEqual(out['ref'], ref(menu))
        self.assertEqual(out['element']['label'], 'Edit')
        self.assertNotIn('GetAll', [m for r in bus.rounds for m in r])
        # hit tests in the popup descend from the menu it was matched to
        hit = self.ask(ad, {"id": 2, "op": "hit", "xid": 9, "x": 130.0, "y": 145.0})
        self.assertEqual(hit['element']['label'], 'Copy')
        # without the flag, the popup's X window is no top-level frame
        self.assertEqual(self.ask(ad, {"id": 3, "op": "window", "xid": 9}), {"id": 3, "ref": None})

    def test_a_popup_asked_again_is_its_remembered_menu_while_that_still_lines_up(self):
        menu = Node('menu', name='Edit', states={'showing'}, extents=(120, 140, 200, 300))
        frame = Node('frame', name='Thunderbird', states={'active', 'showing'}, extents=(100, 100, 800, 600),
                     children=[Node('menu bar', states={'showing'}, extents=(100, 100, 800, 20), children=[menu])])
        bus = FakeBus('GTK', frame)
        run = Run(geometry=(120, 140, 200, 300), title='')
        ad = adapter(bus, run)
        self.assertEqual(self.ask(ad, {"id": 1, "op": "window", "xid": 9, "popup": True})['ref'], ref(menu))
        bus.rounds.clear()
        run.calls.clear()
        self.assertEqual(self.ask(ad, {"id": 2, "op": "window", "xid": 9, "popup": True})['ref'], ref(menu))
        self.assertNotIn('GetChildren', [m for r in bus.rounds for m in r])
        self.assertEqual([argv[1] for argv, _ in run.calls], ['getwindowgeometry'])
        # once it no longer lines up (closed, or the X window moved), it is searched for afresh
        run.geometry = (500, 140, 200, 300)
        self.assertEqual(self.ask(ad, {"id": 3, "op": "window", "xid": 9, "popup": True}), {"id": 3, "ref": None})
        run.geometry = (120, 140, 200, 300)
        self.assertEqual(self.ask(ad, {"id": 4, "op": "window", "xid": 9, "popup": True})['ref'], ref(menu))
        menu.states.discard('showing')
        self.assertEqual(self.ask(ad, {"id": 5, "op": "window", "xid": 9, "popup": True}), {"id": 5, "ref": None})

    def test_popup_window_at_the_apps_scale_matches_a_top_level_popup_menu(self):
        # Qt at a device pixel ratio of 100/96: the main window teaches the scale.
        frame = Node('frame', name='Zoom', states={'active', 'showing'}, extents=(1782, 975, 1181, 694))
        twin = Node('list', states={'showing'}, extents=(938, 521, 100, 50))   # it, at a scale of 2
        menu = Node('popup menu', states={'showing'}, extents=(1800, 1000, 192, 96))
        bus = FakeBus('Qt', frame, twin, menu)
        run = Run(geometry=(1856, 1016, 1230, 723), title='Zoom')
        ad = adapter(bus, run)
        self.assertEqual(self.ask(ad, {"id": 1, "op": "window", "xid": 5})['ref'], ref(frame))
        run.geometry, run.title = (1875, 1042, 200, 100), ''
        self.assertEqual(self.ask(ad, {"id": 2, "op": "window", "xid": 6, "popup": True})['ref'], ref(menu))

    def test_a_popup_with_no_matching_object_is_null_not_a_guess(self):
        frame = Node('frame', name='Zoom', states={'active', 'showing'}, extents=(0, 0, 800, 600),
                     children=[Node('list', states={'showing'}, extents=(10, 10, 100, 200))])
        ad = adapter(FakeBus('Qt', frame), Run(geometry=(40, 60, 300, 120), title=''))
        self.assertEqual(self.ask(ad, {"id": 1, "op": "window", "xid": 7, "popup": True}),
                         {"id": 1, "ref": None})

    def test_a_late_popup_search_is_a_timeout(self):
        menu = Node('menu', states={'showing'}, extents=(120, 140, 200, 300))
        frame = Node('frame', states={'showing'}, extents=(0, 0, 800, 600), children=[menu])
        menu.late.add('GetExtents')
        ad = adapter(FakeBus('Qt', frame), Run(geometry=(120, 140, 200, 300), title=''))
        self.assertEqual(self.ask(ad, {"id": 1, "op": "window", "xid": 7, "popup": True}),
                         {"id": 1, "late": True})

    def test_set_value_falls_back_to_typing_when_read_back_differs(self):
        node = self.field(takes=False)

        def typed(data):
            node.contents = data.decode('utf-8')
        run = Run(on_type=typed)
        out = self.ask(adapter(self.bus, run), {"id": 4, "op": "set_value", "ref": ref(node), "text": "me@example.com"})
        self.assertEqual(out, {"id": 4, "ok": True, "typed": True})
        self.assertEqual(node.editable.calls, [('setTextContents', 'me@example.com')])
        self.assertIn(('grabFocus',), node.log)
        [(argv, data)] = run.argvs('type')
        self.assertEqual(argv, ['xdotool', 'type', '--clearmodifiers', '--delay', '0', '--file', '-'])
        self.assertEqual(data, b'me@example.com')
        self.assertIn(('setSelection', 0, 0, 3), node.log)

    def test_set_value_types_for_measured_toolkits_even_if_read_back_matches(self):
        # Measured: Chromium (Signal), Gecko (Thunderbird) and Qt (Zoom's QML fields) don't tell
        # the app about a direct write, even when it reads back.
        for toolkit in ('Chromium', 'Gecko', 'Qt'):
            node = self.field(toolkit=toolkit, role='entry')

            def typed(data, node=node):
                node.contents = data.decode('utf-8')
            run = Run(on_type=typed)
            out = self.ask(adapter(self.bus, run), {"id": 5, "op": "set_value", "ref": ref(node), "text": "hi"})
            self.assertEqual(out, {"id": 5, "ok": True, "typed": True}, toolkit)
            self.assertEqual(len(run.argvs('type')), 1, toolkit)

    def test_set_value_that_takes_directly_does_not_type(self):
        node = self.field()
        run = Run()
        out = self.ask(adapter(self.bus, run), {"id": 6, "op": "set_value", "ref": ref(node), "text": "hi"})
        self.assertEqual(out, {"id": 6, "ok": True, "typed": False})
        self.assertEqual(run.calls, [])

    def test_typing_that_never_lands_answers_failure(self):
        node = self.field(takes=False)
        out = self.ask(adapter(self.bus), {"id": 7, "op": "set_value", "ref": ref(node), "text": "hi"})
        self.assertEqual(out, {"id": 7, "ok": False, "typed": True})

    def test_typing_never_starts_unless_the_field_has_focus(self):
        # Focus that stays in the composer must not get the search text (or a password) typed in.
        node = self.field(takes=False)
        node.takes_focus = False
        run = Run()
        out = self.ask(adapter(self.bus, run), {"id": 9, "op": "set_value", "ref": ref(node), "text": "hi"})
        self.assertEqual(out, {"id": 9, "ok": False, "typed": True})
        self.assertIn(('grabFocus',), node.log)
        self.assertEqual(run.argvs('type') + run.argvs('key'), [])

    def test_password_set_value_compares_count_only(self):
        node = self.field(role='password text', text='•••', chars=3)

        def wrote(text):
            node.editable.calls.append(('setTextContents', text))
            node.contents, node.chars = '•' * len(text), len(text)
            return True
        node.editable.set_contents = wrote
        run = Run()
        out = self.ask(adapter(self.bus, run), {"id": 8, "op": "set_value", "ref": ref(node), "text": "hunter22"})
        self.assertEqual(out, {"id": 8, "ok": True, "typed": False})
        self.assertEqual(run.calls, [])

    def test_qt_insert_length_is_utf16(self):
        node = self.field(toolkit='Qt')
        node.editable.set_contents = None   # no direct write: delete, then insert
        adapter(self.bus).resolve(ref(node)).set_value('a😀b')
        self.assertIn(('deleteText', 0, 3), node.editable.calls)
        self.assertIn(('insertText', 0, 'a😀b', 4), node.editable.calls)
        node2 = self.field(toolkit='GAIL')
        node2.editable.set_contents = None
        adapter(self.bus).resolve(ref(node2)).set_value('a😀b')
        self.assertIn(('insertText', 0, 'a😀b', 3), node2.editable.calls)

    def test_a_late_role_never_lets_a_password_out(self):
        node = self.field(role='password text', text='hunter22')
        node.late.add('GetRole')
        out = self.ask(adapter(self.bus), {"id": 1, "op": "text", "ref": ref(node), "start": 0, "end": 8})
        self.assertEqual(out, {"id": 1, "late": True})
        node.late.clear()
        node.failing.add('GetRole')   # a role that can't be read is not a role that may be read
        for op in ({"op": "text", "start": 0, "end": 8}, {"op": "line", "offset": 0}):
            out = self.ask(adapter(self.bus), dict(op, id=2, ref=ref(node)))
            self.assertNotIn('hunter22', json.dumps(out))
            self.assertIsNone(out.get('text', out.get('start')))
        self.assertIsNone(adapter(self.bus).resolve(ref(node)).text())

    def test_a_late_answer_is_a_timeout_not_a_made_up_record(self):
        node = self.field()
        node.late.add('GetState')
        self.assertEqual(self.ask(adapter(self.bus), {"id": 1, "op": "element", "ref": ref(node)}),
                         {"id": 1, "late": True})
        node.late, node.parent.late = set(), {'GetChildren'}
        self.assertEqual(self.ask(adapter(self.bus), {"id": 2, "op": "children", "ref": ref(node.parent)}),
                         {"id": 2, "late": True})
        frame = node.parent
        frame.late, frame.box, frame.name = {'GetExtents'}, (0, 0, 100, 100), 'Zoom'
        run = Run(geometry=(0, 0, 100, 100), title='Zoom')
        self.assertEqual(self.ask(adapter(self.bus, run), {"id": 3, "op": "window", "xid": 5}),
                         {"id": 3, "late": True})

    def test_late_text_answers_are_timeouts_not_defaults(self):
        # (0, 0, 0, 0) as a range's bounds would send Zoom's magnifier to the window's corner.
        node = self.field()
        node.late.update({'GetRangeExtents', 'GetOffsetAtPoint'})
        for op in ({"op": "range_extents", "start": 0, "end": 1}, {"op": "offset_at", "x": 1, "y": 1}):
            self.assertEqual(self.ask(adapter(self.bus), dict(op, id=1, ref=ref(node))),
                             {"id": 1, "late": True}, op['op'])
        label = self.field(role='label', text='Hello')
        label.late.add('GetText')
        self.assertEqual(self.ask(adapter(self.bus), {"id": 2, "op": "text", "ref": ref(label),
                                                      "start": 0, "end": 5}),
                         {"id": 2, "late": True})

    def test_a_late_character_count_is_a_timeout_not_an_empty_field(self):
        node = self.field(takes=False)
        node.late.add('CharacterCount')
        run = Run()
        self.assertEqual(self.ask(adapter(self.bus, run), {"id": 1, "op": "set_value", "ref": ref(node),
                                                           "text": "hi"}),
                         {"id": 1, "late": True})
        self.assertEqual(run.argvs('type'), [])

    def test_a_late_toolkit_is_asked_again_and_types_meanwhile(self):
        node = self.field(toolkit='GTK')
        self.bus.app.late.add('ToolkitName')

        def typed(data):
            node.contents = data.decode('utf-8')
        ad = adapter(self.bus, Run(on_type=typed))
        # unknown toolkit: the direct write may have gone unnoticed by the app, so type it too
        self.assertEqual(self.ask(ad, {"id": 1, "op": "set_value", "ref": ref(node), "text": "a"}),
                         {"id": 1, "ok": True, "typed": True})
        self.bus.app.late.clear()
        self.assertEqual(self.ask(ad, {"id": 2, "op": "set_value", "ref": ref(node), "text": "b"}),
                         {"id": 2, "ok": True, "typed": False})

    def test_focus_is_found_in_the_active_window_when_no_event_has_said(self):
        hidden = Node('entry', name='Hidden', states={'focused'})
        shown = Node('entry', name='Search', states={'focused', 'showing'})
        bus = FakeBus('Qt', Node('frame', children=[hidden]),
                      Node('frame', states={'active'}, children=[Node('filler', states={'showing'}, children=[shown])]))
        out = self.ask(adapter(bus), {"id": 11, "op": "focus"})
        self.assertEqual(out['element']['label'], 'Search')

    def test_no_active_window_means_no_focus(self):
        bus = FakeBus('Qt', Node('frame', children=[Node('entry', states={'focused', 'showing'})]))
        self.assertIsNone(self.ask(adapter(bus), {"id": 12, "op": "focus"})['element'])


class WindowKeyTests(unittest.TestCase):
    def test_window_key_reads_the_apps_windows_in_two_round_trips(self):
        first = Node('frame', name='Inbox', states={'showing'})
        dialog = Node('dialog', name='Prefs', states={'showing'})
        hidden = Node('frame', name='Hidden')
        second = Node('frame', name='Compose', states={'showing'})
        bus = FakeBus('Qt', first, dialog, hidden, second)
        ad = adapter(bus)
        self.assertEqual(a11y.window_key(ad, a11y.Element(ad, second.key, parent=False)), 'frame#1')
        self.assertEqual(len(bus.rounds), 2)

    def test_showing_windows_are_the_showing_frames_dialogs_and_windows(self):
        first = Node('frame', name='Sign In', states={'showing'})
        dialog = Node('dialog', name='Welcome', states={'showing'})
        hidden = Node('frame', name='Hidden')
        tip = Node('tool tip', name='Hint', states={'showing'})
        bus = FakeBus('Qt', first, dialog, hidden, tip)
        ad = adapter(bus)
        self.assertEqual([w.key for w in ad.showing_windows()], [first.key, dialog.key])


class BatchTests(unittest.TestCase):
    """subtree and extents: many elements, a round trip per level of the tree."""

    def tree(self, leaf_role='button'):
        self.leaves = [Node(leaf_role, name='L%d' % i, states={'showing'}, text='leaf' if leaf_role == 'label' else None)
                       for i in range(2)]
        self.unseen = Node('button', name='Unseen')   # under a hidden panel: never asked about
        self.hidden = Node('panel', children=[self.unseen])
        self.panel = Node('panel', states={'showing'}, children=self.leaves)
        self.frame = Node('frame', name='Zoom', states={'showing', 'active'}, children=[self.panel, self.hidden])
        self.bus = FakeBus('Qt', self.frame)
        return adapter(self.bus)

    def ask(self, ad, **request):
        return a11y.handle(dict(request, id=1), ad)

    def test_subtree_one_round_per_level(self):
        out = self.ask(self.tree(), op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual([r['label'] for r in out['records']], ['Zoom', '', 'L0', 'L1'])
        self.assertEqual(out['records'][0]['children'], [ref(self.panel), ref(self.hidden)])
        self.assertEqual(out['records'][0]['parent'], None)
        self.assertEqual(out['records'][2]['parent'], ref(self.panel))
        self.assertLessEqual(len(self.bus.rounds), 3)   # depth 3
        asked = [m for r in self.bus.rounds for m in r]
        self.assertNotIn('GetAll', asked)
        self.assertEqual(asked.count('GetChildren'), 5)   # frame, both panels, the two leaves
        self.assertFalse(any(self.unseen.path in str(r) for r in self.bus.rounds))

    def test_subtree_list_items_are_rows_of_their_list_in_the_same_rounds(self):
        items = [Node('list item', name='Chat %d' % i, states={'showing'}) for i in range(2)]
        listed = Node('list', states={'showing'}, children=items)
        loose = Node('list item', name='Loose', states={'showing'})
        frame = Node('frame', name='Signal', states={'showing', 'active'}, children=[listed, loose])
        bus = FakeBus('Chromium', frame)
        out = self.ask(adapter(bus), op='subtree', ref=ref(frame), limit=100)
        roles = {r['label']: r['role'] for r in out['records']}
        self.assertEqual((roles['Chat 0'], roles['Chat 1'], roles['Loose']), ('AXRow', 'AXRow', 'AXGroup'))
        self.assertLessEqual(len(bus.rounds), 3)   # as for any tree that deep
        # Asked alone, its list isn't known: a group, without asking for the list; the walk says row.
        rounds = len(bus.rounds)
        one = self.ask(adapter(bus), op='element', ref=ref(items[0]))['element']
        self.assertEqual(one['role'], 'AXGroup')
        self.assertLessEqual(len(bus.rounds) - rounds, 2)
        self.assertFalse(any(listed.path in str(c) for c in bus.asked[-sum(len(r) for r in bus.rounds[rounds:]):]))

    def test_subtree_editable_element_carries_its_text(self):
        composer = Node('section', name='', states={'showing', 'editable'}, text='draft')
        frame = Node('frame', name='Signal', states={'showing', 'active'}, children=[composer])
        bus = FakeBus('Chromium', frame)
        out = self.ask(adapter(bus), op='subtree', ref=ref(frame), limit=100)
        r = out['records'][1]
        self.assertEqual((r['role'], r['value'], r['length']), ('AXTextField', 'draft', 5))
        self.assertLessEqual(len(bus.rounds), 3)

    def test_subtree_only_an_editable_root_is_text(self):
        # Signal's composer and Thunderbird's compose body: everything inside is editable too.
        para = Node('paragraph', states={'showing', 'editable'}, text='draft site')
        link = Node('link', name='site', states={'showing', 'editable'}, text='site', actions=['jump'])
        para.kids = [link]
        link.parent = para
        composer = Node('section', states={'showing', 'editable', 'focusable', 'multi line'}, text='draft site',
                        children=[para])
        frame = Node('frame', name='Signal', states={'showing', 'active'}, children=[composer])
        bus = FakeBus('Chromium', frame)
        out = self.ask(adapter(bus), op='subtree', ref=ref(frame), limit=100)
        by = {r['ref']: r for r in out['records']}
        self.assertEqual((by[ref(composer)]['role'], by[ref(composer)]['value']), ('AXTextArea', 'draft site'))
        self.assertEqual((by[ref(para)]['role'], by[ref(para)]['value'], by[ref(para)]['length']), ('AXGroup', None, None))
        self.assertEqual((by[ref(link)]['role'], by[ref(link)]['value']), ('AXLink', None))
        self.assertEqual([m for r in bus.rounds for m in r].count('GetText'), 1)   # the root's text, once

    def test_subtree_text_of_the_deepest_level_costs_one_more_round(self):
        # A text role's text is asked once its role is known: a level behind, so the deepest
        # level's text needs a round of its own.
        out = self.ask(self.tree('label'), op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual([r['value'] for r in out['records'][2:]], ['leaf', 'leaf'])
        self.assertLessEqual(len(self.bus.rounds), 4)

    def test_subtree_label_says_what_it_labels_in_the_same_rounds(self):
        ad = self.tree('label')
        field = Node('entry', name='Email', states={'showing'})
        self.leaves[0].relations = [(a11y.RELATION_LABEL_FOR, [field]), (2, [self.panel])]
        self.bus._add(field)
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual([r.get('label_for') for r in out['records']],
                         [None, None, [ref(field)], []])
        self.assertLessEqual(len(self.bus.rounds), 4)   # as without relations
        asked = [m for r in self.bus.rounds for m in r]
        self.assertEqual(asked.count('GetRelationSet'), 2)   # the labels only

    def test_subtree_landmark_says_its_kind_in_the_same_rounds(self):
        ad = self.tree()
        main = Node('landmark', states={'showing'}, children=[])
        main.attributes = {'xml-roles': 'main', 'display': 'block'}
        self.panel.kids.append(main)
        main.parent = self.panel
        self.bus._add(main)
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        by = {r['ref']: r for r in out['records']}
        self.assertEqual((by[ref(main)]['role'], by[ref(main)]['subrole']), ('AXGroup', 'AXLandmarkMain'))
        self.assertLessEqual(len(self.bus.rounds), 4)
        asked = [m for r in self.bus.rounds for m in r]
        self.assertEqual(asked.count('GetAttributes'), 1)   # the landmark only

    def test_subtree_truncated_rounds_stop_at_the_limit(self):
        out = self.ask(self.tree(), op='subtree', ref=ref(self.frame), limit=3)
        self.assertEqual(([r['label'] for r in out['records']], out['truncated']), (['Zoom', '', 'L0'], True))
        self.assertNotIn(self.leaves[1].path, str(self.bus.rounds))

    def test_subtree_password_record_has_no_text(self):
        ad = self.tree()
        secret = Node('password text', states={'showing', 'editable'}, text='hunter22')
        secret.parent, self.panel.kids = self.panel, [secret]
        self.bus._add(secret)
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual((out['records'][2]['subrole'], out['records'][2]['length']), ('AXSecureTextField', 8))
        self.assertNotIn('hunter22', json.dumps(out))

    def test_subtree_skips_what_vanishes_on_the_way_but_a_gone_root_is_gone(self):
        ad = self.tree()
        self.leaves[0].states.add('gone')
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual([r['label'] for r in out['records']], ['Zoom', '', 'L1'])
        self.frame.states.add('gone')
        self.assertEqual(self.ask(adapter(self.bus), op='subtree', ref=ref(self.frame), limit=100),
                         {'id': 1, 'gone': True})

    def test_a_late_element_is_left_out_of_a_partial_subtree(self):
        # subtree is a background fetch: what answered in time is worth having, never made up
        ad = self.tree('label')
        self.leaves[1].late.add('GetState')
        self.leaves[0].late.add('GetText')
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual(([r['label'] for r in out['records']], out['truncated']), (['Zoom', ''], True))

    def test_subtree_returns_partial_on_deadline(self):
        ad = self.tree()
        bus, answer = self.bus, self.bus.answer
        self.bus.conn = FakeConnection(lambda *call: None if len(bus.rounds) >= 3 else answer(*call))
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual(([r['label'] for r in out['records']], out['truncated']), (['Zoom', ''], True))
        self.assertEqual(len(bus.rounds), 3)

    def test_subtree_waits_up_to_its_own_deadline_not_a_rounds(self):
        ad = self.tree()
        deadlines = []
        many = self.bus.many
        self.bus.many = lambda calls, deadline=a11y.ROUND_DEADLINE: deadlines.append(deadline) or many(calls, deadline)
        self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.ask(ad, op='extents', refs=[ref(self.frame)])
        self.assertTrue(all(a11y.ROUND_DEADLINE < d <= a11y.BATCH_DEADLINE for d in deadlines), deadlines)

    def test_subtree_stops_when_its_deadline_has_passed(self):
        ad = self.tree()
        now = [0.0]

        def clock():
            now[0] += 1.5   # each look at the clock: the second round starts past 2 s
            return now[0]
        ad.clock = clock
        out = self.ask(ad, op='subtree', ref=ref(self.frame), limit=100)
        self.assertEqual(([r['label'] for r in out['records']], out['truncated']), (['Zoom'], True))

    def test_subtree_rounds_yield_and_a_pause_does_not_count_against_the_deadline(self):
        ad = self.tree()
        now = [0.0]
        ad.clock = lambda: now[0]
        walk = ad.subtree_rounds(ad.resolve(ref(self.frame)), 100, a11y.BATCH_DEADLINE)
        next(walk)
        rounds = 1
        try:
            while True:
                now[0] += 5.0   # the loop served others for 5 s meanwhile
                walk.send(5.0)
                rounds += 1
        except StopIteration as done:
            found, truncated = done.value
        self.assertGreater(rounds, 1)
        self.assertEqual((len(found), truncated), (4, False))

    def test_subtree_keeps_to_the_deadline_it_is_given(self):
        ad = self.tree()
        now = [0.0]

        def clock():
            now[0] += 0.03
            return now[0]
        ad.clock = clock
        self.assertTrue(ad.subtree(ad.resolve(ref(self.frame)), 100, 0.05)[1])
        now[0] = 0.0
        self.assertEqual(ad.subtree(ad.resolve(ref(self.frame)), 100)[1], False)   # 2 s, by default

    def test_a_child_that_did_not_answer_in_time_is_still_listed_for_a_confirm(self):
        # The field before the button never sends its text: no record is made up for it, but it
        # may be showing, so a confirm still lists it, and the viewer asks.
        field = Node('entry', name='Reply', states={'showing'}, text='hi')
        field.late.add('GetText')
        button = Node('button', name='Send', states={'showing'})
        frame = Node('frame', states={'showing'}, children=[field, button])
        ad = adapter(FakeBus('Qt', frame))
        unsure = set()
        records, truncated = a11y.finish(a11y.walk_records(ad, ad.resolve(ref(frame)), 100, unsure=unsure))
        self.assertEqual(([r['ref'] for r in records], truncated), ([ref(frame), ref(button)], True))
        self.assertEqual(unsure, {ref(field)})
        sent = a11y.showing_children(records, truncated, unsure)
        self.assertEqual(sent[ref(frame)]['children'], [ref(field), ref(button)])

    def test_subtree_chunks_rounds_at_200(self):
        buttons = [Node('button', name='B%d' % i, states={'showing'}) for i in range(500)]
        frame = Node('frame', states={'showing'}, children=buttons)
        bus = FakeBus('Qt', frame)
        out = self.ask(adapter(bus), op='subtree', ref=ref(frame), limit=1000)
        self.assertEqual((len(out['records']), out['truncated']), (501, False))
        self.assertGreaterEqual(len(bus.rounds), 3)
        self.assertLessEqual(max(r.count('GetRole') for r in bus.rounds), a11y.BATCH_CHUNK)

    def test_a_depth_bounded_walk_asks_each_level_in_one_round_and_nothing_below(self):
        deep = [Node('button', name='D%d' % i, states={'showing'}) for i in range(300)]
        rows = [Node('button', name='B%d' % i, states={'showing'}, children=[deep[i]]) for i in range(300)]
        panels = [Node('panel', states={'showing'}, children=rows[i * 100:(i + 1) * 100]) for i in range(3)]
        frame = Node('frame', states={'showing'}, children=panels)
        bus = FakeBus('Qt', frame)
        ad = adapter(bus)
        found, truncated = ad.subtree(ad.resolve(ref(frame)), 500, 0.25, depth=2)
        self.assertEqual((len(found), truncated), (304, False))
        self.assertEqual([r.count('GetRole') for r in bus.rounds], [1, 3, 300])   # the level of 300 at once
        self.assertEqual(len(found[-1][2]), 1)   # a level-2 node's children are listed, for its count
        self.assertFalse({d.path for d in deep} & {c[1] for c in bus.asked})

    def test_extents_in_one_round_gone_confirmed_in_one_more(self):
        ad = self.tree()
        self.leaves[0].box = (5, 6, 7, 8)
        self.hidden.states.add('gone')
        refs = [ref(self.leaves[0]), ref(self.hidden), 'nonsense']
        out = self.ask(ad, op='extents', refs=refs)
        self.assertEqual(out['extents'], {refs[0]: [5, 6, 7, 8]})
        self.assertEqual((out['gone'], out['late']), ([refs[1], 'nonsense'], []))
        # Its extents alone (H5: half the calls); then, for the one that failed, whether it is
        # there at all: Qt answers a missing interface as it answers a missing object.
        self.assertEqual(self.bus.rounds, [['GetExtents', 'GetExtents'], ['GetState']])

    def test_a_node_without_extents_that_is_still_there_is_null_not_gone(self):
        ad = self.tree()
        self.leaves[0].failing.add('GetExtents')
        out = self.ask(ad, op='extents', refs=[ref(self.leaves[0])])
        self.assertEqual((out['extents'], out['gone'], out['late']), ({ref(self.leaves[0]): None}, [], []))

    def test_a_defunct_node_still_exported_is_gone(self):
        # at-spi2-atk exports a dead object a while, defunct, with an empty box.
        ad = self.tree()
        self.leaves[0].states.add('defunct')
        self.leaves[0].box = (0, 0, 0, 0)
        out = self.ask(ad, op='extents', refs=[ref(self.leaves[0]), ref(self.leaves[1])])
        self.assertEqual(out['gone'], [ref(self.leaves[0])])
        self.assertEqual(out['extents'], {ref(self.leaves[1]): [0, 0, 10, 10]})

    def test_late_extents_are_late_beside_those_that_answered(self):
        ad = self.tree()
        self.leaves[0].late.add('GetExtents')
        out = self.ask(ad, op='extents', refs=[ref(self.leaves[0]), ref(self.leaves[1])])
        self.assertEqual(out['extents'], {ref(self.leaves[1]): [0, 0, 10, 10]})
        self.assertEqual((out['gone'], out['late']), ([], [ref(self.leaves[0])]))

    def test_extents_chunks_at_200_and_says_late_what_it_did_not_reach(self):
        buttons = [Node('button', states={'showing'}, extents=(i, 0, 1, 1)) for i in range(500)]
        bus = FakeBus('Qt', Node('frame', children=buttons))
        out = self.ask(adapter(bus), op='extents', refs=[ref(b) for b in buttons])
        self.assertEqual(out['extents'][ref(buttons[499])], [499, 0, 1, 1])
        self.assertEqual([len(r) for r in bus.rounds], [200, 200, 100])
        answer = bus.answer
        bus.rounds = []
        bus.conn = FakeConnection(lambda *call: None if len(bus.rounds) >= 2 else answer(*call))
        out = self.ask(adapter(bus), op='extents', refs=[ref(b) for b in buttons])
        self.assertEqual(list(out['extents']), [ref(b) for b in buttons[:200]])
        self.assertEqual(out['late'], [ref(b) for b in buttons[200:]])
        self.assertEqual(out['gone'], [])


class SnapshotTests(unittest.TestCase):
    """snapshot: a window reduced to the check's string-free schema, from the subtree walk."""

    def window(self):
        self.send = Node('push button', name='Send', states={'showing', 'enabled', 'focusable'},
                         actions=['click'], extents=(10, 20, 30, 40))
        self.blank = Node('push button', states={'showing', 'enabled'}, actions=['Press'])
        self.rows = [Node('list item', name='Chat %d' % i, states={'showing', 'selected'} if i else {'showing'})
                     for i in range(3)]
        self.chats = Node('list', states={'showing'}, children=self.rows)
        self.secret = Node('password text', name='Password', states={'showing', 'editable'}, text='hunter22')
        self.note = Node('text', states={'showing', 'editable', 'multi line'}, text='a\nb')
        self.note.selection = (1, 3)
        self.hidden = Node('push button', name='Hidden')
        self.frame = Node('frame', name='Signal', states={'showing', 'active'}, extents=(0, 0, 100, 100),
                          children=[self.send, self.blank, self.hidden, self.chats, self.secret, self.note])
        self.bus = FakeBus('Chromium', self.frame)
        return adapter(self.bus, Run(geometry=(0, 0, 100, 100), title='Signal'))

    def ask(self, ad, xid=5):
        return a11y.handle({'id': 1, 'op': 'snapshot', 'xid': xid}, ad)

    def test_a_snapshot_reduces_a_window_to_the_schema(self):
        out = self.ask(self.window())
        self.assertEqual(set(out), {'id', 'snapshot'})
        snap = out['snapshot']
        check.assert_string_free(snap)
        self.assertEqual((snap['ref'], snap['path'], snap['role'], snap['named']), (ref(self.frame), '', 'frame', True))
        kids = snap['children']
        self.assertEqual([k['role'] for k in kids], ['push button', 'push button', 'list', 'password text', 'text'])
        self.assertEqual([k['path'] for k in kids], ['0', '1', '2', '3', '4'])
        send, blank, chats, secret, note = kids
        self.assertEqual((send['named'], send['actions'], send['frame'], send['subrole'], send['attrs']),
                         (True, ['click'], [10, 20, 30, 40], None, []))
        self.assertEqual(sorted(send['states']), ['enabled', 'focusable', 'showing'])
        self.assertEqual((blank['named'], blank['actions']), (False, ['press']))   # Qt's names, as the press reads them
        self.assertEqual([(r['role'], r['path'], r['named']) for r in chats['children']],
                         [('list item', '2/%d' % i, True) for i in range(3)])
        self.assertEqual(note['text'], {'length': 3, 'selection': [1, 2], 'lines': 2})
        self.assertIsNone(send['text'])
        dumped = json.dumps(out)
        for said in ('Send', 'Chat', 'Signal', 'Password', 'hunter22', 'Hidden', 'a\\nb'):
            self.assertNotIn(said, dumped)

    def test_a_label_names_what_it_labels_without_saying_it(self):
        ad = self.window()
        caption = Node('label', name='Password', states={'showing'}, text='Password')
        caption.relations = [(a11y.RELATION_LABEL_FOR, [self.secret])]
        self.secret.name = ''
        self.frame.kids.insert(0, caption)
        caption.parent = self.frame
        self.bus._add(caption)
        snap = self.ask(ad)['snapshot']
        check.assert_string_free(snap)
        by = {n['ref']: n for n in snap['children']}
        self.assertTrue(by[ref(self.secret)]['named'])
        self.assertEqual(by[ref(caption)]['text'], {'length': 8, 'selection': [0, 0], 'lines': 1})
        self.assertNotIn('Password', json.dumps(snap))

    def test_a_password_field_gives_only_its_role_and_length(self):
        ad = self.window()
        self.secret.selection, self.secret.caret = (2, 5), 5
        snap = self.ask(ad)['snapshot']
        secret = next(n for n in snap['children'] if n['ref'] == ref(self.secret))
        self.assertEqual((secret['role'], secret['subrole']), ('password text', None))
        self.assertEqual(secret['text'], {'length': 8, 'selection': None, 'lines': None})
        self.assertNotIn('hunter22', json.dumps(snap))

    def test_toolkits_action_names_are_in_the_vocabulary(self):
        ad = self.window()
        self.send.actions = ['click', 'clickAncestor', 'showContextMenu']   # Chromium, live
        qt = ['Press', 'SetFocus', 'Increase', 'Decrease', 'ShowMenu', 'Toggle', 'ScrollLeft',
              'ScrollRight', 'ScrollUp', 'ScrollDown', 'NextPage', 'PreviousPage']   # QAccessibleActionInterface
        self.blank.actions = qt
        snap = self.ask(ad)['snapshot']
        check.assert_string_free(snap)
        self.assertEqual(snap['children'][0]['actions'], ['click', 'clickancestor', 'showcontextmenu'])
        self.assertEqual(snap['children'][1]['actions'], [a.lower() for a in qt])

    def test_a_blank_action_name_reaches_the_check_but_not_the_viewer(self):
        ad = self.window()
        self.send.actions = ['click', '']   # neither GetActions nor GetName names the second
        snap = self.ask(ad)['snapshot']
        check.assert_string_free(snap)
        self.assertEqual(snap['children'][0]['actions'], ['click', ''])
        self.assertEqual([f['path'] for f in check.run_checks(snap, None, None, {})
                          if f['check'] == 'blank-action-name'], ['0'])
        out = a11y.handle({'id': 2, 'op': 'subtree', 'ref': ref(self.frame), 'limit': 100}, ad)
        self.assertEqual(next(r for r in out['records'] if r['ref'] == ref(self.send))['actions'], ['click'])

    def test_a_translated_action_is_other(self):
        # R6: Qt names actions in the user's language; any app must be checkable, and nothing
        # outside the vocabulary leaves the service.
        ad = self.window()
        self.blank.actions = ['Drücken', 'Press']
        snap = self.ask(ad)['snapshot']
        check.assert_string_free(snap)
        self.assertEqual(snap['children'][1]['actions'], ['other', 'press'])
        self.assertNotIn('cken', json.dumps(snap))

    def test_an_unknown_role_is_other(self):
        ad = self.window()
        self.send.role = 'hologram'   # a libatspi newer than the vocabulary
        snap = self.ask(ad)['snapshot']
        check.assert_string_free(snap)
        self.assertEqual(snap['children'][0]['role'], 'other')
        self.assertNotIn('hologram', json.dumps(snap))

    def test_a_label_in_an_action_name_never_leaves(self):
        ad = self.window()
        self.send.actions = ['click', 'Send to Alice', 'Reply to Alice']
        snap = self.ask(ad)['snapshot']
        check.assert_string_free(snap)
        self.assertEqual(snap['children'][0]['actions'], ['click', 'other', 'other'])
        self.assertNotIn('Alice', json.dumps(snap))

    def test_names_outside_the_vocabulary_are_other_in_every_field(self):
        records = [{'ref': BUS + '/a/1', 'atspi_role': 'frame',
                    'label': '', 'states': ['showing', 'Alice'], 'actions': ['Alice'],
                    'extents': [0, 0, 1, 1], 'length': None, 'children': []}]
        snap = a11y.reduce_records(records)
        check.assert_string_free(snap)
        self.assertEqual((snap['states'], snap['actions']), (['other', 'showing'], ['other']))

    def test_a_late_walk_answers_partial(self):
        ad = self.window()
        bus, answer = self.bus, self.bus.answer
        self.assertEqual(self.ask(ad)['snapshot']['ref'], ref(self.frame))   # matched; now the walk alone
        bus.rounds.clear()
        # The window's check and the walk down to the list answer; the rows and the texts, never.
        bus.conn = FakeConnection(lambda *call: None if len(bus.rounds) >= 4 else answer(*call))
        out = self.ask(ad)
        self.assertTrue(out['partial'])
        check.assert_string_free(out['snapshot'])
        self.assertEqual(out['snapshot']['ref'], ref(self.frame))
        self.assertEqual([k['role'] for k in out['snapshot']['children']], ['push button', 'push button', 'list'])
        self.assertEqual(out['snapshot']['children'][2]['children'], [])
        # A walk that has all of it is not partial.
        bus.conn = FakeConnection(answer)
        self.assertNotIn('partial', self.ask(ad))

    def test_a_window_whose_root_never_answers_is_late(self):
        ad = self.window()
        self.ask(ad)
        self.frame.late.add('GetChildren')
        self.assertEqual(self.ask(ad), {'id': 1, 'late': True})

    def test_a_window_not_there_is_gone(self):
        self.window()
        self.assertEqual(self.ask(adapter(self.bus, Run())), {'id': 1, 'gone': True})   # no such X window
        ad = self.window()
        self.ask(ad)
        self.frame.states.add('gone')
        self.assertEqual(self.ask(ad), {'id': 1, 'gone': True})

    def test_snapshot_asks_for_its_window(self):
        self.assertEqual(a11y.handle({'id': 1, 'op': 'snapshot'}, self.window()),
                         {'id': 1, 'error': "missing or invalid 'xid'"})

    def test_snapshot_is_background_work(self):
        ad = self.window()
        sent = []
        srv = a11y.Server('/nowhere', ad, glib=None, registry=None, clock=lambda: 0.0)
        srv.send = sent.append
        logged = a11y.log
        a11y.log = lambda message: None
        self.addCleanup(setattr, a11y, 'log', logged)

        class Sock:
            data = [b''.join(json.dumps(r).encode() + b'\n' for r in (
                {'id': 1, 'op': 'snapshot', 'xid': 5},
                {'id': 2, 'op': 'element', 'ref': ref(self.send)},
                {'id': 3, 'op': 'press', 'ref': ref(self.send)}))]

            def recv(self, n):
                return self.data.pop(0) if self.data else b''
        srv._client, srv.connected = Sock(), True
        srv._on_client(0, 0)
        self.assertEqual([r['id'] for r in sent], [2, 3, 1])
        self.assertIn('snapshot', sent[2])
        self.assertIn('snapshot', a11y.BACKGROUND_OPS)


def event(kind, node, detail1=0):
    source = types.SimpleNamespace(app=types.SimpleNamespace(bus_name=BUS), path=node.path)
    return types.SimpleNamespace(type=kind, source=source, detail1=detail1)


class ServerTests(unittest.TestCase):
    """The socket's answers and pushed events, without a socket or a GLib loop."""
    def setUp(self):
        self.sent, self.logged = [], []
        a11y.log = self.logged.append

    def server(self, ad):
        srv = a11y.Server('/nowhere', ad, glib=None, registry=None, clock=lambda: 0.0)
        srv.send = self.sent.append
        return srv

    def test_a_fingerprint_walk_past_250_ms_answers_no_match(self):
        def launch(cost):
            button = Node('button', name='OK', states={'showing'})
            panel = Node('panel', states={'showing'}, children=[button, Node('label', states={'showing'})])
            frame = Node('frame', name='Zoom', states={'showing'}, extents=(0, 0, 400, 300), children=[panel])
            ad = adapter(FakeBus('Qt', frame))
            ad.window = lambda xid, popup=False: ad.resolve(ref(frame))
            now = [0.0]

            def clock():   # each look at the clock is one round trip of `cost` seconds later
                now[0] += cost
                return now[0]
            ad.clock = clock
            srv = a11y.Server('/nowhere', ad, glib=None, registry=None, clock=lambda: 0.0, store=store)
            srv.send = self.sent.append
            return srv, frame
        with tempfile.TemporaryDirectory() as d:
            store = a11y.structure.StructureStore(os.path.join(d, 'structure.json'), clock=lambda: 0.0,
                                                  log=lambda m: None)
            srv, frame = launch(0.0)
            srv.answer(json.dumps({'id': 1, 'op': 'provisional', 'xid': 7}).encode())
            srv.answer(json.dumps({'id': 2, 'op': 'subtree', 'ref': ref(frame), 'limit': 2000}).encode())
            self.assertTrue(store.windows)
            srv, frame = launch(0.06)   # four rounds: about 240 ms
            reply = srv.answer(json.dumps({'id': 3, 'op': 'provisional', 'xid': 7}).encode())
            self.assertTrue(reply['records'])
            srv, frame = launch(0.1)    # about 400 ms
            reply = srv.answer(json.dumps({'id': 4, 'op': 'provisional', 'xid': 7}).encode())
            self.assertEqual(reply['records'], [])

    def test_a_node_gone_is_never_asked_about_again_until_the_viewer_dials_again(self):
        # K1: Zoom's Qt logged 20,283 "Could not find accessible on path" over one call.
        gone = [Node('button', states={'showing', 'gone'}) for _ in range(100)]
        live = Node('button', states={'showing'})
        bus = FakeBus('Qt', Node('frame', children=gone + [live]))
        srv = self.server(adapter(bus))
        refs = [ref(live)] + [ref(n) for n in gone]
        for i in range(10):   # ten frame refreshes after a chat switch
            reply = srv.answer(json.dumps({'id': i, 'op': 'extents', 'refs': refs}).encode())
            self.assertEqual(reply['gone'], refs[1:])
        paths = {n.path for n in gone}
        self.assertEqual(len([c for c in bus.asked if c[1] in paths and c[3] == 'GetExtents']), 100)
        self.assertEqual(len([c for c in bus.asked if c[1] in paths]), 200)   # each, and its confirm
        reply = srv.answer(json.dumps({'id': 11, 'op': 'element', 'ref': refs[1]}).encode())
        self.assertEqual(reply, {'id': 11, 'gone': True})
        self.assertEqual(len([c for c in bus.asked if c[1] in paths]), 200)
        # An event from it says it is there after all.
        srv.on_event(event('object:children-changed:add', gone[0]))
        srv.answer(json.dumps({'id': 12, 'op': 'element', 'ref': refs[1]}).encode())
        self.assertIn(gone[0].path, {c[1] for c in bus.asked[200:]})
        # A new connection is the viewer starting over (its reset): it is asked again.
        asked = len(bus.asked)
        srv.start_over()
        srv.answer(json.dumps({'id': 13, 'op': 'element', 'ref': refs[2]}).encode())
        self.assertIn(gone[1].path, {c[1] for c in bus.asked[asked:]})

    def test_an_event_storm_keeps_within_the_bound_in_flight_and_its_last_word_is_told(self):
        # K2/G1: Qt answers each call on its GUI thread, so a flood of them freezes the app. Typing
        # in ten fields at once, a thousand events a second each: never more than MAX_IN_FLIGHT
        # calls wait in the app at once, and each field's last text is told.
        now = [0.0]
        fields = [Node('text', name='F%d' % i, states={'focused', 'editable', 'showing'}, text='')
                  for i in range(10)]
        bus = FakeBus('Qt', Node('frame', children=fields))
        worst = count_in_flight(bus)
        ad = a11y.AtspiAdapter(bus, run=Run(), sleep=lambda s: None, role_name=lambda r: r,
                               state_bits=STATE_BITS, clock=lambda: now[0])
        srv = a11y.Server('/nowhere', ad, glib=None, registry=None, clock=lambda: now[0])
        srv.send = self.sent.append
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', fields[0], 1))
        for ms in range(2000):   # for two seconds
            now[0] = ms / 1000.0
            for field in fields:
                field.contents = 'x' * (ms + 1)
                field.caret = ms + 1
                srv.on_event(event('object:text-caret-moved', field, ms + 1))
                srv.on_event(event('object:text-changed:insert', field, ms))
            if ms % 10 == 0:
                srv.tick(now=now[0])
        for ms in range(2000, 5000, 10):   # then quiet: what was held goes out
            now[0] = ms / 1000.0
            srv.tick(now=now[0])
        self.assertLessEqual(worst['all'], a11y.MAX_IN_FLIGHT)
        for field in fields:
            told = [e for e in self.sent if e['event'] == 'text' and e['ref'] == ref(field)]
            self.assertEqual(told[-1]['value'], 'x' * 2000)
        # What a typing event offered is remembered for a few elements, not every one ever typed in.
        for i in range(500):
            other = Node('static', states={'editable', 'showing'}, text='y')
            bus._add(other)
            srv.on_event(event('object:text-changed:insert', other))
        self.assertLessEqual(len(srv._offered), a11y.OFFERED_KEPT)

    def test_questions_waiting_together_go_before_background_fetches(self):
        # G1: what a reader waits on goes first. A warm-up's walk and a frame refresh wait their
        # turn, first come first served within each kind.
        button = Node('button', name='OK', states={'showing'}, actions=['press'])
        frame = Node('frame', states={'showing'}, children=[button])
        srv = self.server(adapter(FakeBus('Qt', frame)))

        class Sock:
            def __init__(self):
                self.data = []

            def recv(self, n):
                return self.data.pop(0) if self.data else b''

        def lines(*requests):
            return b''.join(json.dumps(r).encode() + b'\n' for r in requests)
        subtree = {'id': 1, 'op': 'subtree', 'ref': ref(frame), 'limit': 10}
        extents = {'id': 2, 'op': 'extents', 'refs': [ref(button)]}
        element = {'id': 3, 'op': 'element', 'ref': ref(button)}
        press = {'id': 4, 'op': 'press', 'ref': ref(button)}
        srv._client, srv.connected = Sock(), True
        srv._client.data.append(lines(subtree, extents, element, press))
        srv._on_client(0, 0)
        self.assertEqual([r['id'] for r in self.sent], [3, 4, 1, 2])
        # On the loop, a request at a time: one arriving meanwhile goes ahead of a fetch waiting.
        idle, priorities = [], []

        def idle_add(fn, *args, priority=200):   # PyGObject's default: PRIORITY_DEFAULT_IDLE
            priorities.append(priority)
            idle.append((fn, args))
            return len(idle)
        srv.glib = types.SimpleNamespace(idle_add=idle_add, PRIORITY_DEFAULT=0)
        srv._watch = 1
        self.sent.clear()
        srv._client.data.append(lines(subtree, extents))
        srv._on_client(0, 0)
        fn, args = idle.pop(0)
        self.assertTrue(fn(*args))   # the walk answered; the refresh still waits
        idle.append((fn, args))
        srv._client.data.append(lines(element))
        srv._on_client(0, 0)
        while idle:
            fn, args = idle.pop(0)
            if fn(*args):
                idle.append((fn, args))
        self.assertEqual([r['id'] for r in self.sent], [1, 3, 2])
        # Review10 I2: at the priority events and the socket have, never behind them all.
        self.assertEqual(set(priorities), {0})
        # A new client starts with nothing being served (m4).
        srv._serving = True
        srv._listener = types.SimpleNamespace(accept=lambda: (types.SimpleNamespace(
            setblocking=lambda b: None, fileno=lambda: 3), None))
        srv.glib.io_add_watch = lambda *a: 1
        srv.glib.source_remove = lambda *a: None
        srv.glib.IO_IN = srv.glib.IO_HUP = srv.glib.IO_ERR = 0
        srv._client = None   # the last client went
        srv._on_accept()
        self.assertFalse(srv._serving)

    @unittest.skipUnless(importlib.util.find_spec('gi'), 'needs gi (in the guest image)')
    def test_a_question_is_answered_while_events_keep_the_loop_busy(self):
        # Review10 I2 on a real GLib loop: a source at default priority always ready (events
        # arriving faster than they are handled) never holds a question back.
        import socket
        from gi.repository import GLib
        button = Node('button', name='OK', states={'showing'})
        srv = self.server(adapter(FakeBus('Qt', Node('frame', states={'showing'}, children=[button]))))
        srv.glib = GLib
        ours, theirs = socket.socketpair()
        srv._client, srv.connected = ours, True
        srv._watch = GLib.io_add_watch(ours.fileno(), GLib.IO_IN, srv._on_client)
        busy = [0]

        def event_pump():
            busy[0] += 1
            return busy[0] < 2000
        GLib.timeout_add(0, event_pump)
        theirs.sendall(json.dumps({'id': 1, 'op': 'element', 'ref': ref(button)}).encode() + b'\n')
        context = GLib.MainContext.default()
        while not self.sent and busy[0] < 2000:
            context.iteration(True)
        self.assertTrue(self.sent)
        self.assertLess(busy[0], 2000)
        GLib.source_remove(srv._watch)
        ours.close()
        theirs.close()

    def test_an_unexpected_failure_still_answers_with_the_id(self):
        class Broken:
            def focused(self):
                raise RuntimeError('boom')
        reply = self.server(Broken()).answer(b'{"id": 12, "op": "focus"}')
        self.assertEqual(reply['id'], 12)
        self.assertIn('boom', reply['error'])
        self.assertTrue(any('boom' in m for m in self.logged))

    def test_the_text_being_set_is_never_logged(self):
        class Broken:
            def resolve(self, ref):
                raise RuntimeError('boom')
        reply = self.server(Broken()).answer(
            b'{"id": 13, "op": "set_value", "ref": "r", "text": "hunter22"}')
        self.assertEqual(reply['id'], 13)
        self.assertNotIn('hunter22', ' '.join(self.logged) + reply['error'])

    def test_unreadable_lines_are_answered(self):
        self.assertIn('error', self.server(None).answer(b'{nope'))

    def test_every_request_is_timed_in_the_log(self):
        self.server(adapter(FakeBus('Qt'))).answer(b'{"id": 1, "op": "focus"}')
        self.assertTrue(any(m.startswith('focus ') and m.endswith(' ms') for m in self.logged), self.logged)

    def test_focus_events_are_coalesced_and_pushed_without_an_id(self):
        node = Node('entry', name='Email', states={'focused'}, text='x')
        srv = self.server(adapter(FakeBus('Qt', Node('frame', children=[node]))))
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', node, 1))
        self.assertEqual(self.sent, [])
        srv.tick(now=0.031)
        [pushed] = [e for e in self.sent if e['event'] == 'focus']
        self.assertEqual((pushed['event'], pushed['label'], pushed['ref']), ('focus', 'Email', ref(node)))
        self.assertNotIn('id', pushed)
        json.dumps(pushed)

    def focused_field(self, role='text', toolkit='Qt'):
        node = Node(role, name='Search', states={'focused', 'editable'}, text='')
        srv = self.server(adapter(FakeBus(toolkit, Node('frame', children=[node]))))
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', node, 1))
        srv.tick(now=1.0)
        self.sent.clear()
        return node, srv

    def test_a_caret_move_that_changed_the_value_is_also_a_text_event(self):
        # Zoom's Qt fields never send object:text-changed; typing only moves the caret.
        node, srv = self.focused_field()
        node.contents = 'ab'
        srv.on_event(event('object:text-caret-moved', node, 2))
        srv.tick(now=2.0)
        self.assertEqual(sorted(e['event'] for e in self.sent), ['caret', 'text'])
        self.assertEqual({e['value'] for e in self.sent}, {'ab'})
        self.sent.clear()
        srv.on_event(event('object:text-selection-changed', node))
        srv.tick(now=3.0)
        self.assertEqual([e['event'] for e in self.sent], ['caret'])

    def test_typing_in_an_editable_section_pushes_its_text_and_caret(self):
        # Signal's composer: a contenteditable Chromium calls a section.
        node, srv = self.focused_field(role='section', toolkit='Chromium')
        node.contents = 'hi'
        srv.on_event(event('object:text-changed:insert', node))
        srv.on_event(event('object:text-caret-moved', node, 2))
        srv.tick(now=2.0)
        self.assertEqual(sorted(e['event'] for e in self.sent), ['caret', 'text'])
        for e in self.sent:
            self.assertEqual((e['role'], e['value'], e['length']), ('AXTextField', 'hi', 2))

    def test_typing_in_a_part_of_the_focused_editable_pushes_the_editable(self):
        # Chromium fires text and caret events on the paragraph holding the caret; focus stays on
        # the composer, the text area a reader is on.
        para = Node('paragraph', states={'editable', 'showing'}, text='hi')
        composer = Node('section', name='Message', states={'focused', 'editable', 'focusable', 'multi line'},
                        text='hi', children=[para])
        srv = self.server(adapter(FakeBus('Chromium', Node('frame', children=[composer]))))
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=1.0)
        self.sent.clear()
        composer.contents = para.contents = 'hi!'
        srv.on_event(event('object:text-changed:insert', para))
        srv.on_event(event('object:text-caret-moved', para, 3))
        srv.tick(now=2.0)
        self.assertEqual(sorted(e['event'] for e in self.sent), ['caret', 'text'])
        for e in self.sent:
            self.assertEqual((e['ref'], e['role'], e['value']), (ref(composer), 'AXTextArea', 'hi!'))
        # An editable that isn't under the focus says nothing.
        self.sent.clear()
        other = Node('paragraph', states={'editable', 'showing'}, text='x')
        srv.adapter.bus.app.kids.append(Node('section', states={'editable'}, children=[other]))
        srv.adapter.bus._add(srv.adapter.bus.app.kids[-1])
        srv.adapter.bus.app.kids[-1].parent = srv.adapter.bus.app
        srv.on_event(event('object:text-caret-moved', other, 1))
        srv.tick(now=3.0)
        self.assertEqual(self.sent, [])

    def composer_of_blocks(self):
        """Signal's composer as AT-SPI showed it live: an editable multi-line root whose own text
        is an embedded object character per block, holding a non-editable section with the
        placeholder's static, and editable sections holding the editable statics typed in."""
        E = a11y.EMBEDDED
        hint = Node('static', states={'showing'}, text='Message Alice')
        placeholder = Node('section', states={'showing'}, text='Message Alice', children=[hint])
        first = Node('static', states={'showing', 'editable'}, text='hi')
        para = Node('section', states={'showing', 'editable'}, text='hi', children=[first])
        second = Node('static', states={'showing', 'editable'}, text='yo')
        para2 = Node('section', states={'showing', 'editable'}, text='yo', children=[second])
        composer = Node('section', name='Message', text=E * 3, children=[placeholder, para, para2],
                        states={'showing', 'focused', 'editable', 'focusable', 'multi line'})
        for node, caret in ((composer, 1), (placeholder, -1), (hint, -1), (para, 2), (first, 2),
                            (para2, -1), (second, -1)):
            node.caret = caret
        return composer, para, first, para2, second

    def test_typing_in_a_composer_of_blocks_echoes_its_text_on_the_composer(self):
        composer, para, first, para2, second = self.composer_of_blocks()
        srv = self.server(adapter(FakeBus('Chromium', Node('frame', children=[composer]))))
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=1.0)
        [focus] = [e for e in self.sent if e['event'] == 'focus']
        self.assertEqual((focus['role'], focus['value'], focus['length'], focus['caret']),
                         ('AXTextArea', 'hi\nyo', 5, 2))
        self.assertEqual(focus['placeholder'], 'Message Alice')   # never value text
        self.sent.clear()
        # Typing "!" in the first block, then moving into the second.
        first.contents = para.contents = 'hi!'
        para.caret = first.caret = 3
        srv.on_event(event('object:text-changed:insert', first))
        srv.on_event(event('object:text-caret-moved', first, 3))
        srv.tick(now=2.0)
        self.assertEqual(sorted(e['event'] for e in self.sent), ['caret', 'text'])
        for e in self.sent:
            self.assertEqual((e['ref'], e['role'], e['value'], e['length'], e['caret']),
                             (ref(composer), 'AXTextArea', 'hi!\nyo', 6, 3))
        self.sent.clear()
        para.caret = first.caret = -1
        para2.caret = second.caret = 1
        composer.caret = 2
        srv.on_event(event('object:text-caret-moved', second, 1))
        srv.tick(now=3.0)
        [caret] = self.sent
        self.assertEqual((caret['ref'], caret['caret']), (ref(composer), 5))
        # A selection inside one block is that block's, placed in the composer's text.
        second.selection = (0, 2)
        para2.selection = (0, 2)
        out = a11y.handle({'id': 1, 'op': 'element', 'ref': ref(composer)}, srv.adapter)['element']
        self.assertEqual(out['selection'], [4, 6])

    def test_a_composer_records_its_unnamed_actions_with_its_text(self):
        # Review4 M5: the composer's record, sent on every keystroke, names Chromium's unnamed
        # actions in the round that reads its text, not in a round of their own.
        composer, para, first, para2, second = self.composer_of_blocks()
        composer.actions, composer.blank_actions = ['clickAncestor', 'showContextMenu'], True
        bus = FakeBus('Chromium', Node('frame', children=[composer]))
        out = a11y.handle({'id': 1, 'op': 'element', 'ref': ref(composer)}, adapter(bus))['element']
        self.assertEqual(out['actions'], ['clickAncestor', 'showContextMenu'])
        rounds = [[m for m, c in zip(r, calls) if c[1] == composer.path]
                  for r, calls in zip(bus.rounds, self.split(bus))]
        named = [r for r in rounds if 'GetName' in r]
        self.assertTrue(named and all('GetText' in r for r in named), rounds)

    @staticmethod
    def split(bus):
        """bus.asked, cut into its rounds."""
        out, at = [], 0
        for r in bus.rounds:
            out.append(bus.asked[at:at + len(r)])
            at += len(r)
        return out

    def test_a_composer_of_blocks_answers_in_its_own_text(self):
        composer, para, first, para2, second = self.composer_of_blocks()
        ad = adapter(FakeBus('Chromium', Node('frame', children=[composer])))
        ask = lambda **r: a11y.handle(dict(r, id=1), ad)
        self.assertEqual(ask(op='text', ref=ref(composer), start=0, end=5)['text'], 'hi\nyo')
        self.assertEqual(ask(op='line', ref=ref(composer), offset=4), {'id': 1, 'start': 3, 'end': 5})
        ask(op='set_selection', ref=ref(composer), start=4, end=4)
        self.assertIn(('setCaretOffset', 1), para2.log)
        ask(op='range_extents', ref=ref(composer), start=3, end=4)
        self.assertIn(('getRangeExtents', 0, 1), para2.log)
        # The placeholder is not text, and the raw object characters never reach the viewer.
        out = ask(op='element', ref=ref(composer))['element']
        self.assertNotIn(a11y.EMBEDDED, json.dumps(out))
        self.assertNotIn('Message Alice', out['value'])

    # --- Gone is the ref's own (round 8), and typing in a large region stays within the bound.

    def test_a_part_vanishing_mid_read_never_buries_the_region_it_is_part_of(self):
        # C1/L1: a backspace over a line break races the viewer's question about the composer.
        composer, para, first, para2, second = self.composer_of_blocks()
        srv = self.server(adapter(FakeBus('Chromium', Node('frame', children=[composer]))))
        srv.connected = True
        ask = lambda i: srv.answer(json.dumps({'id': i, 'op': 'element', 'ref': ref(composer)}).encode())
        self.assertEqual(ask(1)['element']['value'], 'hi\nyo')
        para2.states.add('gone')   # gone from the app, still listed by the composer
        reply = ask(2)
        self.assertNotIn('gone', reply)
        self.assertNotIn(ref(composer), srv._graves)
        # A typing event meanwhile: the composer is re-read, not dropped as gone.
        srv.on_event(event('object:state-changed:focused', composer, 1))
        first.contents = para.contents = 'hi!'
        srv.on_event(event('object:text-changed:insert', first))
        srv.tick(now=0.05)   # read again as it goes, once: the part still gone, nothing told
        para2.states.discard('gone')   # Chromium settles, and says so: the next event tells
        srv.on_event(event('object:text-changed:insert', first))
        for ms in range(50, 3000, 10):
            srv.tick(now=ms / 1000.0)
        self.assertNotIn(ref(composer), srv._graves)
        self.assertEqual(ask(3)['element']['value'], 'hi!\nyo')
        told = [e['value'] for e in self.sent if e['event'] == 'text' and e['ref'] == ref(composer)]
        self.assertEqual(told[-1], 'hi!\nyo')
        # The ref's own object gone is gone, and buried.
        composer.states.add('gone')
        self.assertEqual(ask(4), {'id': 4, 'gone': True})
        self.assertIn(ref(composer), srv._graves)

    def test_a_gone_ref_seen_alive_in_a_walk_is_asked_again(self):
        # Review7 M5: the service digs up a ref a subtree, hit or focus answer shows alive.
        button = Node('button', name='OK', states={'showing'})
        frame = Node('frame', states={'showing'}, children=[button])
        srv = self.server(adapter(FakeBus('Qt', frame)))
        srv._graves.add(ref(button))
        srv.answer(json.dumps({'id': 1, 'op': 'subtree', 'ref': ref(frame), 'limit': 10}).encode())
        self.assertNotIn(ref(button), srv._graves)

    @staticmethod
    def composer_of(n, text='line'):
        """A Signal composer of n one-line blocks, each an editable section over an editable static."""
        blocks, statics = [], []
        for i in range(n):
            static = Node('static', states={'showing', 'editable'}, text='%s%d' % (text, i))
            static.caret = -1
            block = Node('section', states={'showing', 'editable'}, text=static.contents, children=[static])
            block.caret = -1
            blocks.append(block)
            statics.append(static)
        composer = Node('section', name='Message', text=a11y.EMBEDDED * n, children=blocks,
                        states={'showing', 'focused', 'editable', 'focusable', 'multi line'})
        composer.caret = 0
        return composer, blocks, statics

    def timed(self, frame, now):
        """A server on the clock `now`, recording (when, calls) a round, and counting the calls in
        flight (count_in_flight)."""
        bus = FakeBus('Chromium', frame)
        worst = count_in_flight(bus)
        times, many = [], bus.many

        def timed(calls, deadline=None):
            if calls:
                times.append((now[0], len(calls)))
            return many(calls, deadline)
        bus.many = timed
        ad = a11y.AtspiAdapter(bus, run=Run(), sleep=lambda s: None, role_name=lambda r: r,
                               state_bits=STATE_BITS, clock=lambda: now[0])
        srv = a11y.Server('/nowhere', ad, glib=None, registry=None, clock=lambda: now[0])
        srv.send = self.sent.append
        srv.connected = True
        return srv, times, worst

    def test_a_200_block_composer_is_told_when_each_call_takes_half_a_millisecond(self):
        # Review10 I1: with 8 calls in flight, a round of 2,400 calls needed a 0.13 ms round trip
        # to fit 40 ms. With 64 in flight, and a round's deadline grown by 1 ms every 64 calls, a
        # 0.5 ms round trip fits.
        clock = [0.0]
        composer, blocks, statics = self.composer_of(200)
        bus = FakeBus('Chromium', Node('frame', children=[composer]))
        slow(bus, clock, rtt=0.0005)
        ad = a11y.AtspiAdapter(bus, run=Run(), sleep=lambda s: None, role_name=lambda r: r,
                               state_bits=STATE_BITS, clock=lambda: clock[0])
        srv = a11y.Server('/nowhere', ad, glib=None, registry=None, clock=lambda: clock[0])
        srv.send = self.sent.append
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=clock[0] + 0.05)
        statics[0].contents = blocks[0].contents = 'line0!'
        srv.on_event(event('object:text-changed:insert', statics[0]))
        srv.tick(now=clock[0] + 0.05)
        told = {e['event']: e['value'].split('\n')[0] for e in self.sent
                if e.get('ref') == ref(composer) and e['event'] in ('focus', 'text')}
        self.assertEqual(told, {'focus': 'line0', 'text': 'line0!'})
        self.assertEqual(a11y.round_deadline(64 * 10), a11y.ROUND_DEADLINE + 0.010)
        self.assertEqual(a11y.round_deadline(10 ** 7), 1.5)

    def test_a_100_block_composers_focus_and_text_are_told_and_then_it_is_left_alone(self):
        # C2/L2: a 100-block composer costs about 12 calls a block to read.
        now = [0.0]
        composer, blocks, statics = self.composer_of(100)
        srv, times, worst = self.timed(Node('frame', children=[composer]), now)
        srv.on_event(event('object:state-changed:focused', composer, 1))
        told_at = {}
        for ms in range(0, 10000, 10):
            now[0] = ms / 1000.0
            if ms == 300:   # a keystroke in the first block
                statics[0].contents = blocks[0].contents = 'line0!'
                srv.on_event(event('object:text-changed:insert', statics[0]))
            srv.tick(now=now[0])
            for e in self.sent:
                if e.get('ref') == ref(composer) and e['event'] in ('focus', 'text'):
                    told_at.setdefault((e['event'], e['value'].split('\n')[0]), now[0])
        self.assertLessEqual(told_at.get(('focus', 'line0'), 99), 2.0, told_at)
        self.assertLessEqual(told_at.get(('text', 'line0!'), 99), 0.3 + 2.0, told_at)
        last = max(told_at.values())
        # Nothing more after it is told: no flood.
        self.assertEqual(sum(n for t, n in times if t > last + 0.1), 0, times[-5:])
        self.assertLessEqual(worst['all'], a11y.MAX_IN_FLIGHT)

    def test_a_typing_read_deferred_is_read_again_as_the_region(self):
        # I1/L3: a typing read that couldn't be made as it came (a part late, or gone mid-read) is
        # made again as it goes, once, as the region: the composer's full text, never the part's.
        now = [0.0]
        composer, blocks, statics = self.composer_of(3)
        srv, times, worst = self.timed(Node('frame', children=[composer]), now)
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=0.05)
        self.sent.clear()
        now[0] = 0.1
        statics[0].contents = blocks[0].contents = 'line0!'
        for part in (blocks[1], statics[1]):   # the app slow on a part, this once
            part.late.add('GetText')
        srv.on_event(event('object:text-changed:insert', statics[0]))
        self.assertEqual([e for e in self.sent if e['event'] == 'text'], [])
        for part in (blocks[1], statics[1]):
            part.late.clear()
        for ms in range(100, 3000, 10):
            now[0] = ms / 1000.0
            srv.tick(now=now[0])
        told = [(e['ref'], e['value']) for e in self.sent if e['event'] == 'text']
        self.assertEqual(told, [(ref(composer), 'line0!\nline1\nline2')])

    def test_the_last_keystrokes_text_is_told_when_the_app_is_busy_after_it(self):
        # Review10 I4 (probe P5): the read at the keystroke and its re-read at the flush were both
        # late when the app was busy 40 ms or more after it, and the text was never told. While its
        # region stays focused one re-read stays pending, 150 ms after the last try.
        for busy_ms in (0, 40, 60, 200):
            self.sent.clear()
            now = [0.0]
            composer, blocks, statics = self.composer_of(3)
            srv, times, worst = self.timed(Node('frame', children=[composer]), now)
            srv.on_event(event('object:state-changed:focused', composer, 1))
            srv.tick(now=0.05)
            self.sent.clear()
            now[0] = 0.1
            statics[0].contents = blocks[0].contents = 'line0!'   # the user's last keystroke
            for part in (blocks[1], statics[1]):
                part.late.add('GetText')
            srv.on_event(event('object:text-changed:insert', statics[0]))
            for ms in range(100, 3000, 10):
                now[0] = ms / 1000.0
                if ms >= 100 + busy_ms:
                    for part in (blocks[1], statics[1]):
                        part.late.discard('GetText')
                srv.tick(now=now[0])
                self.assertLessEqual(len(srv._rereads), 1)
            told = [e['value'] for e in self.sent if e['event'] == 'text']
            self.assertEqual(told, ['line0!\nline1\nline2'], busy_ms)
        # Focus gone from the region: nothing pending, nothing read again.
        now = [0.0]
        composer, blocks, statics = self.composer_of(3)
        button = Node('button', name='Send', states={'showing', 'focusable'})
        srv, times, worst = self.timed(Node('frame', children=[composer, button]), now)
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=0.05)
        now[0] = 0.1
        statics[1].late.add('GetText')
        srv.on_event(event('object:text-changed:insert', statics[0]))
        srv.tick(now=0.2)
        composer.states.discard('focused')
        button.states.add('focused')
        srv.on_event(event('object:state-changed:focused', button, 1))
        self.assertEqual(len(srv._rereads), 0)
        rounds = len(times)
        for ms in range(200, 3000, 10):
            now[0] = ms / 1000.0
            srv.tick(now=now[0])
        self.assertEqual(len(times), rounds)

    def test_a_typing_read_late_for_good_is_read_again_three_times_then_left(self):
        # A slow app and a user sitting idle in a large composer: rereads without end would read
        # the whole region about 7 times a second, the pattern that hammered Zoom. Three, at 150,
        # 300 and 600 ms, then the next event tells the text.
        now = [0.0]
        composer, blocks, statics = self.composer_of(3)
        srv, times, worst = self.timed(Node('frame', children=[composer]), now)
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=0.05)
        now[0] = 0.1
        statics[0].contents = blocks[0].contents = 'line0!'
        for part in (blocks[1], statics[1]):
            part.late.add('GetText')   # late for good
        reads = []
        read_ready = srv._read_ready
        srv._read_ready = lambda *a: reads.append(now[0]) or read_ready(*a)
        srv.on_event(event('object:text-changed:insert', statics[0]))
        for ms in range(100, 5000, 10):
            now[0] = ms / 1000.0
            srv.tick(now=now[0])
        self.assertEqual(len(reads), 4, reads)   # the flush's re-read, then three more
        self.assertEqual([round(t - reads[0], 2) for t in reads[1:]], [0.15, 0.3, 0.6])
        self.assertEqual(len(srv._rereads), 0)
        rounds = len(times)
        for ms in range(5000, 8000, 10):
            now[0] = ms / 1000.0
            srv.tick(now=now[0])
        self.assertEqual(len(times), rounds)

    def test_a_press_answers_while_typing_goes_on_in_a_large_region(self):
        # Review8 I-A: while typing in a 100-block composer, every press answers, and the app never
        # has more than the bound of calls waiting at once.
        now = [0.0]
        composer, blocks, statics = self.composer_of(100)
        button = Node('button', name='Send', states={'showing'}, actions=['press'])
        srv, times, worst = self.timed(Node('frame', children=[composer, button]), now)
        srv.on_event(event('object:state-changed:focused', composer, 1))
        presses = []
        for ms in range(0, 13000, 10):
            now[0] = ms / 1000.0
            if 300 <= ms < 10300 and ms % 100 == 0:   # ten keys a second for ten seconds
                statics[0].contents = blocks[0].contents = 'line0' + 'x' * ((ms - 300) // 100 + 1)
                srv.on_event(event('object:text-changed:insert', statics[0]))
            srv.tick(now=now[0])
            if 300 <= ms < 10300 and ms % 100 == 50:
                presses.append(srv.answer(json.dumps({'id': 2, 'op': 'press', 'ref': ref(button)}).encode()))
        self.assertEqual([p.get('ok') for p in presses], [True] * 100)
        self.assertLessEqual(worst['all'], a11y.MAX_IN_FLIGHT)
        told = [e['value'] for e in self.sent if e['event'] == 'text' and e['ref'] == ref(composer)]
        self.assertEqual(told[-1].split('\n')[0], 'line0' + 'x' * 100)   # its last word told

    def conversation(self, messages=5, blocks=20):
        """Signal's conversation pane: a list of messages over the composer."""
        composer, _, _ = self.composer_of(blocks)
        items = [Node('list item', name='m%d' % i, states={'showing'}) for i in range(messages)]
        pane = Node('section', states={'showing'}, children=[Node('list', states={'showing'}, children=items), composer])
        return pane, composer

    def test_a_subtree_the_app_doesnt_answer_is_late_and_one_cut_short_is_partial(self):
        # G2/G3: a timeout answers late; a walk cut short by its own bound is a partial answer,
        # truncated, under which the viewer's warm-up goes on. A record read after the walk that is
        # late (a region's text, put together from its parts) is left out, the walk truncated.
        pane, composer = self.conversation()
        srv = self.server(adapter(FakeBus('Chromium', Node('frame', states={'showing'}, children=[pane]))))
        ask = lambda i, limit: srv.answer(json.dumps({'id': i, 'op': 'subtree', 'ref': ref(pane), 'limit': limit}).encode())
        reply = ask(1, 3)
        self.assertEqual(([r['ref'] for r in reply['records']][:1], len(reply['records']), reply['truncated']),
                         ([ref(pane)], 3, True))
        self.assertNotIn('late', reply)
        for part in composer.kids:
            part.late.add('GetText')
        reply = ask(2, 200)
        self.assertTrue(reply['truncated'])
        self.assertIn(ref(pane), [r['ref'] for r in reply['records']])
        self.assertNotIn(ref(composer), [r['ref'] for r in reply['records']])
        pane.late.add('GetChildren')
        self.assertEqual(ask(3, 200), {'id': 3, 'late': True})

    def test_focus_and_typing_in_a_part_push_a_region_whose_text_holds_the_parts(self):
        # A focusable part of Signal's composer: the composer, whose text is put together from its
        # parts, is what a reader hears.
        composer, para, first, para2, second = self.composer_of_blocks()
        first.states |= {'focusable', 'focused'}
        srv = self.server(adapter(FakeBus('Chromium', Node('frame', children=[composer]))))
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', first, 1))
        srv.tick(now=1.0)
        told = [(e['ref'], e.get('value'), e.get('flat')) for e in self.sent if e['event'] == 'text']
        self.assertIn((ref(composer), 'hi\nyo', True), told)

    def test_focus_and_typing_in_a_qt_combo_box_line_edit_are_the_line_edits(self):
        # Qt marks an editable combo box editable, and its line edit too, which takes the focus.
        # The combo box has no Text interface: its line edit is the text field.
        line = Node('text', states={'showing', 'editable', 'focusable'}, text='ab')
        combo = Node('combo box', name='Zoom to', states={'showing', 'editable'}, children=[line])
        srv = self.server(adapter(FakeBus('Qt', Node('frame', children=[combo]))))
        srv.connected = True
        line.states.add('focused')
        srv.on_event(event('object:state-changed:focused', line, 1))
        srv.tick(now=1.0)
        [focus] = [e for e in self.sent if e['event'] == 'focus']
        self.assertEqual((focus['ref'], focus['role'], focus['value'], focus['length']),
                         (ref(line), 'AXTextField', 'ab', 2))
        self.assertNotIn(ref(combo), [e.get('ref') for e in self.sent if 'value' in e])
        self.sent.clear()
        line.contents = 'abc'
        srv.on_event(event('object:text-changed:insert', line))
        srv.tick(now=2.0)
        self.assertEqual([(e['ref'], e['value']) for e in self.sent if e['event'] == 'text'], [(ref(line), 'abc')])

    def test_typing_in_a_region_asks_nothing_above_it(self):
        # Review minor M6: the composer is the region itself; nothing above it is asked per key.
        composer, para, first, para2, second = self.composer_of_blocks()
        frame = Node('frame', children=[composer])
        srv = self.server(adapter(FakeBus('Chromium', frame)))
        srv.connected = True
        srv.on_event(event('object:state-changed:focused', composer, 1))
        srv.tick(now=1.0)
        bus = srv.adapter.bus
        bus.asked.clear()
        srv.on_event(event('object:text-caret-moved', composer, 1))
        self.assertNotIn(frame.path, [c[1] for c in bus.asked])

    def test_focus_on_a_list_item_whose_list_has_gone_is_still_told(self):
        item = Node('list item', name='Alice', states={'focused', 'focusable', 'showing'})
        listed = Node('list', states={'showing'}, children=[item])
        srv = self.connected(listed)
        listed.states.add('gone')
        srv.on_event(event('object:state-changed:focused', item, 1))
        sent = self.pushed(srv)
        focus = [e for e in sent if e['event'] == 'focus']
        self.assertEqual(len(focus), 1)
        self.assertEqual((focus[0]['ref'], focus[0]['role']), (ref(item), 'AXGroup'))

    def test_a_text_event_already_sent_is_not_repeated_by_the_caret_move(self):
        node, srv = self.focused_field()
        node.contents = 'a'
        srv.on_event(event('object:text-changed:insert', node))
        srv.on_event(event('object:text-caret-moved', node, 1))
        srv.tick(now=2.0)
        self.assertEqual(sorted(e['event'] for e in self.sent), ['caret', 'text'])

    def test_caret_events_outside_the_focused_element_are_dropped(self):
        node = Node('entry', name='Elsewhere', text='x')
        srv = self.server(adapter(FakeBus('Qt', Node('frame', children=[node]))))
        srv.connected = True
        srv.on_event(event('object:text-caret-moved', node))
        srv.tick(now=1.0)
        self.assertEqual(self.sent, [])

    def connected(self, *nodes):
        srv = self.server(adapter(FakeBus('Qt', Node('frame', children=list(nodes)))))
        srv.connected = True
        return srv

    def pushed(self, srv):
        srv.tick(now=1.0)
        out, self.sent[:] = list(self.sent), []
        return out

    def test_state_event_carries_state_and_on(self):
        node = Node('button', name='OK')
        srv = self.connected(node)
        srv.on_event(event('object:state-changed:showing', node, 1))
        srv.on_event(event('object:state-changed:enabled', node, 0))
        self.assertEqual(self.pushed(srv), [{'event': 'state', 'ref': ref(node), 'state': 'showing', 'on': True},
                                            {'event': 'state', 'ref': ref(node), 'state': 'enabled', 'on': False}])
        for state in ('checked', 'selected', 'expanded'):
            srv.on_event(event('object:state-changed:' + state, node, 1))
        self.assertEqual([e['state'] for e in self.pushed(srv)], ['checked', 'selected', 'expanded'])

    def test_focus_changes_are_state_events_too(self):
        node = Node('entry', name='Email', states={'focused'}, text='x')
        srv = self.connected(node)
        srv.on_event(event('object:state-changed:focused', node, 1))
        self.assertEqual(sorted((e['event'], e.get('on')) for e in self.pushed(srv)),
                         [('focus', None), ('state', True)])
        srv.on_event(event('object:state-changed:focused', node, 0))
        self.assertEqual(self.pushed(srv), [{'event': 'state', 'ref': ref(node), 'state': 'focused', 'on': False}])

    def test_window_event_on_create_and_destroy(self):
        node = Node('dialog', name='Settings')
        srv = self.connected(node)
        srv.on_event(event('window:create', node))
        self.assertEqual(self.pushed(srv), [{'event': 'window', 'ref': ref(node), 'opened': True}])
        srv.on_event(event('window:destroy', node))
        self.assertEqual(self.pushed(srv), [{'event': 'window', 'ref': ref(node), 'opened': False}])

    def test_children_changed_names_the_parent_once_per_burst(self):
        node = Node('list')
        srv = self.connected(node)
        for i in range(100):
            srv.on_event(event('object:children-changed:add', node, i))
        self.assertEqual(self.pushed(srv), [{'event': 'children', 'ref': ref(node)}])

    def test_name_and_description_changes_carry_the_record_anywhere_in_the_app(self):
        node = Node('label', name='Old', text='Old')
        srv = self.connected(node)
        node.name = 'New'
        srv.on_event(event('object:property-change:accessible-name', node))
        [pushed] = self.pushed(srv)
        self.assertEqual((pushed['event'], pushed['ref'], pushed['label']), ('name', ref(node), 'New'))
        node.description = 'Help'
        srv.on_event(event('object:property-change:accessible-description', node))
        self.assertEqual(self.pushed(srv)[0]['description'], 'Help')

    def test_a_label_changing_fast_is_read_once_when_its_event_is_sent(self):
        node = Node('label', name='0:00', text='0:00')
        frame = Node('frame', children=[node])
        bus = FakeBus('Qt', frame)
        srv = self.server(adapter(bus))
        srv.connected = True
        for second in range(10):   # a call timer
            node.name = '0:%02d' % second
            srv.on_event(event('object:property-change:accessible-name', node))
        self.assertEqual(bus.rounds, [])   # nothing asked until the coalesced event goes
        [pushed] = self.pushed(srv)
        self.assertEqual((pushed['event'], pushed['ref'], pushed['label']), ('name', ref(node), '0:09'))
        self.assertLessEqual(len(bus.rounds), 2)

    def test_a_name_event_for_an_element_gone_by_then_is_dropped(self):
        node = Node('label', name='Old', text='Old')
        srv = self.connected(node)
        srv.on_event(event('object:property-change:accessible-name', node))
        node.states.add('gone')
        self.assertEqual(self.pushed(srv), [])

    def test_every_event_kind_is_listened_for(self):
        names = {name for name, _ in a11y.EVENT_KINDS}
        self.assertTrue({'object:children-changed', 'object:state-changed:showing',
                         'object:state-changed:enabled', 'object:state-changed:checked',
                         'object:state-changed:selected', 'object:state-changed:expanded',
                         'object:state-changed:focused', 'object:property-change:accessible-name',
                         'object:property-change:accessible-description', 'window:create',
                         'window:destroy'} <= names, names)

    def test_nothing_is_pushed_while_no_viewer_is_connected(self):
        node = Node('list')
        srv = self.server(adapter(FakeBus('Qt', Node('frame', children=[node]))))
        srv.on_event(event('object:children-changed:add', node))
        srv.on_event(event('window:create', node))
        self.assertEqual(self.pushed(srv), [])


if __name__ == '__main__':
    unittest.main()
