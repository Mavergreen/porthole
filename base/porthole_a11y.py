#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest; the core is pure and also tested on the Mac
"""porthole-a11y: answers the Mac viewer's accessibility questions about a Linux app's AT-SPI tree.

The core (records, requests, event coalescing) is pure. All AT-SPI access goes through an adapter
and the accessible objects it hands back, both duck-typed. AtspiAdapter is the real one: it speaks
AT-SPI's D-Bus interfaces through a bus object (GioBus in the guest). Only main() imports gi and
pyatspi, so the core and the adapter also run, against fakes, on the Mac.

Usage (in the guest, as the app user, with the AT-SPI bus up):
    python3 porthole_a11y.py [/run/user/1000/porthole-a11y.sock] [--structure PATH]
The socket speaks JSON lines: a request {"id": int, "op": str, ...} gets one reply with that id;
pushed events carry no id: {"event": "focus"|"caret"|"text"|"name", ...the element's record},
{"event": "children", "ref": parent}, {"event": "state", "ref", "state", "on": bool},
{"event": "window", "ref", "opened": bool} and {"event": "confirm", "window", "path", "ref",
"record"}.

Saved structure (porthole_a11y_structure.py, kept at --structure, by default STRUCTURE_PATH):
{"op": "provisional", "xid": X} fetches the window's top two levels live and, if they match a
structure saved on an earlier launch, answers its nodes, {"records": [{"path", "role", "subrole",
"label", "frame", "children": [paths]}]}, else {"records": []}. A "confirm" event then follows for
each path, naming the window's ref: its live ref and record (whose children are only those
showing), or nulls for gone. A window the viewer asked about is remembered from each `subtree` of
it (and from the confirm walk). The store is written at most once a minute, and at quit: SIGTERM,
or the app's exit, which arrives as SIGTERM too.

Adapter:
    resolve(ref) -> Accessible | None      None for an unknown ref
    window(xid, popup=False) -> Accessible | None
                                           the AT-SPI window for an X window id; for a popup
                                           (override-redirect), its menu, list or window object
    hit(xid, x, y) -> Accessible | None    deepest element at a root-coordinate point
    focused() -> Accessible | None
    subtree(acc, limit) -> ([(Accessible, parent or None, children)], truncated)    optional
                                           as the core's own walk, but in fewer round trips
    frames(accs) -> [(x, y, w, h) | None | GONE | LATE]
                                           optional: each one's extents; GONE for one no longer
                                           there (an acc of None included), LATE for one that
                                           didn't answer in time, None for one there without a
                                           box

Accessible (attributes unless marked as a call):
    ref, role_name, name, description, states: set[str], child_count, actions: list[str],
    caret: int | None, selection: (int, int) | None, value: float | None, alive: bool,
    landmark: str | None                    a landmark's kind (its ARIA role), else None,
    parent: Accessible | None
    extents() -> (x, y, w, h)               root coordinates
    children() -> list[Accessible]
    text() -> str | None                    None for non-text elements
    range_extents(start, end) -> (x, y, w, h)
    offset_at(x, y) -> int                  root-coordinate point
    set_value(text) -> (ok, typed)          typed: it fell back to typing the text
    set_selection(start, end), press(), grab_focus() -> bool

An object that dies mid-question may raise Gone from any of these; a question the app doesn't
answer in time raises Timeout. Offsets on the wire are code
points. A password element never reveals its text, caret or selection (only its length).

A record fetches text only for TEXT_ROLES and editable elements, and an ancestor in a hit or focus chain is only a
brief (ref, role, subrole, label, extents): one reply must not carry a web page's text, let alone
several times over, and each thing asked of the app costs it a D-Bus call. `children` answers
refs only; the viewer asks for each child's record when it needs it. An adapter may offer
ancestry(acc) -> [ancestors, nearest first] to fetch a chain in fewer round trips.

`subtree` answers, breadth first, the records of the showing elements under a ref (the ref's own
first), each with its AT-SPI role (atspi_role), its parent's ref and all its children's refs,
showing or not (a `label` also says what it labels: label_for, from its relation set). An
element is included, and looked under, only if it is showing. The limit counts records.
`subtree` and `extents` are background fetches nothing waits on: they get BATCH_DEADLINE rather
than a round's, and answer what they gathered by then (truncated, or late extents). A walk cut
short, by its limit or its deadline, is a partial answer, truncated; one whose root didn't answer
in time is late. A record read after the walk that was late (an editable region's text, put
together from its parts) is left out, and the walk truncated.

`snapshot` ({"xid"}) is a check's view of a window (porthole check-a11y): the same walk under the
X window's AT-SPI window, reduced to porthole_a11y_check's string-free schema (reduce_records):
{"snapshot": node}, plus "partial": true for a walk cut short; no window there answers gone. It
holds no name, text or value, only whether a node is named and its text's length and lines; a
role, state or action name outside porthole_a11y_vocabulary.json is "other". It is
background work too.

Gone and late are never the same answer. A question about a node that has left the app answers
{"gone": true}: its own object said so, never a part of it read on the way. One the app didn't
answer in time, {"late": true}. `extents` answers each ref's box (null for one there without a
box) and lists the refs gone and late apart: {"extents": {ref: box | null}, "gone": [refs],
"late": [refs]}. A ref that came back gone is never asked about again (Graves): its questions
answer gone at once, until a new connection (the viewer's reset), an event from it, or an answer
that shows it alive.

Within a round, no more than MAX_IN_FLIGHT calls into one app wait for its answer at once: the
rest wait their turn, first asked first sent (GioBus.many), and a round's deadline grows with its
size (round_deadline). The bound is per round: calls a round gave up on at its deadline were sent
all the same, and the app still answers them while the next round sends its own. Requests waiting together are answered
a request at a time, what a reader waits on first (BACKGROUND_OPS after), first come first served
within each kind; events and new requests are taken in between.
"""

import argparse
import collections
import functools
import json
import math
import os
import socket
import subprocess
import sys
import time
import types

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
import porthole_a11y_structure as structure  # noqa: E402  (copied beside this file in the image)

ROLE_MAP = {
    'entry': 'AXTextField',
    'password text': 'AXTextField',
    'text': 'AXTextField',          # multi-line text is AXTextArea, see mac_role()
    'push button': 'AXButton',
    'button': 'AXButton',           # libatspi 2.56's name for a push button
    'check box': 'AXCheckBox',
    'radio button': 'AXRadioButton',
    'combo box': 'AXPopUpButton',
    'link': 'AXLink',
    'label': 'AXStaticText',
    'static': 'AXStaticText',
    'image': 'AXImage',
    'list': 'AXList',
    'list box': 'AXList',
    'list item': 'AXGroup',         # a row in a list, table or outline, see mac_role()
    'table': 'AXTable',
    'table row': 'AXRow',
    'tree': 'AXOutline',
    'tree table': 'AXOutline',
    'tree item': 'AXRow',
    'table cell': 'AXCell',
    'page tab': 'AXRadioButton',
    'page tab list': 'AXTabGroup',
    'slider': 'AXSlider',
    'scroll pane': 'AXScrollArea',
    # Not AXWebArea: 10.9's VoiceOver takes one for WebKit's and asks it what only WebKit answers.
    'document web': 'AXGroup',
    'document frame': 'AXGroup',
    'frame': 'AXGroup',
    'dialog': 'AXGroup',
    'window': 'AXGroup',
    'menu bar': 'AXMenuBar',
    'menu': 'AXMenu',
    'popup menu': 'AXMenu',
    'menu item': 'AXMenuItem',
    'check menu item': 'AXMenuItem',
    'radio menu item': 'AXMenuItem',
}
SUBROLE_MAP = {'password text': 'AXSecureTextField', 'page tab': 'AXTabButton'}
# A landmark's kind (its ARIA role, Chromium's xml-roles attribute) as WebKit on 10.9 gives it, so
# VoiceOver lists it in its Landmarks rotor. Kinds 10.9 has no subrole for (region, form) stay groups.
LANDMARK_SUBROLES = {'main': 'AXLandmarkMain', 'navigation': 'AXLandmarkNavigation',
                     'banner': 'AXLandmarkBanner', 'complementary': 'AXLandmarkComplementary',
                     'contentinfo': 'AXLandmarkContentInfo', 'search': 'AXLandmarkSearch',
                     'application': 'AXLandmarkApplication'}
TEXT_ROLES = frozenset(('entry', 'password text', 'text', 'label', 'static', 'terminal',
                        'paragraph', 'heading', 'caption'))
TOGGLE_ROLES = ('check box', 'radio button', 'toggle button', 'check menu item', 'radio menu item')
MAX_ANCESTORS = 1024   # deeper than any real tree (a web page's divs pass 64); ends a cycle
MAX_EDITABLE_DEPTH = 16   # how far up from a typing event's part to look for the focused editable
EMBEDDED = '\ufffc'   # AT-SPI's object replacement character: a child, in its parent's text


class Gone(Exception):
    """The accessible object no longer exists: `ref`, the object whose own call said so, where
    known. Only that ref is gone: a part of a region vanishing mid-read is not the region."""

    def __init__(self, ref=None):
        super().__init__(ref)
        self.ref = ref


class Timeout(Exception):
    """The app did not answer in time: the question has no answer, not an empty one."""


# What frames() says of a node instead of its box.
GONE, LATE = 'gone', 'late'
GRAVES_LIMIT = 4096   # refs remembered gone: more than a chat switch, a whole window, lets go


class Graves:
    """The refs that came back gone, the latest GRAVES_LIMIT of them: never asked about again.
    Asking Qt about a path it no longer has costs its GUI thread a lookup and a log line each time
    (Zoom: 20,283 over one call, then a crash). One for the service's client, not one a window
    (the viewer keeps one a window): a ref evicted past the limit costs one more question. A ref
    goes in only when its own object said it is gone (L1), and comes out when the app speaks of
    it, or an answer shows it alive (Server._dig_up)."""

    def __init__(self, limit=GRAVES_LIMIT):
        self.limit, self._refs = limit, {}

    def add(self, ref):
        self._refs.pop(ref, None)
        self._refs[ref] = True
        while len(self._refs) > self.limit:
            del self._refs[next(iter(self._refs))]

    def discard(self, ref):
        self._refs.pop(ref, None)

    def clear(self):
        self._refs.clear()

    def __contains__(self, ref):
        return ref in self._refs

    def __len__(self):
        return len(self._refs)


def is_password(acc):
    return acc.role_name == 'password text' or 'password' in acc.states


def _known_parent(acc):
    """The parent where it is known without asking the app (a walk's, or one already fetched);
    None otherwise."""
    known = getattr(acc, 'known_parent', None)
    return (known() or None) if known is not None else acc.parent


def _known(acc, what):
    """An element's role_name or states where already fetched, else None: never a round trip."""
    known = getattr(acc, 'known', None)
    return known(what) if known is not None else getattr(acc, what)


def is_editable_part(acc):
    """Inside an editable region: editable, under an editable parent. Blink and Gecko mark every
    node of a contenteditable so; its text is the region's, and only the region is a text field."""
    if 'editable' not in acc.states:
        return False
    parent = _known_parent(acc)
    states = _known(parent, 'states') if parent is not None else None
    return bool(states) and 'editable' in states


FIELD_ROLES = frozenset(('entry', 'text', 'password text'))


def has_text(acc):
    """A text role, or the root of anything the user can type in (a contenteditable is a section
    or a page); never a part of one, but for a field of its own that takes focus inside one (Qt's
    editable combo box, whose line edit holds the text: the combo box has none)."""
    if 'editable' in acc.states:
        return not is_editable_part(acc) or (acc.role_name in FIELD_ROLES and 'focusable' in acc.states)
    return acc.role_name in TEXT_ROLES


ROW_PARENTS = frozenset(('AXList', 'AXOutline', 'AXTable'))   # what a list item is a row of


def mac_role(acc):
    """-> (role, subrole or None)"""
    role, states = acc.role_name, acc.states
    if ('editable' in states and not is_editable_part(acc)) or role == 'text':
        # whatever its role: so typing in it is heard
        if 'multi line' in states and not is_password(acc):
            return 'AXTextArea', None
        return 'AXTextField', SUBROLE_MAP.get(role)
    if role == 'list item':   # a row only where its list is known already: a walk corrects it
        parent = _known_parent(acc)
        if parent is not None and ROLE_MAP.get(_known(parent, 'role_name')) in ROW_PARENTS:
            return 'AXRow', None
    if role == 'landmark':
        kind = (acc.landmark or '').split()
        return 'AXGroup', LANDMARK_SUBROLES.get(kind[0]) if kind else None
    return ROLE_MAP.get(role, 'AXGroup'), SUBROLE_MAP.get(role)


INLINE_ROLES = frozenset(('link', 'image', 'static', 'label', 'text', 'icon'))   # in a line, not a block
# What a non-editable island inside an editable region (a Quill embed: a mention) starts a line
# for; anything else, a generic section included, sits in its line.
BLOCK_ROLES = frozenset(('paragraph', 'heading', 'list', 'list item', 'table', 'block quote', 'caption',
                         'separator', 'form', 'article', 'document web', 'document frame'))
MAX_FLAT_NODES = 200   # parts of one editable region its text is put together from
IMAGE_ROLES = frozenset(('image', 'icon'))   # a part that is one thing, by its name


class Flat:
    """An editable region's text as a reader reads it, where the toolkit gives the region's own
    text as an object character per part (Chromium: one per block of a contenteditable): its
    parts' text, in order, blocks on lines of their own, an empty block an empty line. A part with
    no text of its own (an emoji's image) is its name, or an object character for none. The
    placeholder Signal's composer shows beside the text is no part of it. Also where each part's
    offsets fall in it, and the caret and selection the parts report, placed in it."""

    def __init__(self):
        self._chars = []        # the text, a character at a time
        self._origin = []       # each character's (part, offset in the part's text), None for a line break
        self._empty = {}        # where an empty block's line is -> (that block, 0)
        self.empties = set()    # the empty blocks: their offset 0 is their start and their end
        self.places = {}        # part ref -> where each of its offsets (and its end) falls in the text
        self.inside = {}        # (part ref, offset of an object character) -> the part it stands for
        self.parts = {}         # part ref -> the part
        self.up = {}            # part ref -> (the part holding it, its object character's offset there)
        self.texts = {}         # part ref -> its own text
        self.selections = {}    # part ref -> the selection it reports, where not empty
        self.placeholder = []   # the placeholder's text
        self._break = False     # a block began or ended: the next character starts a line
        self._open = False      # an empty line was made: the next character starts another
        self._lines = False     # a line has begun
        self.caret = self.selection = None

    @property
    def text(self):
        return ''.join(self._chars)

    def _separated(self):
        """Whether the next character goes on a new line."""
        return self._lines and (self._open or (self._break and bool(self._chars) and self._chars[-1] != '\n'))

    def next_at(self):
        """Where the next character will fall."""
        return len(self._chars) + (1 if self._separated() else 0)

    def _emit(self, ch, origin):
        if self._separated():
            self._chars.append('\n')
            self._origin.append(None)
        self._break = self._open = False
        self._lines = True
        self._chars.append(ch)
        self._origin.append(origin)

    def empty_line(self, ref):
        """A block with no text (Chromium gives Quill's empty <p> its <br> as "\n"): a line of its
        own, and none at all when it is the region's only one; no line break after it until
        something follows."""
        if self._lines and (self._open or (self._break and (not self._chars or self._chars[-1] != '\n'))):
            self._chars.append('\n')
            self._origin.append(None)
        self._lines = self._open = True
        self._break = False
        self._empty.setdefault(len(self._chars), (ref, 0))
        self.empties.add(ref)

    def locate(self, offset):
        """The (part, offset in its text) a range starting at a reader's offset starts at: a line
        break is the next line's start. None for an empty text."""
        offset = max(0, min(offset, len(self._chars)))
        if offset in self._empty:
            return self._empty[offset]
        for i in range(offset, len(self._origin)):
            if self._origin[i] is not None:
                return self._origin[i]
        return self.locate_end(offset)

    def locate_end(self, offset):
        """...a range ending at it ends at: just after the character before it, so a line break
        is the end of its line; an empty line is its block's start."""
        offset = max(0, min(offset, len(self._chars)))
        if offset in self._empty:
            return self._empty[offset]
        for i in range(offset - 1, -1, -1):
            if self._origin[i] is not None:
                part, at = self._origin[i]
                return part, at + 1
            if i in self._empty:
                return self._empty[i]
        return self.locate(offset) if offset < len(self._origin) else None

    def locate_caret(self, offset):
        """...a caret at it is at: what is there, but at a line break the end of its line."""
        at = max(0, min(offset, len(self._chars)))
        if at not in self._empty and at < len(self._origin) and self._origin[at] is not None:
            return self._origin[at]
        return self.locate_end(at)

    def lift(self, at, top, start):
        """A range's start (or end) in a part, said in `top`'s own offsets: possible only where it
        is at the very start (or end) of each part between, as an outer part's offsets count each
        inner part whole. None where it can't be said there."""
        ref, offset = at
        for _ in range(MAX_EDITABLE_DEPTH):
            if ref == top:
                return offset
            whole = 0 if start or ref in self.empties else len(self.texts.get(ref, ''))
            if offset != whole or ref not in self.up:
                return None
            ref, i = self.up[ref]
            offset = i if start else i + 1
        return None

    def holders(self, ref):
        """The part and those holding it, nearest first."""
        out = [ref]
        while out[-1] in self.up and len(out) <= MAX_EDITABLE_DEPTH:
            out.append(self.up[out[-1]][0])
        return out


def _part_fields(acc):
    """(text, caret, selection) of a part, read together where the adapter can."""
    part = getattr(acc, 'part', None)
    if part is not None:
        return part()
    return acc.text(), acc.caret, acc.selection


def _is_placeholder(node, text, depth):
    """A hint beside a region's text (Signal's composer): a block of static text that isn't
    editable, directly in the region. Text that isn't editable anywhere else in it (a mention,
    an embed) is the region's text."""
    return (depth == 1 and 'editable' not in node.states and node.role_name not in INLINE_ROLES
            and bool(text) and EMBEDDED not in text)


def flat_text(acc):
    """The Flat text of an editable region whose own text holds object characters, else None."""
    if 'editable' not in acc.states or is_password(acc):
        return None
    text, caret, selection = _part_fields(acc)
    if not text or EMBEDDED not in text:
        return None
    flat, budget, held = Flat(), [MAX_FLAT_NODES], []   # held: (depth, ref, caret)
    cut = []   # the budget ran out: said once

    def walk(node, text, caret, selection, depth, keep):
        budget[0] -= 1
        flat.parts[node.ref] = node
        flat.texts[node.ref] = text
        held.append((depth, node.ref, caret))
        if selection and selection[0] != selection[1]:
            flat.selections[node.ref] = selection
        if (keep and depth and 'editable' in node.states and node.role_name not in INLINE_ROLES
                and text in ('', '\n')):
            flat.empty_line(node.ref)
            flat.places[node.ref] = [len(flat._chars)] * (len(text) + 1)
            return
        embedded = []
        count = text.count(EMBEDDED)
        if count and budget[0] > 0:
            kids = node.children()
            if len(kids) != count:   # text leaves (Chromium's statics) are in the text itself
                kids = [k for k in kids if k.role_name not in ('static', 'text')] or kids
            embedded = kids[:count]
            prefetch = getattr(node, 'prefetch_parts', None)
            if prefetch is not None:
                prefetch(embedded)
        places, at = [], 0
        for i, ch in enumerate(text):
            if ch != EMBEDDED:
                places.append(flat.next_at() if keep else len(flat._chars))
                if keep:
                    flat._emit(ch, (node.ref, i))
                else:
                    flat.placeholder.append(ch)
                continue
            child = embedded[at] if at < len(embedded) else None
            at += 1
            if child is None or budget[0] <= 0:
                if budget[0] <= 0 and not cut:
                    cut.append(True)
                    log('an editable region of more than %d parts: the rest of its text is left out'
                        % MAX_FLAT_NODES)
                places.append(len(flat._chars))
                continue
            flat.inside[(node.ref, i)] = child
            flat.up[child.ref] = (node.ref, i)
            ctext, ccaret, cselection = _part_fields(child)
            if ctext is None or is_password(child) or (not ctext and child.role_name in IMAGE_ROLES):
                # No text of its own (an image, even one whose Text answers ''), or a secret: one
                # thing in its line, by its name.
                places.append(flat.next_at() if keep else len(flat._chars))
                atom = EMBEDDED if is_password(child) else (child.name or '').strip() or EMBEDDED
                for c in atom:
                    if keep:
                        flat._emit(c, (node.ref, i))
                    else:
                        flat.placeholder.append(c)
                continue
            inner = keep and not _is_placeholder(child, ctext, depth + 1)
            block = inner and (child.role_name not in INLINE_ROLES if 'editable' in child.states
                               else child.role_name in BLOCK_ROLES)
            flat._break = flat._break or block
            places.append(flat.next_at() if inner else len(flat._chars))
            walk(child, ctext, ccaret, cselection, depth + 1, inner)
            flat._break = flat._break or block
        places.append(len(flat._chars))
        flat.places[node.ref] = places

    walk(acc, text, caret, selection, 0, True)
    flat._break = False

    def place(ref, offset):
        places = flat.places.get(ref)
        return None if places is None or offset is None or offset < 0 else places[min(offset, len(places) - 1)]

    # The caret is the deepest part's that reports one: an outer part's offset only names the
    # object character of the part it is in.
    for depth, ref, caret in sorted(held, key=lambda h: -h[0]):
        if caret is not None and caret >= 0:
            flat.caret = place(ref, caret)
            break
    flat.selection = _flat_selection(flat, place)
    flat.placeholder = ''.join(flat.placeholder).strip() or None
    return flat


def _flat_selection(flat, place):
    """The selection the parts report, placed in the Flat text: from the outermost parts that
    report one (an outer part's selection counts each inner part it touches whole), each end
    taken down into the inner part it falls in where that reports one; the earliest start and
    the latest end of those."""
    tops = [ref for ref in flat.selections
            if not any(up in flat.selections for up in flat.holders(ref)[1:])]
    starts, ends = [], []
    for top in tops:
        for end in (False, True):
            ref, offset = top, flat.selections[top][1 if end else 0]
            for _ in range(MAX_EDITABLE_DEPTH):
                i = offset - 1 if end else offset
                child = flat.inside.get((ref, i))
                if child is None or child.ref not in flat.selections:
                    break
                ref, offset = child.ref, flat.selections[child.ref][1 if end else 0]
            (ends if end else starts).append(place(ref, offset))
    starts, ends = [p for p in starts if p is not None], [p for p in ends if p is not None]
    return (min(starts), max(ends)) if starts and ends else None


def reader_text(acc):
    """(text a reader reads, its Flat where it was put together from parts, else None)."""
    flat = flat_text(acc) if has_text(acc) else None
    return (flat.text, flat) if flat is not None else (acc.text(), None)


def _all_actions(acc):
    """Its actions' names, '' where none names one (an adapter's all_actions; else its actions)."""
    names = getattr(acc, 'all_actions', None)
    return acc.actions if names is None else names


def record(acc, blanks=False):
    """An element's record. With `blanks`, its actions keep the ones no name was found for, as ''
    (a check's snapshot counts them); the viewer's never do: an empty name says nothing it can use."""
    role, subrole = mac_role(acc)
    text, flat = reader_text(acc) if has_text(acc) else (None, None)
    length = len(text) if text is not None else None
    secret = is_password(acc)
    value = None
    if not secret:
        if text is not None:
            value = text
        elif acc.value is not None:
            value = acc.value
        elif acc.role_name in TOGGLE_ROLES:
            value = 1 if 'checked' in acc.states else 0
    hidden = secret or text is None
    selection = None if hidden else (flat.selection if flat is not None else acc.selection)
    caret = None if hidden else (flat.caret if flat is not None else acc.caret)
    # flat: its text is put together from its parts, and holds theirs (the viewer tells focus and
    # typing on a part there).
    extra = {} if flat is None else {'flat': True, **({'placeholder': flat.placeholder} if flat.placeholder else {})}
    return {
        'ref': acc.ref, 'role': role, 'subrole': subrole, 'atspi_role': acc.role_name,
        'label': acc.name, 'description': acc.description,
        'value': value,
        'extents': list(acc.extents()),
        'states': sorted(acc.states),
        'child_count': acc.child_count,
        'actions': _all_actions(acc) if blanks else [a for a in acc.actions if a],
        'length': length,
        'caret': caret,
        'selection': None if selection is None else list(selection),
        **extra,
    }


def brief(acc):
    """An ancestor's record: enough to place it and name it."""
    role, subrole = mac_role(acc)
    return {'ref': acc.ref, 'role': role, 'subrole': subrole, 'label': acc.name,
            'extents': list(acc.extents())}


# --- Requests ---------------------------------------------------------------

class BadRequest(Exception):
    pass


def _field(request, name, kind):
    value = request.get(name)
    if kind is int:
        ok = isinstance(value, int) and not isinstance(value, bool)
    elif kind is float:
        ok = isinstance(value, (int, float)) and not isinstance(value, bool)
    else:
        ok = isinstance(value, kind)
    if not ok:
        raise BadRequest('missing or invalid %r' % name)
    return value


def _live(adapter, ref):
    acc = adapter.resolve(ref)
    if acc is None or not acc.alive:
        raise Gone(ref)
    return acc


def _gone_itself(adapter, ref):
    """Whether `ref`'s own object says it is gone: asked of it alone (a Timeout is no answer)."""
    acc = adapter.resolve(ref)
    return acc is None or not acc.alive


def _chain(acc, adapter):
    ancestry = getattr(adapter, 'ancestry', None)
    if ancestry is not None:
        return ancestry(acc)
    out, seen = [], {acc.ref}
    parent = acc.parent
    while parent is not None and parent.ref not in seen and len(out) < MAX_ANCESTORS:
        seen.add(parent.ref)
        out.append(parent)
        parent = parent.parent
    return out


def _with_ancestors(acc, adapter):
    if acc is None:
        return {'element': None, 'ancestors': []}
    chain = _chain(acc, adapter)
    return {'element': record(acc), 'ancestors': [brief(a) for a in chain]}


def _clamp(text, start, end):
    n = len(text)
    start, end = max(0, min(start, n)), max(0, min(end, n))
    return start, max(start, end)


def _op_window(request, adapter):
    xid = _field(request, 'xid', int)
    popup = request.get('popup', False)
    if not isinstance(popup, bool):
        raise BadRequest("invalid 'popup'")
    acc = adapter.window(xid, popup=True) if popup else adapter.window(xid)
    if acc is None:
        return {'ref': None}
    return {'ref': acc.ref, 'element': record(acc)}


def _op_element(request, adapter):
    return {'element': record(_live(adapter, _field(request, 'ref', str)))}


def _op_children(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    return {'children': [c.ref for c in acc.children()]}


def _op_hit(request, adapter):
    xid, x, y = _field(request, 'xid', int), _field(request, 'x', float), _field(request, 'y', float)
    return _with_ancestors(adapter.hit(xid, x, y), adapter)


def _op_focus(request, adapter):
    return _with_ancestors(adapter.focused(), adapter)


def _walk_rounds(root, limit, depth=None):
    """Breadth first through what is showing, BATCH_CHUNK elements a round, yielding between
    rounds, and no further below root than `depth` levels where it is given: returns
    ([(acc, parent, children)], truncated)."""
    if not root.alive:
        raise Gone(root.ref)
    out, queue = [], [(root, None, 0)]
    while queue:
        acc, parent, level = queue.pop(0)
        if 'showing' not in acc.states:
            continue
        if len(out) == limit:
            return out, True
        kids = acc.children()
        out.append((acc, parent, kids))
        if depth is None or level < depth:
            queue.extend((kid, acc, level + 1) for kid in kids)
        if len(out) % BATCH_CHUNK == 0 and queue:
            yield
    return out, False


def finish(walk):
    """What a walk a round at a time returns, walked without pausing."""
    try:
        while True:
            next(walk)
    except StopIteration as done:
        return done.value


def walk_records(adapter, root, limit, deadline=None, depth=None, unsure=None, blanks=False):
    """subtree_records a round at a time: a generator that yields between rounds, so the loop can
    serve others meanwhile (send it the seconds it was paused, which don't count against its
    deadline), and returns ([records], truncated). An adapter offers subtree_rounds(root, limit,
    deadline, depth) to walk in its own rounds, each one round trip; what it found it asked but
    had no full answer from by the deadline comes with no children (None), gets no record, and
    is added to `unsure` where that set is given. So is one whose record, read after the walk (an
    editable region's text, put together from its parts), was late: the walk is then truncated."""
    rounds = getattr(adapter, 'subtree_rounds', None)
    if rounds is not None:
        deadline = BATCH_DEADLINE if deadline is None else deadline
        found, truncated = yield from rounds(root, limit, deadline, depth=depth)
    else:
        found, truncated = yield from _walk_rounds(root, limit, depth)
    late = []
    records = _records_of([n for n in found if n[2] is not None], late, blanks)
    if unsure is not None:
        unsure.update(acc.ref for acc, _, kids in found if kids is None)
        unsure.update(late)
    return records, truncated or bool(late)


def subtree_records(adapter, root, limit, deadline=None, depth=None, blanks=False):
    """([record with its AT-SPI role, children and parent], truncated) under root, by `deadline`
    seconds (BATCH_DEADLINE by default) where the adapter keeps one, and no further below root
    than `depth` levels where it is given (a record there still lists its children). A record late
    is left out, and the walk truncated. `blanks` as record()'s."""
    return finish(walk_records(adapter, root, limit, deadline, depth, blanks=blanks))


def _records_of(found, late=None, blanks=False):
    """The walk's records. With `late` (a list), one whose read is late is left out, its ref added
    there; without it, that Timeout is raised."""
    records = []
    for acc, parent, kids in found:
        try:
            if parent is None:
                parent = acc.parent
            extra = {'label_for': getattr(acc, 'label_for', None)} if acc.role_name == 'label' else {}
            records.append(dict(record(acc, blanks), atspi_role=acc.role_name, children=[k.ref for k in kids],
                                parent=None if parent is None else parent.ref, **extra))
        except Timeout as e:
            if late is None:
                raise
            late.append(acc.ref)
    return records


def showing_children(records, truncated, unsure=()):
    """A walk's records as confirms send them, by ref: each listing only the children the walk
    found showing, as the viewer reads a subtree reply's lists. A truncated walk, breadth first,
    looked at children in the order their parents were walked; those in line after the last one
    it took may be showing, unreached, so they are listed as they came, and the viewer asks; so
    are those it asked that didn't answer in time (`unsure`, from walk_records)."""
    walked = {r['ref'] for r in records}
    in_line = {}
    for r in records:
        for c in r.get('children') or ():
            in_line.setdefault(c, len(in_line))
    last = len(in_line)
    if truncated:
        last = max((in_line[ref] for ref in walked if ref in in_line), default=-1)
    return {r['ref']: dict(r, children=[c for c in r.get('children') or ()
                                        if c in walked or c in unsure or in_line[c] > last])
            for r in records}


def _op_subtree(request, adapter):
    ref, limit = _field(request, 'ref', str), _field(request, 'limit', int)
    if limit < 1:
        raise BadRequest("invalid 'limit'")
    root = adapter.resolve(ref)
    if root is None:
        raise Gone(ref)
    records, truncated = subtree_records(adapter, root, limit)
    if truncated and not records:   # its root didn't answer in time: no answer, not an empty one
        raise Timeout()
    return {'records': records, 'truncated': truncated}


def _node_text(r):
    """A record's text as the snapshot has it: its length, selection [start, length] and line
    count; a password's length only."""
    if r.get('length') is None:
        return None
    text, sel = r.get('value'), r.get('selection')
    return {'length': r['length'],
            'selection': None if sel is None else [sel[0], sel[1] - sel[0]],
            'lines': text.count('\n') + 1 if isinstance(text, str) else None}


OTHER = 'other'   # what a snapshot says for a name outside the vocabulary (R6)


@functools.lru_cache(maxsize=None)
def _vocabulary():
    """(roles, states, actions) a snapshot may name: porthole_a11y_vocabulary.json's AT-SPI
    names, beside this file in the image."""
    with open(os.path.join(_HERE, 'porthole_a11y_vocabulary.json'), encoding='utf-8') as f:
        vocab = json.load(f)
    return tuple(frozenset(vocab[k]) for k in ('atspi_roles', 'atspi_states', 'atspi_actions'))


def _known_word(word, words):
    """The word where the vocabulary has it, else OTHER: a translated action name, a newer
    libatspi's role or a label in an action's name never leaves, and any app stays checkable."""
    return word if isinstance(word, str) and word in words else OTHER


def _snapshot_node(r, path, labelled):
    box = r.get('extents')
    roles, states, actions = _vocabulary()
    return {'ref': r['ref'], 'path': path, 'role': _known_word(r.get('atspi_role') or 'unknown', roles),
            'subrole': None,   # AT-SPI has none
            'named': bool(r.get('label')) or r['ref'] in labelled,
            'states': sorted(_known_word(s, states) for s in r.get('states') or ()),
            'actions': [a if a == '' else _known_word(a.lower() if isinstance(a, str) else a, actions)
                        for a in r.get('actions') or ()],   # '' kept: blank-action-name counts it
            'frame': list(box) if box is not None and len(box) == 4 else None,
            'attrs': [], 'text': _node_text(r), 'children': []}


def reduce_records(records):
    """A walk's records (subtree's, the window's first) as porthole_a11y_check's string-free
    snapshot: AT-SPI role and state names, action names in lower case (as a press reads them),
    each outside the vocabulary as OTHER, and '' for an action nothing names,
    whether it has a name or a label saying what it is (`named`, never the name), its frame, and
    its text's length, selection and line count. Its children are those walked, in order; `path`
    is their indices from the window. None for no records."""
    if not records:
        return None
    by_ref = {}
    for r in records:
        by_ref.setdefault(r['ref'], r)
    labelled = {t for r in records for t in r.get('label_for') or ()}
    root = _snapshot_node(records[0], '', labelled)
    placed, stack = {records[0]['ref']}, [(records[0], root)]
    while stack:   # not recursive: a web page nests deeper than Python's stack
        r, node = stack.pop()
        for c in r.get('children') or ():
            if c in placed or c not in by_ref:
                continue
            placed.add(c)
            kid = _snapshot_node(by_ref[c], '%s%d' % (node['path'] + '/' if node['path'] else '',
                                                      len(node['children'])), labelled)
            node['children'].append(kid)
            stack.append((by_ref[c], kid))
    return root


def _op_snapshot(request, adapter):
    window = adapter.window(_field(request, 'xid', int))
    if window is None:
        raise Gone()
    records, truncated = subtree_records(adapter, window, SNAPSHOT_LIMIT, blanks=True)
    if truncated and not records:   # its window didn't answer in time: no answer, not an empty one
        raise Timeout()
    return dict({'snapshot': reduce_records(records)}, **({'partial': True} if truncated else {}))


def window_key(adapter, window):
    """Where a saved structure is kept: the window's role and its index among the app's showing
    top-level windows of that role. Never its title."""
    tops_of = getattr(adapter, 'top_levels_of', None)
    if tops_of is not None:
        tops = tops_of(window)
    else:
        tops = window.parent.children() if window.parent is not None else [window]
    role = next((t for t in tops if t.ref == window.ref), window).role_name
    same = [t.ref for t in tops
            if t.ref == window.ref or (t.role_name == role and 'showing' in t.states)]
    return '%s#%d' % (role, same.index(window.ref) if window.ref in same else 0)


def _frame(acc):
    """One node's box, GONE or LATE, asked of the node itself."""
    try:
        return GONE if acc is None or not acc.alive else acc.extents()
    except Gone:
        return GONE
    except Timeout:
        return LATE


def _op_extents(request, adapter):
    refs = _field(request, 'refs', list)
    if not all(isinstance(r, str) for r in refs):
        raise BadRequest("invalid 'refs'")
    accs = [adapter.resolve(r) for r in refs]
    frames = getattr(adapter, 'frames', None)
    boxes = frames(accs) if frames is not None else [_frame(a) for a in accs]
    reply = {'extents': {}, 'gone': [], 'late': []}
    for r, box in zip(refs, boxes):
        if box is GONE or box is LATE:
            reply[box].append(r)
        else:
            reply['extents'][r] = None if box is None else list(box)
    return reply


def _op_text(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    start, end = _field(request, 'start', int), _field(request, 'end', int)
    text = None if is_password(acc) else reader_text(acc)[0]
    if text is None:
        return {'text': None}
    start, end = _clamp(text, start, end)
    return {'text': text[start:end]}


def _in_part(acc, start, end):
    """Where a range of a reader's text is in the app, for reading its bounds: (the part holding
    its start, the range in that part's own text, clipped to it, None); the element itself and the
    range where its text is its own. The caret at a line's end, or its break, is the right edge of
    the line's last character: that character's range, and 'right' (Chromium boxes an empty range
    as an empty rect, so one is never asked); on an empty line, or at its end, its block's left
    edge ('part'); with nothing before it, the next character's left edge ('left')."""
    flat = flat_text(acc) if has_text(acc) else None
    at = flat.locate(start) if flat is not None else None
    if at is None:
        return acc, start, end, None
    if (end - start <= 1 and start < len(flat._origin) and flat._origin[start] is None
            and start not in flat._empty):
        end_at = flat.locate_end(start)
        if end_at is not None and end_at[1] > 0:
            ref, local = end_at
            return flat.parts[ref], local - 1, local, 'right'
        if end_at is not None:   # the end of an empty line: its block's own left edge
            return flat.parts[end_at[0]], 0, 0, 'part'
        ref, local = at   # nothing before it: the left edge of what follows
        return flat.parts[ref], local, local + 1, 'left'
    if end - start <= 1 and start in flat._empty:   # the caret on an empty line: its block's edge
        return flat.parts[flat._empty[start][0]], 0, 0, 'part'
    ref, local = at
    places = flat.places[ref]
    stop = local
    while stop < len(places) - 1 and places[stop] < end:   # the part's own characters up to the end
        stop += 1
    return flat.parts[ref], local, max(local, stop), None


def _selection_in_part(acc, start, end):
    """Where to set a selection of a reader's text in the app: (the object, the range in its own
    text). A caret at a line's end stays on that line. A range across parts is set on the nearest
    part holding both where its offsets can say it (whole parts at either end: Select All);
    elsewhere AT-SPI can't: Text.SetSelection takes one object's offsets, and an outer part's count
    each inner part whole, so a range from inside one block into another would select both blocks
    whole. That range is clipped to the part holding its start: where it ends inside an island that
    part holds (a mention), up to the island; else to that part's end, and logged."""
    flat = flat_text(acc) if has_text(acc) else None
    if flat is None:
        return acc, start, end
    if start >= end:
        at = flat.locate_caret(start)
        return (acc, start, end) if at is None else (flat.parts[at[0]], at[1], at[1])
    first, last = flat.locate(start), flat.locate_end(end)
    if first is None or last is None:
        return acc, start, end
    if first[0] == last[0]:
        return flat.parts[first[0]], first[1], max(first[1], last[1])
    theirs = set(flat.holders(last[0]))
    for top in flat.holders(first[0]):
        if top in theirs:
            lo, hi = flat.lift(first, top, True), flat.lift(last, top, False)
            if lo is not None and hi is not None:
                return flat.parts[top], lo, hi
            break
    # The end inside an island the first part holds (a mention in its line): up to the island.
    ends = flat.holders(last[0])
    if first[0] in ends[1:]:
        island = ends[ends.index(first[0]) - 1]
        return flat.parts[first[0]], first[1], max(first[1], flat.up[island][1])
    log('a selection across parts no one part can say: set in the first part only')
    return flat.parts[first[0]], first[1], len(flat.texts.get(first[0], ''))


def _op_range_extents(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    part, start, end, edge = _in_part(acc, _field(request, 'start', int), _field(request, 'end', int))
    x, y, w, h = part.extents() if edge == 'part' else part.range_extents(start, end)
    if edge is not None:   # an edge of that character, or block: no wider than nothing
        return {'extents': [x + w if edge == 'right' else x, y, 0, h]}
    return {'extents': [x, y, w, h]}


def _op_offset_at(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    x, y = _field(request, 'x', float), _field(request, 'y', float)
    offset = acc.offset_at(x, y)
    flat = flat_text(acc) if has_text(acc) else None
    if flat is None or offset is None or offset < 0:
        return {'offset': offset}
    node = acc   # down through the parts whose object character the point is on
    for _ in range(MAX_EDITABLE_DEPTH):
        child = flat.inside.get((node.ref, offset))
        if child is None:
            break
        inner = child.offset_at(x, y)
        if inner is None or inner < 0:
            break
        node, offset = child, inner
    places = flat.places.get(node.ref)
    return {'offset': places[min(offset, len(places) - 1)] if places else offset}


def _op_line(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    offset = _field(request, 'offset', int)
    text = None if is_password(acc) else reader_text(acc)[0]
    if text is None:
        return {'start': None, 'end': None}
    offset = max(0, min(offset, len(text)))
    start = text.rfind('\n', 0, offset) + 1
    newline = text.find('\n', offset)
    return {'start': start, 'end': len(text) if newline < 0 else newline + 1}


def _op_set_value(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    ok, typed = acc.set_value(_field(request, 'text', str))
    return {'ok': bool(ok), 'typed': bool(typed)}


def _op_set_selection(request, adapter):
    acc = _live(adapter, _field(request, 'ref', str))
    part, start, end = _selection_in_part(acc, _field(request, 'start', int), _field(request, 'end', int))
    return {'ok': bool(part.set_selection(start, end))}


def _op_press(request, adapter):
    return {'ok': bool(_live(adapter, _field(request, 'ref', str)).press())}


def _op_focus_element(request, adapter):
    return {'ok': bool(_live(adapter, _field(request, 'ref', str)).grab_focus())}


OPS = {
    'window': _op_window, 'element': _op_element, 'children': _op_children, 'hit': _op_hit,
    'focus': _op_focus, 'text': _op_text, 'range_extents': _op_range_extents,
    'offset_at': _op_offset_at, 'line': _op_line, 'set_value': _op_set_value,
    'set_selection': _op_set_selection, 'press': _op_press, 'focus_element': _op_focus_element,
    'subtree': _op_subtree, 'extents': _op_extents, 'snapshot': _op_snapshot,
}


# What only fetches in the background, nothing waiting on it: answered after the rest waiting
# with it (Server).
BACKGROUND_OPS = frozenset(('subtree', 'extents', 'provisional', 'snapshot'))


def _background(line):
    """Whether a request line asks a background op (one that can't be read asks nothing)."""
    try:
        request = json.loads(line.decode('utf-8') if isinstance(line, bytes) else line)
    except ValueError:
        return False
    return isinstance(request, dict) and request.get('op') in BACKGROUND_OPS


def handle(request, adapter, ops=OPS, graves=None):
    """Answer one request dict with one reply dict that carries the request's id. With `graves`
    (Graves), a ref that came back gone is answered gone from then on, never asked again. Gone is
    only ever the request's own ref's: a part of it vanishing mid-read is read again, once, and
    then late."""
    rid = request.get('id') if isinstance(request, dict) else None
    ref = request.get('ref') if isinstance(request, dict) else None
    ref = ref if isinstance(ref, str) and graves is not None else None
    op = None
    try:
        if not isinstance(request, dict):
            raise BadRequest('request is not an object')
        op = request.get('op')
        if not isinstance(op, str):
            raise BadRequest('missing op')
        if op not in ops:
            raise BadRequest('unknown op %r' % op)
        if ref is not None and ref in graves:
            raise Gone()
        if op == 'extents' and graves is not None:
            return dict(_extents_past_graves(request, adapter, ops[op], graves), id=rid)
        reply = _answer_own(ops[op], request, adapter)
    except Gone:
        if ref is not None:
            graves.add(ref)
        return {'id': rid, 'gone': True}
    except Timeout:
        return {'id': rid, 'late': True}
    except BadRequest as e:
        return {'id': rid, 'error': str(e)}
    return dict(reply, id=rid)


def _answer_own(op, request, adapter):
    """The op's reply; Gone only where the request's own ref is gone. Another object gone
    mid-answer (a region's part, as a line joins) is a reason to read it again, once: still
    changing, it answers late."""
    ref = request.get('ref') if isinstance(request.get('ref'), str) else None
    for attempt in range(2):
        try:
            return op(request, adapter)
        except Gone as e:
            if ref is None or e.ref == ref or _gone_itself(adapter, ref):
                raise Gone(ref)
    raise Timeout()


def _extents_past_graves(request, adapter, op, graves):
    """`extents`, asking only about the refs not known gone; those answer gone unasked."""
    refs = request.get('refs')
    if not isinstance(refs, list):
        return op(request, adapter)
    buried = {r for r in refs if isinstance(r, str) and r in graves}
    reply = op(dict(request, refs=[r for r in refs if r not in buried]), adapter)
    for r in reply['gone']:
        graves.add(r)
    gone = buried | set(reply['gone'])
    return dict(reply, gone=[r for r in refs if r in gone])


# --- Events -----------------------------------------------------------------

class Coalescer:
    """Holds only the latest event of each kind for each element (its payload's ref) until
    `interval` seconds after the first one held, then releases it. Each (kind, ref) is independent
    of the others; so is each state of an element, which a state event names."""

    def __init__(self, interval=0.030):
        self.interval = interval
        self._held = {}   # key -> [first offered at, payload]; dict order is first-offered order

    def offer(self, kind, payload, now):
        key = (kind, payload.get('ref'), payload.get('state'))
        if key in self._held:
            self._held[key][1] = payload
        else:
            self._held[key] = [now, payload]
        return self.flush(now)

    @property
    def pending(self):
        return bool(self._held)

    def holds(self, kind, ref):
        return (kind, ref, None) in self._held

    def holds_read(self, kind, ref):
        """Whether the held event is a read made afresh as it goes (Server's READ)."""
        held = self._held.get((kind, ref, None))
        return held is not None and READ in held[1]

    def later(self, kind, ref):
        """The held event's record is read again as it goes (LATER), not sent as it was."""
        self._held[(kind, ref, None)][1][LATER] = ref

    def flush(self, now=None):
        """Events due at `now`; with no time, everything held."""
        due = [k for k, (t, _) in self._held.items() if now is None or now - t >= self.interval]
        return [dict(self._held.pop(k)[1], event=k[0]) for k in due]


# --- Offsets: AT-SPI counts code points, Qt's InsertText and the Mac count UTF-16 units ---

def codepoints_to_utf16(text, n):
    return sum(2 if ord(c) > 0xFFFF else 1 for c in text[:n])


def utf16_to_codepoints(text, n):
    units = 0
    for i, c in enumerate(text):
        if units >= n:
            return i
        units += 2 if ord(c) > 0xFFFF else 1
    return len(text)


# --- The AT-SPI adapter (guest only) ---------------------------------------------
#
# It speaks AT-SPI's D-Bus interfaces directly, through a bus object whose many(calls) sends the
# calls together (MAX_IN_FLIGHT into one app at once) and gathers the answers: each thing asked of
# the app is a D-Bus round trip into its main thread (about a millisecond into Zoom), so the calls
# a question needs go together, a few round trips per question rather than one per attribute. It calls only what libatspi itself
# calls: Properties.GetAll crashed Zoom's Qt.

SOCKET_PATH = '/run/user/1000/porthole-a11y.sock'
# Toolkits whose fields don't tell the app about a direct write: set_value always types into them.
# Matched against the application's toolkitName, lowercased. Measured: Chromium (Signal), Gecko
# (Thunderbird: the write read back but Continue stayed disabled) and Qt (Zoom's QML fields).
TYPE_TOOLKITS = {'chromium', 'qt-webengine', 'gecko', 'qt'}
WINDOW_ROLES = ('frame', 'dialog', 'window')
POPUP_ROLES = ('menu', 'popup menu', 'list', 'window')   # what a menu or dropdown's X window shows
VALUE_ROLES = frozenset(('slider', 'progress bar', 'spin button', 'scroll bar', 'dial', 'level bar'))
STATE_NAMES = ('enabled', 'sensitive', 'focused', 'focusable', 'selected', 'checked', 'expanded',
               'editable', 'multi line', 'active', 'showing')
# What activates a node, as the viewer's PortholeIsActivation lists it. Else a click on the clickable
# that holds it (Chromium's clickAncestor); never a context menu or a scroll Chromium lists on
# every node.
PRESS_ACTIONS = ('click', 'press', 'activate', 'jump', 'toggle', 'open', 'expand', 'collapse', 'check',
                 'uncheck', 'select')
GENERIC_ACTIONS = ('showcontextmenu', 'scrollbackward', 'scrollforward', 'scrollup', 'scrolldown',
                   'scrollleft', 'scrollright')
WINDOW_SLOP = 2            # px between X's window geometry and AT-SPI's frame extents
SCALES = (0.5, 4.0)        # device pixel ratios believed when matching a window
MAX_FOCUS_SEARCH = 500     # elements visited looking for the focus when no event has said
MAX_POPUP_SEARCH = 500     # elements visited looking for a popup's object
MAX_HIT_CHILDREN = 500     # children weighed at each level of a hit test by extents
# Roles a hit test may not end on while childless: the app pointed at something stray.
DOCUMENT_ROLES = frozenset(('document web', 'document frame'))
EMPTY_CONTAINER_ROLES = frozenset(('panel', 'filler', 'section', 'grouping', 'redundant object', 'unknown'))
TYPE_SETTLE_TRIES, TYPE_SETTLE_WAIT = 25, 0.02   # how long typed text gets to show up
FOCUS_TRIES = 10           # TYPE_SETTLE_WAITs a field gets to take focus before typing into it
XDOTOOL_TIMEOUT = 5
ROUND_DEADLINE = 0.040     # seconds one batch of calls may take, plus ROUND_PER_CALLS's share
ROUND_PER_CALLS = (64, 0.001)   # ...and this long for every so many calls in it,
ROUND_MOST = 1.5           # up to this: a large region's read is many calls, MAX_IN_FLIGHT at once
BATCH_DEADLINE = 2.0       # seconds a background fetch (subtree, extents) may take in all
QUESTION_DEADLINE = 1.0    # seconds a question's level-by-level walk (hit, ancestors) may take:
                           # what is known by then is the answer, before the viewer gives up (2 s)
BATCH_CHUNK = 200          # elements a background fetch asks about in one round trip
CALL_TIMEOUT_MS = 1000
# The most calls into one app (by bus name) waiting for its answer at once: Qt answers each on its
# GUI thread, so a round of hundreds sent together queues hundreds there ahead of the user's own
# input. The rest of a round wait their turn, first asked first sent.
MAX_IN_FLIGHT = 64
# A window's top two levels (structure.FINGERPRINT_DEPTH), walked live a level a round trip to
# match a saved structure, at most this many records or seconds: past that it answers no match. The
# service answers one request at a time, so the viewer's warm-up, sent right behind provisional,
# waits for it: at most FINGERPRINT_DEADLINE, the cost of looking on a launch that finds nothing.
FINGERPRINT_LIMIT = 500
FINGERPRINT_DEADLINE = 0.25
WARM_LIMIT = 2000          # showing records a window's warm-up (and its confirm walk) starts with
SNAPSHOT_LIMIT = 5000      # showing records a check's snapshot walks: a window, by BATCH_DEADLINE
STRUCTURE_PATH = '/var/lib/porthole-a11y/structure.json'

REGISTRY = 'org.a11y.atspi.Registry'
ROOT_PATH = '/org/a11y/atspi/accessible/root'
NULL_PATH = '/org/a11y/atspi/null'
ACCESSIBLE, COMPONENT, ACTION, TEXT, EDITABLE_TEXT, VALUE, APPLICATION = (
    'org.a11y.atspi.' + i for i in
    ('Accessible', 'Component', 'Action', 'Text', 'EditableText', 'Value', 'Application'))
PROPERTIES = 'org.freedesktop.DBus.Properties'
SCREEN = 0   # ATSPI_COORD_TYPE_SCREEN
# What an Accessible-interface call answers when the object or its application is no longer
# there. (Qt answers UnknownObject for any interface an object lacks too, so only a failure of
# the Accessible interface itself means gone.)
VANISHED_WORDS = ('UnknownObject', 'UnknownInterface', 'ServiceUnknown', 'NameHasNoOwner', 'Disconnected')
GONE_WORDS = ('defunct', 'ServiceUnknown', 'NameHasNoOwner')


def round_deadline(calls):
    """Seconds a round of `calls` calls may take: ROUND_DEADLINE, and ROUND_PER_CALLS's share more
    for its size, at most ROUND_MOST."""
    every, extra = ROUND_PER_CALLS
    return min(ROUND_DEADLINE + calls // every * extra, ROUND_MOST)


def _raise_late(replies):
    """Raises Timeout where any reply is late."""
    if any(isinstance(r, TimeoutError) for r in replies):
        raise Timeout()


def means_gone(error):
    return any(word in str(error) for word in GONE_WORDS)


def _prop(iface, name):
    return (PROPERTIES, 'Get', '(ss)', (iface, name))


# What each kind of fetch asks: (field, (interface, method, signature, args)).
BRIEF = (('parent', _prop(ACCESSIBLE, 'Parent')), ('name', _prop(ACCESSIBLE, 'Name')),
         ('role', (ACCESSIBLE, 'GetRole', None, None)), ('state', (ACCESSIBLE, 'GetState', None, None)),
         ('extents', (COMPONENT, 'GetExtents', '(u)', (SCREEN,))))
FULL = BRIEF + (('description', _prop(ACCESSIBLE, 'Description')),
                ('child_count', _prop(ACCESSIBLE, 'ChildCount')),
                ('actions', (ACTION, 'GetActions', None, None)))
FRAME = (('extents', (COMPONENT, 'GetExtents', '(u)', (SCREEN,))),)   # one gone fails to answer
ALIVE = (('state', (ACCESSIBLE, 'GetState', None, None)),)   # whether one that failed to is there
CHILDREN = ('kids', (ACCESSIBLE, 'GetChildren', None, None))
TEXT_FIELDS = (('text', (TEXT, 'GetText', '(ii)', (0, -1))), ('caret', _prop(TEXT, 'CaretOffset')),
               ('n_selections', (TEXT, 'GetNSelections', None, None)),
               ('selection', (TEXT, 'GetSelection', '(i)', (0,))))
VALUE_FIELDS = (('value', _prop(VALUE, 'CurrentValue')),)
RELATIONS = ('relations', (ACCESSIBLE, 'GetRelationSet', None, None))
ATTRIBUTES = ('attributes', (ACCESSIBLE, 'GetAttributes', None, None))
RELATION_LABEL_FOR = 1   # ATSPI_RELATION_LABEL_FOR
# Chromium answers GetActions with every name empty: then each name, one by one. GetActions lists
# one entry an action, so NActions would say nothing more.
MAX_ACTIONS = 32   # names asked of one element


def _action_name(i):
    return ('action_name:%d' % i, (ACTION, 'GetName', '(i)', (i,)))


def _listed_names(listed):
    """The names GetActions gave: (name, description, key binding) each; '' where it gave none."""
    return [(a[0] if isinstance(a, (tuple, list)) and a else '') or '' for a in listed or ()]


def _scale_between(extents, box):
    """The X pixels per AT-SPI pixel if `extents` and the X window `box` are one window, else None."""
    if not extents or extents[2] <= 0 or extents[3] <= 0:
        return None
    k = (box[2] + box[3]) / float(extents[2] + extents[3])
    if not SCALES[0] <= k <= SCALES[1]:
        return None
    slop = WINDOW_SLOP + k   # and a logical pixel's rounding
    return k if all(abs(e * k - b) <= slop for e, b in zip(extents, box)) else None


def _has_area(box):
    return isinstance(box, (tuple, list)) and len(box) == 4 and box[2] > 0 and box[3] > 0


def _covers(box, x, y):
    bx, by, bw, bh = box
    return bx <= x < bx + bw and by <= y < by + bh


def _key(value):
    """An AT-SPI object reference (bus name, path), or None for the null reference."""
    if not isinstance(value, (tuple, list)) or len(value) != 2 or not value[0] or value[1] == NULL_PATH:
        return None
    return (value[0], value[1])


class GioBus:
    """Calls on the AT-SPI bus, sent together and gathered on a private main context, so a batch
    costs about one round trip and nothing else on the service's main loop runs meanwhile. Within a
    batch, no more than MAX_IN_FLIGHT calls into one app wait for an answer at once: the next goes
    as an answer comes back. Per batch: one given up on at its deadline still reaches the app."""

    def __init__(self, Gio, GLib, address):
        self.Gio, self.GLib = Gio, GLib
        flags = (Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
                 | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION)
        self.conn = Gio.DBusConnection.new_for_address_sync(address, flags, None, None)

    @staticmethod
    def address(Gio, GLib):
        session = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        reply = session.call_sync('org.a11y.Bus', '/org/a11y/bus', 'org.a11y.Bus', 'GetAddress', None,
                                  GLib.VariantType('(s)'), Gio.DBusCallFlags.NONE, CALL_TIMEOUT_MS, None)
        return reply.unpack()[0]

    def many(self, calls, deadline=None):
        """[(dest, path, interface, method, signature, args)] -> [reply tuple or Exception]. One
        still waiting its turn at the deadline is never sent: late, as one sent and unanswered."""
        GLib = self.GLib
        deadline = round_deadline(len(calls)) if deadline is None else deadline
        results = [TimeoutError('no answer in %d ms' % (deadline * 1000))] * len(calls)
        left = [len(calls)]
        over = []        # the deadline passed
        waiting = {}     # bus name -> indexes of its calls not sent yet, first asked first
        if not calls:
            return results
        cancel = self.Gio.Cancellable()

        def send(i):
            dest, path, iface, method, sig, args = calls[i]
            params = GLib.Variant(sig, args) if sig else None
            self.conn.call(dest, path, iface, method, params, None,
                           self.Gio.DBusCallFlags.NO_AUTO_START, CALL_TIMEOUT_MS, cancel, done, i)

        def done(conn, res, i):
            left[0] -= 1
            if over:
                return   # cancelled at the deadline (GDBus says "Operation was cancelled"): late
            try:
                results[i] = conn.call_finish(res).unpack()
            except GLib.Error as e:
                timed_out = e.matches(self.Gio.io_error_quark(), self.Gio.IOErrorEnum.TIMED_OUT)
                results[i] = TimeoutError(e.message) if timed_out else e
            except Exception as e:
                results[i] = e
            queue = waiting.get(calls[i][0])
            if queue:
                send(queue.popleft())

        def alarm_fired(*_):
            over.append(True)
            return False

        ctx = GLib.MainContext.new()
        ctx.push_thread_default()
        try:
            for i, call in enumerate(calls):
                queue = waiting.setdefault(call[0], collections.deque())
                queue.append(i)
            for queue in waiting.values():
                for _ in range(min(MAX_IN_FLIGHT, len(queue))):
                    send(queue.popleft())
            # The alarm alone ends the wait: a clock checked beside it could still read early
            # once the alarm had fired, and the next iteration would block on a late reply.
            alarm = GLib.timeout_source_new(max(1, int(deadline * 1000)))
            alarm.set_callback(alarm_fired)
            alarm.attach(ctx)
            while left[0] and not over:
                ctx.iteration(True)
            alarm.destroy()
            if left[0]:
                cancel.cancel()
                while ctx.pending():
                    ctx.iteration(False)
        finally:
            ctx.pop_thread_default()
        return results


class Element:
    """One AT-SPI object, as the core sees it, for the length of one question. Fetched fields
    are kept for that question only."""

    def __init__(self, adapter, key, parent=None):
        self._ad, self.key = adapter, key
        self.ref = key[0] + key[1]
        self._d = {}
        self._parent = parent      # an Element when the question already knows it, False for none

    # Fetching.

    def _field(self, name, plan):
        if name not in self._d:
            self._ad.fetch([(self, plan)])
        value = self._d.get(name)
        return None if isinstance(value, Exception) else value

    def plan_for(self, kind):
        """The fields `kind` still needs: 'brief', 'full', 'detail' (text or value), 'frame'
        (whether it's there, and where), 'tree' (the full record and the children's refs), or
        ('probe', x, y): the full record and the child at a point, for one step of a hit test."""
        if kind == 'tree':
            return self.plan_for('full') + ([CHILDREN] if 'kids' not in self._d else [])
        if isinstance(kind, tuple):
            _, x, y = kind
            return self.plan_for('full') + [
                ('at_point', (COMPONENT, 'GetAccessibleAtPoint', '(iiu)', (x, y, SCREEN)))]
        if kind == 'part':   # a part of an editable region: its record and text fields at once,
            # and its actions' names where its actions are known (a region's record, each keystroke)
            return (self.plan_for('full') + [(name, call) for name, call in TEXT_FIELDS if name not in self._d]
                    + self._names_plan())
        if kind == 'names':
            return self._names_plan()
        if kind == 'detail':
            role = self.role_name
            fields = (TEXT_FIELDS if has_text(self)
                      else VALUE_FIELDS if role in VALUE_ROLES else ())
            if role == 'label':   # what it labels decides whether its text may be saved
                fields += (RELATIONS,)
            if role == 'landmark':   # which kind
                fields += (ATTRIBUTES,)
            fields += tuple(self._names_plan())
        else:
            fields = {'full': FULL, 'frame': FRAME, 'alive': ALIVE}.get(kind, BRIEF)
        return [(name, call) for name, call in fields if name not in self._d]

    def call(self, iface, method, sig=None, args=None):
        """One call now: its reply's value, or raises."""
        [reply] = self._ad.bus.many([(self.key[0], self.key[1], iface, method, sig, args)])
        if isinstance(reply, Exception):
            raise reply
        return reply[0] if len(reply) == 1 else reply

    def _try(self, iface, method, sig=None, args=None, default=None):
        """For an action or a probe: any failure, a timeout included, is the default."""
        try:
            return self.call(iface, method, sig, args)
        except Exception:
            return default

    def _read(self, iface, method, sig=None, args=None, default=None):
        """For an answer the viewer takes as data: a failure is the default, but a timeout is no
        answer at all."""
        try:
            return self.call(iface, method, sig, args)
        except TimeoutError:
            raise Timeout()
        except Exception:
            return default

    @property
    def gone(self):
        state = self._field('state', 'full')   # asked before a record, so fetch the record's fields
        if isinstance(self._d.get('state'), Exception):
            return any(w in str(self._d['state']) for w in VANISHED_WORDS)
        return self._ad.has_state(state, 'defunct')

    @property
    def alive(self):
        return not self.gone

    def _live(self):
        if self.gone:
            raise Gone(self.ref)

    # What the core reads.

    @property
    def role_name(self):
        self._live()
        role = self._field('role', 'full')
        return 'unknown' if role is None else self._ad.role_name(role)

    @property
    def name(self):
        return self._field('name', 'full') or ''

    @property
    def description(self):
        return self._field('description', 'full') or ''

    @property
    def states(self):
        state = self._field('state', 'full')
        return {n for n in STATE_NAMES if self._ad.has_state(state, n)}

    @property
    def child_count(self):
        return self._field('child_count', 'full') or 0

    def _names_plan(self):
        """What naming its actions still needs, where GetActions listed one with an empty name
        (Chromium lists each, every name ''): each such name by GetName. An empty list is no
        actions, as every toolkit lists one entry an action. Asked with the record's text, so a
        walk names a level's actions in the round that reads its text."""
        listed = self._d.get('actions')
        if listed is None or isinstance(listed, Exception):
            return []   # not fetched yet, or no Action interface: no actions
        names = _listed_names(listed)
        return [_action_name(i) for i, n in enumerate(names[:MAX_ACTIONS])
                if not n and _action_name(i)[0] not in self._d]

    def _named(self, names):
        """Each action's name, GetActions' where it gave one, else GetName's; '' for none."""
        out = []
        for i, name in enumerate(names[:MAX_ACTIONS]):
            if not name:
                got = self._d.get(_action_name(i)[0])
                name = got if isinstance(got, str) else ''
            out.append(name)
        return out

    @property
    def actions(self):
        """Its actions' names, never an empty one."""
        return [n for n in self.all_actions if n]

    @property
    def all_actions(self):
        """Its actions' names, '' for one neither GetActions nor GetName names."""
        names = _listed_names(self._field('actions', 'full'))
        if all(names):
            return names
        if self._names_plan():
            self._ad.fetch([(self, 'names')])
        return self._named(names)

    @property
    def caret(self):
        return self._field('caret', 'detail')

    @property
    def selection(self):
        if not self._field('n_selections', 'detail'):
            return None
        selection = self._field('selection', 'detail')
        return tuple(selection) if selection else None

    @property
    def value(self):
        return self._field('value', 'detail') if self.role_name in VALUE_ROLES else None

    @property
    def landmark(self):
        """A landmark's kind, its xml-roles (Chromium's ARIA role), None for none."""
        if self.role_name != 'landmark':
            return None
        attributes = self._field('attributes', 'detail')
        kind = attributes.get('xml-roles') if isinstance(attributes, dict) else None
        return kind if isinstance(kind, str) else None

    @property
    def label_for(self):
        """The refs AT-SPI says this labels (LABEL_FOR), [] for none or no answer."""
        out = []
        for relation in self._field('relations', 'detail') or ():
            if len(relation) == 2 and relation[0] == RELATION_LABEL_FOR:
                out.extend(k[0] + k[1] for k in map(_key, relation[1]) if k is not None)
        return out

    def part(self):
        """(text, caret, selection) of a part of an editable region, its role and states with them:
        one round trip (none for what is fetched already)."""
        self._ad.fetch([(self, 'part')])
        def got(name):
            value = self._d.get(name)
            return None if isinstance(value, Exception) else value
        selection = got('selection') if got('n_selections') else None
        return got('text'), got('caret'), tuple(selection) if selection else None

    def prefetch_parts(self, parts):
        """The parts' fields, all in one round trip."""
        self._ad.fetch([(p, 'part') for p in parts if isinstance(p, Element)])

    def known(self, what):
        """role_name or states where already fetched (no round trip), else None."""
        if 'role' not in self._d or 'state' not in self._d:
            return None
        return getattr(self, what)

    def known_parent(self):
        """The parent Element, None at the top, or False when not yet fetched."""
        if self._parent is None:
            if 'parent' not in self._d:
                return False
            key = _key(self._field('parent', 'brief'))
            self._parent = (Element(self._ad, key) if key is not None and key[1] != ROOT_PATH
                            else False)
        return self._parent or None

    @property
    def parent(self):
        if self._parent is None and 'parent' not in self._d:
            self._ad.fetch([(self, 'brief')])
        return self.known_parent()

    def extents(self):
        box = self._field('extents', 'full')
        return (0, 0, 0, 0) if box is None else self._ad.to_x(self.key, box)

    def children(self):
        try:
            keys = self.call(ACCESSIBLE, 'GetChildren')
        except TimeoutError:
            raise Timeout()
        except Exception as e:
            if any(w in str(e) for w in VANISHED_WORDS):
                raise Gone(self.ref)
            keys = []
        return [Element(self._ad, k, parent=self) for k in map(_key, keys) if k is not None]

    def text(self):
        role = self.role_name
        if isinstance(self._d.get('role'), Exception):
            return None   # unknown role: it may be a password field
        if has_text(self):
            return self._field('text', 'detail')
        return self._read(TEXT, 'GetText', '(ii)', (0, -1))

    def range_extents(self, start, end):
        box = self._read(TEXT, 'GetRangeExtents', '(iiu)', (start, end, SCREEN))
        return (0, 0, 0, 0) if box is None else self._ad.to_x(self.key, box)

    def offset_at(self, x, y):
        return self._read(TEXT, 'GetOffsetAtPoint', '(iiu)', self._ad.from_x(self.key, x, y) + (SCREEN,))

    def set_selection(self, start, end):
        count = self._try(TEXT, 'GetNSelections', default=0) or 0
        if start == end:
            for _ in range(count):
                self._try(TEXT, 'RemoveSelection', '(i)', (0,))
            return bool(self._try(TEXT, 'SetCaretOffset', '(i)', (start,), False))
        if count:
            return bool(self._try(TEXT, 'SetSelection', '(iii)', (0, start, end), False))
        return bool(self._try(TEXT, 'AddSelection', '(ii)', (start, end), False))

    def _action_names_now(self):
        """Its actions' names by index, asked now ('' where neither GetActions nor GetName names
        one): the missing names together, a round trip."""
        names = _listed_names(self._try(ACTION, 'GetActions', default=()))
        if all(names):
            return names
        bus, (dest, path) = self._ad.bus, self.key
        asked = [_action_name(i) for i, n in enumerate(names[:MAX_ACTIONS]) if not n]
        replies = bus.many([(dest, path) + call for _, call in asked]) if asked else []
        for (name, _), reply in zip(asked, replies):
            if not isinstance(reply, Exception):
                self._d[name] = reply[0] if len(reply) == 1 else reply
        return self._named(names)

    def press(self):
        names = [n.lower() for n in self._action_names_now()]
        index = next((i for i, n in enumerate(names) if n in PRESS_ACTIONS),
                     next((i for i, n in enumerate(names) if n == 'clickancestor'),
                          next((i for i, n in enumerate(names) if n and n not in GENERIC_ACTIONS), None)))
        return index is not None and bool(self._try(ACTION, 'DoAction', '(i)', (index,), False))

    def grab_focus(self):
        return bool(self._try(COMPONENT, 'GrabFocus', default=False))

    # Setting a value: write it directly, read it back; type it when that didn't take, or when the
    # toolkit doesn't tell the app about direct writes.

    @property
    def toolkit(self):
        return self._ad.toolkit(self.key[0])

    def set_value(self, text):
        self._write(text)
        # A toolkit that didn't say may be one whose app ignores direct writes: type to be sure.
        toolkit = self.toolkit
        if self._reads_back(text) and toolkit is not None and toolkit not in TYPE_TOOLKITS:
            return True, False
        return self._type(text), True

    def _count(self):
        return self._read(PROPERTIES, 'Get', '(ss)', (TEXT, 'CharacterCount'), 0) or 0

    def _write(self, text):
        if self._try(EDITABLE_TEXT, 'SetTextContents', '(s)', (text,), False):
            return True
        # Qt's InsertText cuts the text to `length` UTF-16 units; AT-SPI otherwise counts characters.
        length = codepoints_to_utf16(text, len(text)) if (self.toolkit or '').startswith('qt') else len(text)
        self._try(EDITABLE_TEXT, 'DeleteText', '(ii)', (0, self._count()))
        return bool(self._try(EDITABLE_TEXT, 'InsertText', '(isi)', (0, text, length), False))

    def _reads_back(self, text):
        if is_password(self):
            return self._count() == len(text)
        return self._try(TEXT, 'GetText', '(ii)', (0, -1)) == text

    def _type(self, text):
        self._ad.focus_window_of(self)
        self.grab_focus()
        # Keys go wherever X's focus is: unless this field has it, they'd land in another one.
        if not self._takes_focus():
            return False
        count = self._count()
        if count and not self.set_selection(0, count):
            self._ad.xdotool('key', '--clearmodifiers', 'ctrl+a')
        if text:
            # On stdin: the text (a password, maybe) never shows in a process listing or a log.
            self._ad.xdotool('type', '--clearmodifiers', '--delay', '0', '--file', '-',
                             stdin=text.encode('utf-8'))
        elif count:
            self._ad.xdotool('key', '--clearmodifiers', 'BackSpace')
        for _ in range(TYPE_SETTLE_TRIES):
            if self._reads_back(text):
                return True
            self._ad.sleep(TYPE_SETTLE_WAIT)
        return self._reads_back(text)

    def _takes_focus(self):
        for attempt in range(FOCUS_TRIES):
            if attempt:
                self._ad.sleep(TYPE_SETTLE_WAIT)
            if self._ad.has_state(self._try(ACCESSIBLE, 'GetState'), 'focused'):
                return True
        return False


class AtspiAdapter:
    """The core's adapter over the AT-SPI bus, plus the X server through xdotool."""

    def __init__(self, bus, run=subprocess.run, sleep=time.sleep, role_name=str, state_bits=None,
                 clock=time.monotonic):
        self.bus, self._run, self.sleep, self.clock = bus, run, sleep, clock
        self.role_name = role_name               # AT-SPI role number -> libatspi's role name
        self._bits = state_bits or {}            # state name -> bit in GetState's words
        self._windows = {}                       # xid -> AT-SPI key
        self._popups = set()                     # xids the viewer said are popups
        self._scales = {}                        # bus name -> X pixels per AT-SPI pixel
        self._toolkits = {}                      # bus name -> toolkit name, lowercased
        self._focus = None                       # key of the last element said to have focus
        self._pages = {}                         # window key -> its page's, where hit tests start
                                                 # when the window points astray (Electron)

    def has_state(self, words, name):
        bit = self._bits.get(name)
        if bit is None or not words or len(words) <= bit // 32:
            return False
        return bool((words[bit // 32] >> (bit % 32)) & 1)

    def fetch(self, wants, deadline=None):
        """[(Element, 'brief'|'full'|'detail')]: everything they still need, in one round trip."""
        calls, slots = [], []
        for element, kind in wants:
            for name, (iface, method, sig, args) in element.plan_for(kind):
                calls.append((element.key[0], element.key[1], iface, method, sig, args))
                slots.append((element, name))
            if kind == 'detail':
                element._d.setdefault('detail', True)
        if not calls:
            return
        replies = self.bus.many(calls, deadline)
        for (element, name), reply in zip(slots, replies):
            element._d[name] = reply if isinstance(reply, Exception) else (
                reply[0] if len(reply) == 1 else reply)
        _raise_late(replies)

    def _batch(self, wants, until):
        """One round of a background fetch, given what is left of its deadline. False when the
        deadline has passed, before or during the round: each element then holds what did answer."""
        left = until - self.clock()
        if left <= 0:
            return False
        try:
            self.fetch(wants, left)
        except Timeout:
            return False
        return True

    @staticmethod
    def _answered(element):
        return not any(isinstance(v, TimeoutError) for v in element._d.values())

    def frames(self, elements):
        """Each one's extents, a chunk a round; then, for those that failed to answer or answered
        an empty box, whether they are there at all (Qt answers a missing interface as it answers
        a missing object, and at-spi2-atk exports a dead one a while, defunct): one more round."""
        until = self.clock() + BATCH_DEADLINE
        known = [e for e in elements if e is not None]
        for i in range(0, len(known), BATCH_CHUNK):
            if not self._batch([(e, 'frame') for e in known[i:i + BATCH_CHUNK]], until):
                break
        unsure = [e for e in known if self._answered(e) and 'extents' in e._d and (
            isinstance(e._d['extents'], Exception) or not _has_area(e._d['extents']))]
        for i in range(0, len(unsure), BATCH_CHUNK):
            if not self._batch([(e, 'alive') for e in unsure[i:i + BATCH_CHUNK]], until):
                break
        unsure = {id(e) for e in unsure}
        return [self._frame_of(e, id(e) in unsure) for e in elements]

    def _frame_of(self, element, unsure):
        if element is None:
            return GONE
        box = element._d.get('extents')
        if box is None or isinstance(box, TimeoutError):   # never asked (out of time), or no answer
            return LATE
        if unsure:
            state = element._d.get('state')
            if state is None or isinstance(state, TimeoutError):
                return LATE
            if isinstance(state, Exception):
                if any(w in str(state) for w in VANISHED_WORDS):
                    return GONE
            elif self.has_state(state, 'defunct'):
                return GONE
        return None if isinstance(box, Exception) else element.extents()

    def subtree(self, root, limit, deadline=BATCH_DEADLINE, depth=None):
        """The core's walk through what is showing, in one go: see subtree_rounds."""
        return finish(self.subtree_rounds(root, limit, deadline, depth))

    def subtree_rounds(self, root, limit, deadline, depth=None):
        """The core's walk through what is showing, a level a round trip: each round asks the
        records and children of the next elements in line (no more than could still be included,
        nor than BATCH_CHUNK) and the text or value of those just found showing, whose roles are
        now known. Given `depth`, it goes no further below root than that many levels, and asks
        each level whole in one round, past BATCH_CHUNK. A generator: it yields between rounds,
        and the seconds it is sent (paused) are added to its deadline. When `deadline` runs out,
        what answered in full is the answer, truncated."""
        until = self.clock() + deadline
        out, queue, found, in_time, first = [], [(root, None, 0)], [], True, True
        while in_time and ((queue and len(out) < limit) or found):
            if not first:
                until += (yield) or 0
            first = False
            n = limit - len(out) if depth is not None else min(limit - len(out), BATCH_CHUNK)
            chunk, queue = queue[:n], queue[n:]
            in_time = self._batch([(e, 'tree') for e, _, _ in chunk] + [(e, 'detail') for e in found], until)
            if chunk and chunk[0][0] is root and 'state' in root._d and root.gone:
                raise Gone(root.ref)
            # What its detail round left needing more (a name its round could not yet ask).
            found = [e for e in found if self._answered(e) and e.plan_for('detail')]
            for element, parent, level in chunk:
                if not self._answered(element):
                    out.append((element, parent, None))
                    continue
                if not self._showing(element):
                    continue
                kids = element._d.get('kids')
                kids = [] if isinstance(kids, Exception) else [
                    Element(self, k, parent=element) for k in map(_key, kids or ()) if k]
                out.append((element, parent, kids))
                if depth is None or level < depth:
                    queue.extend((kid, element, level + 1) for kid in kids)
                if element.plan_for('detail'):
                    found.append(element)
        # Never a made-up record: what didn't answer in full is found with no children (None).
        out = [n if n[2] is not None and self._answered(n[0]) and not n[0].plan_for('detail')
               else (n[0], n[1], None) for n in out]
        return out, bool(queue) or not in_time
    def toolkit(self, bus_name):
        """The app's toolkit name, lowercased; None when it didn't say (asked again next time)."""
        if bus_name not in self._toolkits:
            [reply] = self.bus.many([(bus_name, ROOT_PATH) + _prop(APPLICATION, 'ToolkitName')])
            if isinstance(reply, Exception):
                return None
            self._toolkits[bus_name] = (reply[0] or '').lower()
        return self._toolkits[bus_name]

    def resolve(self, ref):
        cut = ref.find('/') if isinstance(ref, str) else -1
        if cut <= 0:
            return None
        return Element(self, (ref[:cut], ref[cut:]))

    def element(self, key):
        return Element(self, key)

    def ancestry(self, leaf):
        """The leaf's full record and its ancestors' briefs, nearest first, fetched together:
        each round trip carries everything then known to be needed, until QUESTION_DEADLINE."""
        until = self.clock() + QUESTION_DEADLINE
        while True:
            wants = [(leaf, 'full') if leaf.plan_for('full') else (leaf, 'detail')]
            if wants[0][1] == 'detail' and ('detail' in leaf._d or leaf.gone):
                wants = []
            chain, node, seen = [], leaf, {leaf.key}
            while len(chain) < MAX_ANCESTORS:
                up = node.known_parent()
                if not up or up.key in seen:   # the top, or an app's cycle
                    break
                seen.add(up.key)
                chain.append(up)
                if up.plan_for('brief'):
                    wants.append((up, 'brief'))
                node = up
            if not wants or self.clock() >= until:
                return chain
            self.fetch(wants)

    # Coordinates. A toolkit scaling for the display's DPI (Qt, at a device pixel ratio other
    # than 1) reports extents in its own logical pixels; the viewer asks in the X server's. Each
    # app's ratio is learnt when one of its windows is matched to an X window.

    def to_x(self, key, box):
        k = self._scales.get(key[0], 1.0)
        return tuple(int(round(v * k)) for v in box)

    def from_x(self, key, x, y):
        k = self._scales.get(key[0], 1.0)
        return int(round(x / k)), int(round(y / k))

    # The X server, through xdotool.

    def xdotool(self, *args, stdin=None):
        try:
            done = self._run(['xdotool', *args], input=stdin, capture_output=True,
                             timeout=XDOTOOL_TIMEOUT)
        except (OSError, subprocess.SubprocessError):
            return None
        if done.returncode != 0:
            return None
        out = done.stdout
        return out.decode('utf-8', 'replace') if isinstance(out, bytes) else (out or '')

    def _x_window(self, xid, titled=True):
        """(box, title) of an X window, or None; with titled=False the title is '' unasked."""
        shell = self.xdotool('getwindowgeometry', '--shell', str(xid))
        if shell is None:
            return None
        fields = dict(line.split('=', 1) for line in shell.splitlines() if '=' in line)
        try:
            box = tuple(int(fields[k]) for k in ('X', 'Y', 'WIDTH', 'HEIGHT'))
        except (KeyError, ValueError):
            return None
        title = self.xdotool('getwindowname', str(xid)) if titled else ''
        return box, (title or '').rstrip('\n')

    def _children_of(self, elements):
        """Each element's children, all asked at once."""
        replies = self.bus.many([e.key + (ACCESSIBLE, 'GetChildren', None, None) for e in elements])
        _raise_late(replies)
        out = []
        for element, reply in zip(elements, replies):
            if not isinstance(reply, Exception):
                out.extend(Element(self, k, parent=element) for k in map(_key, reply[0]) if k)
        return out

    def top_levels_of(self, window):
        """The window's app's top-level objects, with what a window key reads: two round trips."""
        app = Element(self, (window.key[0], ROOT_PATH), parent=False)
        tops = self._children_of([app])
        for top in tops:
            top._parent = False
        self.fetch([(t, 'full') for t in tops])
        return tops

    def _top_levels(self):
        registry = Element(self, (REGISTRY, ROOT_PATH))
        apps = self._children_of([registry])
        for app in apps:
            app._parent = False
        tops = self._children_of(apps)
        for top in tops:
            top._parent = False
        self.fetch([(t, 'brief') for t in tops])
        return tops

    def showing_windows(self):
        """Every app's showing top-level windows (frames, dialogs and windows)."""
        return [w for w in self._top_levels()
                if not w.gone and w.role_name in WINDOW_ROLES and self._showing(w)]

    def _window(self, xid, fresh=False, check=True):
        """The AT-SPI window for an X window, matched once (that runs xdotool, tens of ms under
        load) and then remembered while it is still there; an app whose scale changes under a
        window it keeps is not noticed until that window closes. A popup asked about itself
        (fresh) is checked against its X window again: popups come and go in one place."""
        known = self._windows.get(xid)
        if known is not None and not fresh:
            window = Element(self, known, parent=False)
            if not check or not window.gone:
                return window
        if xid in self._popups:
            return self._popup(xid, known)
        self._windows.pop(xid, None)
        x_window = self._x_window(xid)
        if x_window is None:
            return None
        box, title = x_window
        matches = []
        for win in self._top_levels():
            if win.gone or win.role_name not in WINDOW_ROLES or win.name != title:
                continue
            k = _scale_between(win._d.get('extents'), box)
            if k is not None:
                # The app's known scale first (a proportional twin is not this window), then active.
                known_k = self._scales.get(win.key[0], 1.0)
                matches.append((abs(k - known_k) > 0.01, 'active' not in win.states, k, win))
        if not matches:
            return None
        _, _, k, win = min(matches, key=lambda m: m[:2])
        self._scales[win.key[0]] = 1.0 if abs(k - 1.0) <= 0.01 else k
        self._windows[xid] = win.key
        return win

    def _showing(self, element):
        """Whether a fetched brief says the element is on screen and still there."""
        state = element._d.get('state')
        return (not isinstance(state, Exception) and self.has_state(state, 'showing')
                and not self.has_state(state, 'defunct'))

    def _popup_scale(self, element, box):
        """The scale at which a showing element, fetched brief, is the popup X window `box`, or None."""
        role = element._d.get('role')
        if isinstance(role, Exception) or self.role_name(role) not in POPUP_ROLES:
            return None
        return _scale_between(element._d.get('extents'), box) if self._showing(element) else None

    def _popup(self, xid, known):
        """The showing menu, list or window whose extents are the popup's X window. The one
        remembered while it still lines up (its scale is never learnt from it, so there is nothing
        to match afresh); else searched for, nearest the top: popups are often nested under the
        app's main frame, so it looks down through what is showing, a level at a time. None rather
        than a guess when nothing lines up."""
        x_window = self._x_window(xid, titled=False)   # a popup's title is never matched
        if x_window is None:
            self._windows.pop(xid, None)
            return None
        box = x_window[0]
        if known is not None:
            popup = Element(self, known, parent=False)
            self.fetch([(popup, 'brief')])
            if self._popup_scale(popup, box) is not None:
                return popup
        self._windows.pop(xid, None)
        level, visited = self._top_levels(), 0
        while level and visited < MAX_POPUP_SEARCH:
            self.fetch([(e, 'brief') for e in level])
            showing = [e for e in level if self._showing(e)]
            matches = []
            for element in showing:
                k = self._popup_scale(element, box)
                if k is not None:
                    matches.append((abs(k - self._scales.get(element.key[0], 1.0)) > 0.01, k, element))
            if matches:
                _, k, popup = min(matches, key=lambda m: m[0])
                self._scales.setdefault(popup.key[0], 1.0 if abs(k - 1.0) <= 0.01 else k)
                self._windows[xid] = popup.key
                return popup
            visited += len(level)
            level = self._children_of(showing)
        return None

    def focus_window_of(self, element):
        """Give the X window holding `element` the keyboard, when the viewer has asked about it."""
        top, seen = element, {element.key}
        while len(seen) < MAX_ANCESTORS:
            up = top.parent
            if up is None or up.key in seen:
                break
            top = up
            seen.add(up.key)
        for xid, key in self._windows.items():
            if key == top.key:
                self.xdotool('windowfocus', str(xid))
                return

    # The core's questions.

    def window(self, xid, popup=False):
        if popup != (xid in self._popups):   # matched as the other kind: not this answer
            self._windows.pop(xid, None)
        (self._popups.add if popup else self._popups.discard)(xid)
        return self._window(xid, fresh=popup)

    def hit(self, xid, x, y):
        """Each step down fetches the element's record with the question of which child is at
        the point, so the leaf and its ancestors are known when the descent ends."""
        known = xid in self._windows
        here = self._window(xid, check=False)
        if here is None:
            return None
        until = self.clock() + QUESTION_DEADLINE
        window, x, y = here, *self.from_x(here.key, x, y)
        page = self._pages.get(window.key)
        page = page and Element(self, page)
        self.fetch([(window, ('probe', x, y))] + ([(page, ('probe', x, y))] if page else []))
        if window.gone and known:   # a remembered window that has closed: match afresh
            self._windows.pop(xid, None)
            return self.hit(xid, *self.to_x(window.key, (x, y)))
        if window.gone or not _covers(window._d['extents'] if isinstance(
                window._d.get('extents'), tuple) else (0, 0, 0, 0), x, y):
            return None
        if page:   # the window points astray; its page found last time answers points
            if (not page.gone and self.has_state(page._d.get('state'), 'showing')   # not a background tab
                    and isinstance(page._d.get('extents'), tuple) and _covers(page._d['extents'], x, y)):
                here = self._descend(page, x, y, until)
                if here is page or not self._stray(here):
                    return here
        here = self._descend(window, x, y, until)
        if here is not window and self._stray(here):
            return self._hit_by_extents(window, x, y, until)
        return here

    def _descend(self, here, x, y, until):
        """Down from `here` by asking each element which child is at the point, until the
        clock reads `until`."""
        seen = {here.key}
        for _ in range(MAX_ANCESTORS):
            if self.clock() >= until:
                break
            if 'at_point' not in here._d:   # the window's was asked with its record
                self.fetch([(here, ('probe', x, y))])
            deeper = here._d.get('at_point')
            deeper = None if isinstance(deeper, Exception) else _key(deeper)
            if deeper is None or deeper in seen:
                break
            seen.add(deeper)
            here = Element(self, deeper, parent=here)
        return here

    def _stray(self, element):
        """An element a hit test can't trust: one claiming no parent (outside the app's tree), or
        an empty container (Electron answers the point with a childless panel over the whole
        window, which is not the window's child)."""
        if element.gone:
            return False
        if _key(element._field('parent', 'brief')) is None:
            return True
        return self._empty_container(element)

    def _empty_container(self, element):
        return element.role_name in EMPTY_CONTAINER_ROLES and not element._field('child_count', 'full')

    def _hit_by_extents(self, window, x, y, until):
        """The deepest element at a point found through the window's real children, each level's
        children and records asked at once: the topmost showing child that covers the point,
        passing over empty containers (Electron lays an empty panel over its page)."""
        here = window
        seen = {here.key}
        for _ in range(MAX_ANCESTORS):
            if self.clock() >= until:
                break
            kids = self._children_of([here])[:MAX_HIT_CHILDREN]
            if not kids:
                break
            self.fetch([(k, 'full') for k in kids])
            inside = [k for k in kids if isinstance(k._d.get('extents'), tuple) and _covers(k._d['extents'], x, y)]
            if not inside:
                break
            showing = [k for k in inside if self.has_state(k._d.get('state'), 'showing')]
            candidates = showing or inside
            full = [k for k in candidates if not self._empty_container(k)]
            if (full or candidates)[-1].key in seen:   # an app's children that loop
                break
            here = (full or candidates)[-1]
            seen.add(here.key)
            if here.role_name in DOCUMENT_ROLES:   # a page answers points itself (Chromium's does)
                deepest = self._descend(here, x, y, until)
                if deepest is here or not self._stray(deepest):
                    self._pages[window.key] = here.key
                    return deepest
        return here

    def note_focus(self, key):
        self._focus = key

    def is_focus(self, element):
        return element.key == self._focus or 'focused' in element.states

    def focused_editable_above(self, element):
        """The focused element, where `element` is a part of it: editable, under editable parents
        up to it (Chromium fires typing's text and caret events on the paragraph holding the
        caret, not on the composer that has focus). None otherwise. A round trip a level."""
        if self._focus is None or 'editable' not in element.states:
            return None
        node = element
        for _ in range(MAX_EDITABLE_DEPTH):
            up = node.parent
            if not up or 'editable' not in up.states:
                return None
            if up.key == self._focus:
                return up
            node = up
        log('no focused editable within %d levels of a typing event: not echoed' % MAX_EDITABLE_DEPTH)
        return None

    def editable_root_above(self, element):
        """The editable region `element` is a part of (Qt's editable combo box, whose line edit
        takes the focus): its topmost editable ancestor up an unbroken run of editable ones; None
        where its parent isn't editable. A round trip a level."""
        if 'editable' not in element.states:
            return None
        node, root = element, None
        for _ in range(MAX_EDITABLE_DEPTH):
            up = node.parent
            if not up or 'editable' not in up.states:
                return root
            node = root = up
        log('an editable region deeper than %d levels: its part answers for itself' % MAX_EDITABLE_DEPTH)
        return None

    def focused(self):
        if self._focus is not None:
            element = Element(self, self._focus)
            if not element.gone and 'focused' in element.states:
                return element
        # No event has said (the service started after the app did): look in the active window.
        level = [w for w in self._top_levels() if self.has_state(w._d.get('state'), 'active')]
        windows, visited = set(w.key for w in level), 0
        while level and visited < MAX_FOCUS_SEARCH:
            self.fetch([(e, 'brief') for e in level])
            for element in level:
                if self.has_state(element._d.get('state'), 'focused'):
                    self._focus = element.key
                    return element
            visited += len(level)
            level = self._children_of([e for e in level if e.key in windows
                                       or self.has_state(e._d.get('state'), 'showing')])
        return None


# --- The socket --------------------------------------------------------------------

EVENT_KINDS = (('object:state-changed:focused', 'focus'), ('object:text-caret-moved', 'caret'),
               ('object:text-selection-changed', 'caret'), ('object:text-changed', 'text'),
               ('object:children-changed', 'children'),
               ('object:property-change:accessible-name', 'name'),
               ('object:property-change:accessible-description', 'name'),
               ('window:create', 'window'), ('window:destroy', 'window')) + tuple(
    ('object:state-changed:' + state, 'state')
    for state in ('showing', 'enabled', 'checked', 'selected', 'expanded'))
LATER = '_record_of'   # an event's payload key: the element (key or ref) whose record is read as it is sent
READ = '_read_of'      # an event's payload key: (source key, detail1) of a typing read made as it is sent
RECORD_EVENTS = ('focus', 'caret', 'text')   # about the focused element, as B pushed them
FLUSH_MS = 30
REREADS = (0.150, 0.300, 0.600)   # seconds after a late flush read that a typing read is made
                                  # again, while focus stays; then it is left to the next event
OFFERED_KEPT = 64   # typing elements whose last offers are remembered, for coalescing a storm


def log(message):
    sys.stderr.write('porthole-a11y: %s\n' % message)
    sys.stderr.flush()


class Server:
    """Serves one client at a time (a new connection replaces the old) on a GLib main loop."""

    def __init__(self, path, adapter, glib, registry, clock=time.monotonic, store=None):
        self.path, self.adapter, self.glib, self.clock = path, adapter, glib, clock
        self.registry = registry   # pyatspi.Registry: the AT-SPI event listener
        self.store = store         # a StructureStore, or None to save nothing
        self._ops = dict(OPS, provisional=self._op_provisional)
        self._window_keys = {}     # window ref -> its structure's key, once the viewer asked
        self._walking = []         # per confirm walk under way: the refs whose children changed
        self._save_timer = None
        self.coalescer = Coalescer(FLUSH_MS / 1000.0)
        self.connected = False
        self._told = {}     # ref -> (value, length) of the last two elements offered, oldest first
        self._graves = Graves()   # refs that came back gone, for this client
        self._offered = {}  # (kind, ref) of a typing event -> the (kind, ref) it offered, last time
        self._listener = self._client = self._watch = self._timer = None
        self._buf = b''
        self._requests = collections.deque()   # (line, background) waiting to be answered
        self._serving = False   # an idle callback answers them, a request at a time
        self._rereads = {}   # source key -> (since, tries, kind, READ, focus): a late typing read
        self._rereading = None   # (since, tries) of the reread being made

    def start(self):
        self.start_store()
        try:
            os.unlink(self.path)
        except FileNotFoundError:
            pass
        self._listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        umask = os.umask(0o077)
        try:
            self._listener.bind(self.path)
        finally:
            os.umask(umask)
        os.chmod(self.path, 0o600)
        self._listener.listen(1)
        self._listener.setblocking(False)
        self.glib.io_add_watch(self._listener.fileno(), self.glib.IO_IN, self._on_accept)
        self.registry.registerEventListener(
            self.on_event, *sorted({name for name, _ in EVENT_KINDS}))

    # Requests.

    def answer(self, line):
        """One request line -> its reply. Logs the op and its time, never the request itself:
        a set_value carries the text, maybe a password."""
        rid = op = None
        started = time.monotonic()
        try:
            request = json.loads(line.decode('utf-8') if isinstance(line, bytes) else line)
            if isinstance(request, dict):
                rid, op = request.get('id'), request.get('op')
            reply = handle(request, self.adapter, self._ops, self._graves)
            self._dig_up(reply)
            if op == 'subtree' and request.get('ref') in self._window_keys:
                # After the reply is written: remembering a long list takes a while.
                self._later(self._remember, self._window_keys[request['ref']], reply)
            return reply
        except Exception as e:
            if means_gone(e):
                ref = request.get('ref') if isinstance(request, dict) else None
                if not isinstance(ref, str):
                    return {'id': rid, 'gone': True}
                try:   # gone only where its own object says so (L1)
                    if _gone_itself(self.adapter, ref):
                        self._graves.add(ref)
                        return {'id': rid, 'gone': True}
                except Exception:
                    pass
                return {'id': rid, 'late': True}
            log('%s answering %r: %s' % (type(e).__name__, op, e))
            return {'id': rid, 'error': '%s: %s' % (type(e).__name__, e)}
        finally:
            log('%s %.1f ms' % (op, (time.monotonic() - started) * 1000))

    def _dig_up(self, reply):
        """Refs an answer shows alive (a subtree's records, a hit or focus chain) are no longer
        gone, if they were thought so."""
        if not len(self._graves) or not isinstance(reply, dict):
            return
        records = list(reply.get('records') or ())
        if isinstance(reply.get('element'), dict):
            records.append(reply['element'])
        records.extend(reply.get('ancestors') or ())
        for r in records:
            if isinstance(r, dict) and isinstance(r.get('ref'), str):
                self._graves.discard(r['ref'])

    def send(self, obj):
        if self._client is None:
            return
        try:
            self._client.sendall((json.dumps(obj) + '\n').encode('utf-8'))
        except OSError:
            self._drop()

    def _on_accept(self, *_):
        try:
            conn, _ = self._listener.accept()
        except OSError:
            return True
        self._drop()
        self.start_over()
        self._requests.clear()
        self._serving = False   # whatever happened to the last client's, nothing is served now
        conn.setblocking(True)
        self._client, self._buf, self.connected = conn, b'', True
        self._watch = self.glib.io_add_watch(
            conn.fileno(), self.glib.IO_IN | self.glib.IO_HUP | self.glib.IO_ERR, self._on_client)
        return True

    def start_over(self):
        """A new client: the viewer has let go of all it held (its reset), and asks afresh."""
        self._graves.clear()
        self._rereads.clear()

    def _drop(self, keep_watch=False):
        if self._watch is not None and not keep_watch:
            self.glib.source_remove(self._watch)
        self._watch = None
        if self._client is not None:
            try:
                self._client.close()
            except OSError:
                pass
        self._client, self.connected = None, False
        self.coalescer.flush()   # nobody to tell

    def _on_client(self, fd, cond):
        try:
            data = self._client.recv(65536) if self._client is not None else b''
        except OSError:
            data = b''
        if not data:
            self._drop(keep_watch=True)
            return False
        self._buf += data
        while b'\n' in self._buf:
            line, self._buf = self._buf.split(b'\n', 1)
            if line.strip():
                self._requests.append((line, _background(line)))
        if self.glib is None:
            while self._serve_one():
                pass
        elif self._requests and not self._serving:
            self._serving = True
            # At the priority of events and the socket, taking turns with them: at idle priority
            # a steady flow of events would hold every question back.
            self.glib.idle_add(self._serve_one, priority=self.glib.PRIORITY_DEFAULT)
        return self._client is not None and self._watch is not None

    def _serve_one(self):
        """Answers the first request waiting that a reader waits on, else the first background
        fetch. A GLib idle callback: True while more wait. Between two, the loop takes events and
        new requests, so one arriving behind a fetch still goes before it."""
        if self._client is None:
            self._requests.clear()
        if self._requests:
            i = next((i for i, (_, background) in enumerate(self._requests) if not background), 0)
            line = self._requests[i][0]
            del self._requests[i]
            self.send(self.answer(line))
        self._serving = bool(self._requests) and self._client is not None
        return self._serving

    # Saved structure.

    def start_store(self):
        if self.store is not None:
            self.store.load()

    def _op_provisional(self, request, adapter):
        """A window's saved structure, if its top two levels, fetched live now, match one: each
        node by path, its frame placed by the live window. Confirms follow as events."""
        xid = _field(request, 'xid', int)
        window = adapter.window(xid) if self.store is not None else None
        if window is None:
            return {'records': []}
        key = window_key(adapter, window)
        self._window_keys[window.ref] = key
        records, truncated = subtree_records(adapter, window, FINGERPRINT_LIMIT, FINGERPRINT_DEADLINE,
                                             structure.FINGERPRINT_DEPTH)
        if not structure.two_levels_known(records, truncated):
            return {'records': []}
        nodes = self.store.offer(key, structure.fingerprint(records))
        if nodes is None:
            return {'records': []}
        x, y = records[0]['extents'][:2]
        for node in nodes:
            node['frame'] = [node['frame'][0] + x, node['frame'][1] + y] + node['frame'][2:]
        self._save_soon()
        self._later(self._confirm, window.ref, key, [n['path'] for n in nodes])
        return {'records': nodes}

    def _confirm(self, ref, key, paths):
        """Walk the window live and answer each provisional path with its live ref and record, or
        null for gone, naming the window (another may hold the same paths); what was walked is
        the window's structure from now on. A GLib idle callback, a round of the walk at a time,
        so the loop answers the viewer's requests between rounds."""
        try:
            root = self.adapter.resolve(ref)
            if root is None:
                raise Gone(ref)
            unsure = set()
            walk = walk_records(self.adapter, root, WARM_LIMIT, unsure=unsure)
        except Exception:
            walk, unsure = None, set()
        changed = set()
        self._walking.append(changed)
        return self._confirm_round(ref, key, paths, (walk, unsure), None, changed)

    def _confirm_round(self, ref, key, paths, walking, paused_at, changed):
        walk, unsure = walking
        clock = getattr(self.adapter, 'clock', time.monotonic)
        try:
            if walk is None:
                raise Gone(ref)
            walk.send(None if paused_at is None else clock() - paused_at)
            self._later(self._confirm_round, ref, key, paths, walking, clock(), changed)
            return False
        except StopIteration as done:
            records, truncated = done.value
        except Exception:
            records, truncated = [], False   # the window went, or can't say: all of it is gone
        self._walking = [c for c in self._walking if c is not changed]
        live = structure.paths(records)
        sent = showing_children(records, truncated, unsure)
        by_path = {live[r['ref']]: sent[r['ref']] for r in records}
        for path in paths:
            found = by_path.get(path)
            self.send({'event': 'confirm', 'window': ref, 'path': path,
                       'ref': None if found is None else found['ref'], 'record': found})
        # A list it walked changed between its rounds: what it gathered mixes two states.
        if not changed & {r['ref'] for r in records}:
            self._remember(key, {'records': records, 'truncated': truncated})
        return False

    def _remember(self, key, reply):
        """A window's walk, kept as its structure if it saw the top two levels. A GLib idle
        callback, so False."""
        records = reply.get('records')
        if key is None or self.store is None or not records:
            return False
        if structure.two_levels_known(records, reply.get('truncated', True)):
            self.store.remember(key, records)
            self._save_soon()
        return False

    def _later(self, fn, *args):
        if self.glib is None:
            fn(*args)
        else:
            self.glib.idle_add(fn, *args)

    def _save_soon(self):
        """Write now if a minute has passed since the last write, else once it has."""
        self.store.save()
        if self.store.dirty and self._save_timer is None and self.glib is not None:
            self._save_timer = self.glib.timeout_add_seconds(
                max(1, math.ceil(self.store.due())), self._on_save_timer)

    def _on_save_timer(self):
        self._save_timer = None
        self._save_soon()
        return False

    def quit(self):
        """At the app's exit or ours: write what the store holds."""
        if self.store is not None:
            self.store.save(force=True)

    def stop(self):
        if self.registry is not None:
            self.registry.stop()

    def on_quit_signal(self, *_):
        self.quit()
        self.stop()
        return False

    # Events.

    def on_event(self, event):
        offers = []
        try:
            kind_of = str(event.type)
            kind = next((k for name, k in EVENT_KINDS if kind_of.startswith(name)), None)
            if kind is None:
                return
            key = (event.source.app.bus_name, event.source.path)
            self._graves.discard(key[0] + key[1])   # the app speaks of it: it is there
            if kind == 'children':
                for changed in self._walking:
                    changed.add(key[0] + key[1])
            if kind in RECORD_EVENTS:
                self._rereads.clear()   # read now, or made again as it goes: newer than any pending
            if kind == 'focus' and event.detail1:
                self.adapter.note_focus(key)
            if not self.connected:
                return
            element = self.adapter.element(key)
            if kind == 'children':
                offers.append(('children', {'ref': element.ref}))
            elif kind == 'window':
                offers.append(('window', {'ref': element.ref, 'opened': kind_of.startswith('window:create')}))
            elif kind == 'state':
                offers.append(('state', self._state(element, kind_of, event)))
            elif kind == 'name':   # read when it goes: a label that changes fast is read once
                offers.append(('name', {'ref': element.ref, LATER: key}))
            elif kind != 'focus' and self._coalesced(kind, element.ref):
                pass   # what it told last time is still held: read once, as it goes
            else:
                if kind == 'focus':
                    offers.append(('state', self._state(element, kind_of, event)))
                read_from = len(offers)
                try:
                    self._read_typing(kind, element, event, offers)
                except (Timeout, Gone) as e:
                    if isinstance(e, Gone) and e.ref == element.ref:
                        raise
                    # Slow, or a part gone mid-read: the read itself (the region's, where the
                    # source is its part) is made again as it goes, once.
                    del offers[read_from:]
                    offers.append((kind, {'ref': element.ref, READ: (key, event.detail1)}))
                if kind != 'focus':
                    self._remember_offered((kind, element.ref), [(k, p['ref']) for k, p in offers[read_from:]])
        except Exception:
            pass   # the element died on the way; the next event will say what's current
        now = self.clock()
        for offered, payload in offers:
            self._send_ready(self.coalescer.offer(offered, payload, now))
        self._keep_timer()

    def _keep_timer(self):
        if (self.coalescer.pending or self._rereads) and self._timer is None and self.glib is not None:
            self._timer = self.glib.timeout_add(FLUSH_MS, self._on_timer)

    def _remember_offered(self, key, offered):
        """What a typing event offered, kept while any of it may still be held: Chromium makes a
        new part on many keystrokes, so the oldest go past OFFERED_KEPT."""
        self._offered.pop(key, None)
        self._offered[key] = offered
        while len(self._offered) > OFFERED_KEPT:
            del self._offered[next(iter(self._offered))]

    def _coalesced(self, kind, ref):
        """A typing event whose offers are all still held: they are read again as they go, rather
        than this one read now. A storm of keystrokes costs the app a read a flush, not an event."""
        offered = self._offered.get((kind, ref))
        if not offered or not all(self.coalescer.holds(k, r) for k, r in offered):
            return False
        for k, r in offered:
            if not self.coalescer.holds_read(k, r):   # a held read is made afresh as it goes anyway
                self.coalescer.later(k, r)
        return True

    def _read_typing(self, kind, element, event, offers):
        """A focus, caret or text event's records, read now, into `offers`."""
        if (event.detail1 if kind == 'focus' else self.adapter.is_focus(element)):
            told = record(element)
            offers.extend(self._record_events(kind, told))
            # Focus on a part of an editable region whose text is put together from its
            # parts: the region, whose text holds the part's, is what a reader is on and
            # hears typing in (the viewer sends focus there too). Elsewhere (Qt's combo box
            # has no text) the part is the field. A region is no part of one: nothing above
            # it is asked, keystroke by keystroke.
            root = None if told.get('flat') else getattr(
                self.adapter, 'editable_root_above', lambda e: None)(element)
            held = record(root) if root is not None else None
            if held is not None and held.get('flat'):
                offers.extend(self._record_events('text' if kind == 'focus' else kind, held))
        elif kind != 'focus':   # typing in a part of the focused editable is the editable's
            root = getattr(self.adapter, 'focused_editable_above', lambda e: None)(element)
            if root is not None:
                offers.extend(self._record_events(kind, record(root)))

    @staticmethod
    def _state(element, kind_of, event):
        return {'ref': element.ref, 'state': kind_of.split(':')[2], 'on': bool(event.detail1)}

    def _record_events(self, kind, payload):
        offers = [(kind, payload)]
        ref, now = payload['ref'], (payload['value'], payload['length'])
        told = self._told.pop(ref, None)
        self._told[ref] = now   # the last two told: a focused part, and the region it is part of
        while len(self._told) > 2:
            del self._told[next(iter(self._told))]
        # Some toolkits (Zoom's Qt fields) never send text-changed; typing only moves the caret.
        if kind == 'caret' and told is not None and told != now:
            offers.append(('text', payload))
        return offers

    def _send_ready(self, released):
        """Sends the coalescer's released events, reading the record of one held as LATER (or the
        typing read of one held as READ) now; one whose element has gone meanwhile, or that is
        late again, goes unsent: the next event will say what's current. A typing read late again
        stays pending while focus stays where it was: read again at each of REREADS after it, one
        at a time, then left to the next event (the last keystroke's text is told once the app is
        free, and an app slow for good isn't read without end). A caret read that
        changed the text is a text event too, as when offered."""
        sent = set()
        for ready in released:
            reading = ready.pop(READ, None)
            key = ready.pop(LATER, None)
            kind = ready['event']
            outs = [ready]
            if reading is not None or key is not None:
                try:
                    outs = self._read_ready(kind, reading, key)
                except Timeout:
                    since, tries = self._rereading or (self.clock(), 0)
                    if reading is not None and self.connected and tries < len(REREADS):
                        self._rereads.clear()
                        self._rereads[reading[0]] = (since, tries, kind, reading,
                                                     getattr(self.adapter, '_focus', None))
                    continue
                except Exception:
                    continue
            for out in outs:
                said = (out['event'], out.get('ref'), out.get('state'))
                if out['event'] not in RECORD_EVENTS or said not in sent:
                    sent.add(said)
                    self.send(out)

    def _read_ready(self, kind, reading, key):
        """The events a held read tells, read now: a typing read made again from its source (the
        region it is part of, where it is one), or a record (LATER)."""
        if reading is not None:
            offers = []
            source, detail1 = reading
            self._read_typing(kind, self.adapter.element(source),
                              types.SimpleNamespace(detail1=detail1), offers)
            return [dict(p, event=k) for k, p in offers]
        acc = self.adapter.resolve(key) if isinstance(key, str) else self.adapter.element(key)
        ready = dict(record(acc), event=kind)
        if kind not in RECORD_EVENTS:
            return [ready]
        payload = {k: v for k, v in ready.items() if k != 'event'}
        return [ready] + [dict(p, event=k) for k, p in self._record_events(kind, payload)[1:]]

    def tick(self, now=None):
        now = self.clock() if now is None else now
        self._send_ready(self.coalescer.flush(now))
        for source, (since, tries, kind, reading, focus) in list(self._rereads.items()):
            if now < since + REREADS[tries]:
                continue
            del self._rereads[source]
            if focus == getattr(self.adapter, '_focus', None):   # focus left: nothing to tell
                self._rereading = (since, tries + 1)
                try:
                    self._send_ready([{'event': kind, 'ref': None, READ: reading}])
                finally:
                    self._rereading = None

    def _on_timer(self):
        self.tick()
        if self.coalescer.pending or self._rereads:
            return True
        self._timer = None
        return False


PRIME_QUIET = 3.0    # seconds with no children-changed before a priming run counts the app settled
PRIME_BOUND = 60.0   # the longest a priming run waits for that
PRIME_TICK_MS = 250


class Primer:
    """--prime, at install: a throwaway run of the app, with nobody's data and no viewer, waits
    for the app's first window to settle (no children-changed for PRIME_QUIET seconds; at
    PRIME_BOUND, whatever shows), saves the structure of every showing window as primed, and
    writes the marker file the installer waits for. The store merges with the file as it saves,
    so neither this run nor a user's running container loses the other's structures."""

    def __init__(self, adapter, store, marker, clock=time.monotonic):
        self.adapter, self.store, self.marker, self.clock = adapter, store, marker, clock
        self.started = self.changed = clock()

    def on_event(self, event):
        """A children-changed event: the app is still building its window."""
        self.changed = self.clock()

    def tick(self, now=None):
        """None while waiting, True once primed, False when it gave up. An app still changing at
        PRIME_BOUND (a sign-in QR code that refreshes for ever) is on its first-run screen all the
        same: whatever window it shows then is saved."""
        now = self.clock() if now is None else now
        quiet, bound = now - self.changed >= PRIME_QUIET, now - self.started >= PRIME_BOUND
        if quiet or bound:
            try:
                windows = self.adapter.showing_windows()
            except Exception as e:
                log('priming: no windows yet (%s: %s)' % (type(e).__name__, e))
                windows = []
            if windows:
                if not quiet:
                    log('priming: still changing after %d s; saving what shows' % PRIME_BOUND)
                return self._snapshot(windows)
        if bound:
            log('priming: gave up after %d s: no window showed' % PRIME_BOUND)
            return False
        return None

    def _snapshot(self, windows):
        self.store.load()
        kept = 0
        for window in windows:
            try:
                key = window_key(self.adapter, window)
                records, truncated = subtree_records(self.adapter, window, WARM_LIMIT)
            except Exception as e:
                log('priming: skipped a window (%s: %s)' % (type(e).__name__, e))
                continue
            if structure.two_levels_known(records, truncated) and \
                    self.store.remember(key, records, primed=True):
                kept += 1
        self.store.save(force=True)
        if self.store.dirty:
            log('priming: the structure could not be saved')
            return False
        try:
            with open(self.marker, 'w'):
                pass
        except OSError as e:
            log('priming: no marker written: %s' % e)
            return False
        log('priming: saved %d of %d windows' % (kept, len(windows)))
        return True


def parse_args(argv):
    """-> (socket path, structure path, prime)"""
    parser = argparse.ArgumentParser(prog='porthole_a11y.py')
    parser.add_argument('socket', nargs='?', default=SOCKET_PATH)
    parser.add_argument('--structure', default=STRUCTURE_PATH,
                        help='where saved window structure is kept (default %(default)s)')
    parser.add_argument('--prime', action='store_true',
                        help='save the first settled layout as primed, write "primed" beside it, and exit')
    args = parser.parse_args(argv)
    return args.socket, args.structure, args.prime


def _quit_with_parent(signum):
    """child.sh starts this service and then execs the app, so the app is the parent: have its
    exit arrive here as a signal, to save before the container goes."""
    try:
        import ctypes
        ctypes.CDLL(None, use_errno=True).prctl(1, signum)   # PR_SET_PDEATHSIG
    except Exception as e:
        log('no signal at the app\'s exit: %s' % e)


def main(argv=None):
    import signal
    import pyatspi
    from gi.repository import Atspi, Gio, GLib
    path, structure_path, prime = parse_args(sys.argv[1:] if argv is None else argv)
    if not prime:
        _quit_with_parent(signal.SIGTERM)

    @functools.lru_cache(maxsize=None)
    def role_name(number):
        try:
            return Atspi.role_get_name(Atspi.Role(number))
        except Exception:
            return 'unknown'
    bits = {name: int(getattr(Atspi.StateType, name.upper().replace(' ', '_')))
            for name in STATE_NAMES + ('defunct',)}
    bus = GioBus(Gio, GLib, GioBus.address(Gio, GLib))
    adapter = AtspiAdapter(bus, role_name=role_name, state_bits=bits)
    store = structure.StructureStore(structure_path, log=log)
    if prime:
        return _prime(adapter, store, os.path.join(os.path.dirname(structure_path), 'primed'),
                      GLib, pyatspi.Registry)
    server = Server(path, adapter, GLib, pyatspi.Registry,
                    store=store)
    server.start()
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        GLib.unix_signal_add(GLib.PRIORITY_HIGH, signum, server.on_quit_signal)
    try:
        pyatspi.Registry.start()   # runs the GLib loop and the AT-SPI event pump
    finally:
        server.quit()


def _prime(adapter, store, marker, glib, registry):
    """Run a Primer on the GLib loop until it primes or gives up: exit 0 or 1."""
    try:
        os.unlink(marker)   # a marker from an earlier priming says nothing about this one
    except OSError:
        pass
    primer = Primer(adapter, store, marker)
    result = []

    def on_tick():
        outcome = primer.tick()
        if outcome is None:
            return True
        result.append(outcome)
        registry.stop()
        return False
    registry.registerEventListener(primer.on_event, 'object:children-changed')
    glib.timeout_add(PRIME_TICK_MS, on_tick)
    registry.start()
    return 0 if result and result[0] else 1


if __name__ == '__main__':
    sys.exit(main())
