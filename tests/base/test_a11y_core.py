# platform: host-agnostic -- the guest accessibility service's pure core
"""porthole_a11y core: records, request dispatch, event coalescing, offset conversion."""

import importlib.util
from pathlib import Path
import unittest

_spec = importlib.util.spec_from_file_location(
    'porthole_a11y', Path(__file__).resolve().parents[2] / 'base' / 'porthole_a11y.py')
a11y = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(a11y)


class Fake:
    def __init__(self, ref='r1', role_name='push button', name='', states=(), text=None,
                 children=(), parent=None, alive=True, **kw):
        self.ref, self.role_name, self.name = ref, role_name, name
        self.description = kw.get('description', '')
        self.states = set(states)
        self._text = text
        self._children = list(children)
        self.parent = parent
        self.alive = alive
        self.actions = kw.get('actions', [])
        self.caret = kw.get('caret')
        self.selection = kw.get('selection')
        self.value = kw.get('value')
        self.landmark = kw.get('landmark')
        self.calls = []

    def extents(self):
        return (1, 2, 30, 40)

    @property
    def child_count(self):
        return len(self._children)

    def children(self):
        return list(self._children)

    def text(self):
        return self._text

    def range_extents(self, start, end):
        return (start, end, 5, 6)

    def offset_at(self, x, y):
        return x + y

    def set_value(self, text):
        self.calls.append(('set_value', text))
        return True, False

    def set_selection(self, start, end):
        self.calls.append(('set_selection', start, end))
        return True

    def press(self):
        self.calls.append(('press',))
        return True

    def grab_focus(self):
        self.calls.append(('grab_focus',))
        return False


class FakeAdapter:
    def __init__(self, *objs, windows=None, hit=None, focused=None):
        self.objs = {o.ref: o for o in objs}
        self.windows, self.hit_result, self.focused_result = windows or {}, hit, focused

    def resolve(self, ref):
        return self.objs.get(ref)

    def window(self, xid):
        return self.windows.get(xid)

    def hit(self, xid, x, y):
        return self.hit_result

    def focused(self):
        return self.focused_result


def password():
    return Fake('pw', 'password text', states={'editable', 'password'}, text='hunter22',
                caret=3, selection=(1, 2))


class RoleMapTests(unittest.TestCase):
    def test_a_landmark_is_a_group_with_webkits_landmark_subrole(self):
        for kind, subrole in (('main', 'AXLandmarkMain'), ('navigation', 'AXLandmarkNavigation'),
                              ('banner', 'AXLandmarkBanner'), ('complementary', 'AXLandmarkComplementary'),
                              ('contentinfo', 'AXLandmarkContentInfo'), ('search', 'AXLandmarkSearch'),
                              ('application', 'AXLandmarkApplication'), ('main navigation', 'AXLandmarkMain')):
            r = a11y.record(Fake(role_name='landmark', landmark=kind))
            self.assertEqual((r['role'], r['subrole']), ('AXGroup', subrole), kind)

    def test_a_landmark_of_no_kind_10_9_knows_is_a_plain_group(self):
        for kind in (None, '', 'region', 'form', 'mystery'):
            r = a11y.record(Fake(role_name='landmark', landmark=kind))
            self.assertEqual((r['role'], r['subrole']), ('AXGroup', None), kind)

    def test_role_map_entry_password_textarea(self):
        self.assertEqual(a11y.record(Fake(role_name='entry'))['role'], 'AXTextField')
        pw = a11y.record(password())
        self.assertEqual((pw['role'], pw['subrole']), ('AXTextField', 'AXSecureTextField'))
        self.assertEqual(a11y.record(Fake(role_name='text', states={'multi line'}))['role'], 'AXTextArea')
        self.assertEqual(a11y.record(Fake(role_name='text'))['role'], 'AXTextField')
        tab = a11y.record(Fake(role_name='page tab'))
        self.assertEqual((tab['role'], tab['subrole']), ('AXRadioButton', 'AXTabButton'))
        self.assertEqual(a11y.record(Fake(role_name='mystery'))['role'], 'AXGroup')
        self.assertEqual(a11y.ROLE_MAP['push button'], 'AXButton')
        self.assertEqual(a11y.ROLE_MAP['button'], 'AXButton')   # libatspi 2.56's name for it

    def test_menus_are_menus_not_groups(self):
        for role, mac in (('menu bar', 'AXMenuBar'), ('menu', 'AXMenu'), ('popup menu', 'AXMenu'),
                          ('menu item', 'AXMenuItem'), ('check menu item', 'AXMenuItem'),
                          ('radio menu item', 'AXMenuItem')):
            self.assertEqual(a11y.record(Fake(role_name=role))['role'], mac, role)


    def test_documents_are_groups_never_web_areas(self):
        # 10.9's VoiceOver takes an AXWebArea for WebKit's and asks it what only WebKit answers.
        self.assertNotIn('AXWebArea', a11y.ROLE_MAP.values())
        for role in ('document web', 'document frame'):
            r = a11y.record(Fake(role_name=role, name='Signal'))
            self.assertEqual((r['role'], r['label']), ('AXGroup', 'Signal'), role)
            self.assertEqual(a11y.brief(Fake(role_name=role))['role'], 'AXGroup', role)


    def test_table_rows_and_tree_items_are_rows(self):
        for role in ('table row', 'tree item'):
            self.assertEqual(a11y.record(Fake(role_name=role))['role'], 'AXRow', role)
        for role, mac in (('tree', 'AXOutline'), ('tree table', 'AXOutline'), ('list box', 'AXList')):
            self.assertEqual(a11y.record(Fake(role_name=role))['role'], mac, role)

    def test_a_list_item_is_a_row_only_in_a_list_table_or_outline(self):
        for parent in ('list', 'list box', 'table', 'tree', 'tree table'):
            item = Fake(role_name='list item', parent=Fake('p', parent))
            self.assertEqual(a11y.record(item)['role'], 'AXRow', parent)
            self.assertEqual(a11y.brief(item)['role'], 'AXRow', parent)
        for parent in (Fake('p', 'panel'), Fake('p', 'section'), None):
            item = Fake(role_name='list item', parent=parent)
            self.assertEqual(a11y.record(item)['role'], 'AXGroup', parent and parent.role_name)


    def test_anything_editable_is_a_text_field_or_area(self):
        for role in ('section', 'paragraph', 'panel', 'document web', 'entry', 'text'):
            field = Fake(role_name=role, states={'editable', 'focused'}, text='hi', caret=1, selection=(0, 1))
            r = a11y.record(field)
            self.assertEqual((r['role'], r['value'], r['length'], r['caret'], r['selection']),
                             ('AXTextField', 'hi', 2, 1, [0, 1]), role)
            area = a11y.record(Fake(role_name=role, states={'editable', 'multi line'}, text='a\nb', caret=3))
            self.assertEqual((area['role'], area['value'], area['length']), ('AXTextArea', 'a\nb', 3), role)
        pw = a11y.record(Fake('pw', 'password text', states={'editable', 'password'}, text='hunter22'))
        self.assertEqual((pw['role'], pw['subrole'], pw['value']), ('AXTextField', 'AXSecureTextField', None))
        label = a11y.record(Fake(role_name='label', states={'multi line'}, text='Two\nlines'))
        self.assertEqual(label['role'], 'AXStaticText')   # a label that wraps is still a label


    def test_only_an_editable_root_is_text_and_its_parts_carry_none(self):
        # Blink and Gecko make everything inside a contenteditable editable: a Thunderbird draft's
        # paragraphs, links and lists. Only the root, whose parent isn't editable, is a text field,
        # and only it carries the text; its parts are what their roles say, with no text of their own.
        body = Fake('b', 'section', states={'editable', 'multi line'}, text='Hi there', parent=Fake('f', 'frame'))
        para = Fake('p', 'paragraph', states={'editable'}, text='Hi there', parent=body)
        link = Fake('l', 'link', states={'editable'}, text='there', parent=para, actions=['jump'])
        r = a11y.record(body)
        self.assertEqual((r['role'], r['value'], r['length']), ('AXTextArea', 'Hi there', 8))
        r = a11y.record(para)
        self.assertEqual((r['role'], r['value'], r['length']), ('AXGroup', None, None))
        r = a11y.record(link)
        self.assertEqual((r['role'], r['value'], r['length'], r['actions']), ('AXLink', None, None, ['jump']))
        self.assertEqual(a11y.brief(link)['role'], 'AXLink')
        self.assertEqual(a11y.record(Fake('e', 'entry', states={'editable'}, text='x'))['role'], 'AXTextField')

    def test_an_editable_region_of_blocks_reads_as_its_parts_text_and_a_secret_one_not_at_all(self):
        E = a11y.EMBEDDED
        first = Fake('p1', 'paragraph', states={'editable'}, text='Hi', caret=-1)
        second = Fake('p2', 'paragraph', states={'editable'}, text='there', caret=2)
        hint = Fake('h', 'section', text='Message', caret=-1)
        body = Fake('b', 'section', states={'editable', 'multi line'}, text=E * 3, caret=2,
                    children=[hint, first, second])
        r = a11y.record(body)
        self.assertEqual((r['value'], r['length'], r['caret'], r['placeholder']), ('Hi\nthere', 8, 5, 'Message'))
        secret = Fake('s', 'password text', states={'editable', 'password'}, text=E, children=[first])
        r = a11y.record(secret)
        self.assertEqual((r['value'], r['caret'], r['selection']), (None, None, None))
        self.assertNotIn('placeholder', r)

    def test_every_record_says_its_atspi_role(self):
        # The viewer names an unnamed button from a tool tip child, which only this tells apart.
        self.assertEqual(a11y.record(Fake(role_name='tool tip'))['atspi_role'], 'tool tip')
        self.assertEqual(a11y.record(Fake(role_name='push button'))['atspi_role'], 'push button')


E = a11y.EMBEDDED


def block(ref, text, caret=-1, selection=None, children=(), role='paragraph', editable=True, **kw):
    return Fake(ref, role, states={'editable'} if editable else set(), text=text, caret=caret,
                selection=selection, children=children, **kw)


def region(*blocks, caret=-1, selection=None):
    return Fake('root', 'section', states={'editable', 'multi line', 'focusable'}, text=E * len(blocks),
                caret=caret, selection=selection, children=list(blocks))


class FlatTests(unittest.TestCase):
    """An editable region read from its parts (Chromium's contenteditable): what isn't plain
    text inside it, its selection and caret across blocks, and its empty lines."""

    def value(self, root):
        r = a11y.record(root)
        return r['value'], r['caret'], r['selection'], r.get('placeholder')

    def test_an_image_part_without_text_is_its_name_or_an_object_character(self):
        # Signal's emoji are images, with no Text interface: typing after one is still heard.
        emoji = Fake('i1', 'image', name='\U0001F600')
        bare = Fake('i2', 'image')
        para = block('p1', 'hi ' + E + ' yo' + E, caret=4, children=[emoji, bare])
        self.assertEqual(self.value(region(para)), ('hi \U0001F600 yo' + E, 4, None, None))
        para.caret = 7
        self.assertEqual(self.value(region(para))[1], 7)
        self.assertEqual(a11y.handle({'id': 1, 'op': 'text', 'ref': 'root', 'start': 0, 'end': 4},
                                     FakeAdapter(region(para)))['text'], 'hi \U0001F600')

    def test_a_secret_part_is_never_read_into_the_region(self):
        secret = Fake('pw', 'password text', states={'editable', 'password'}, text='hunter22')
        value = self.value(region(block('p1', 'pin ' + E, children=[secret])))[0]
        self.assertNotIn('hunter22', value)
        self.assertEqual(value, 'pin ' + E)

    def test_a_selection_across_blocks_is_the_whole_of_it(self):
        # Select All: every block reports its part, and the region the blocks it spans.
        p1, p2 = block('p1', 'ab', selection=(0, 2)), block('p2', 'cd', selection=(0, 2))
        self.assertEqual(self.value(region(p1, p2, selection=(0, 2)))[2], [0, 5])
        p1.selection, p2.selection = (1, 2), (0, 1)
        self.assertEqual(self.value(region(p1, p2, selection=(0, 2)))[2], [1, 4])
        self.assertEqual(self.value(region(p1, p2))[2], [1, 4])   # the region says nothing itself
        # Where no part says, the region's own selection is all there is.
        p1.selection = p2.selection = None
        self.assertEqual(self.value(region(p1, p2, selection=(1, 2)))[2], [3, 5])

    def test_a_caret_set_at_a_lines_end_stays_on_that_line(self):
        p1, p2 = block('p1', 'ab'), block('p2', 'cd')
        root = region(p1, p2)
        a11y.handle({'id': 1, 'op': 'set_selection', 'ref': 'root', 'start': 2, 'end': 2}, FakeAdapter(root))
        self.assertEqual((p1.calls, p2.calls), ([('set_selection', 2, 2)], []))
        a11y.handle({'id': 1, 'op': 'set_selection', 'ref': 'root', 'start': 3, 'end': 3}, FakeAdapter(root))
        self.assertEqual(p2.calls, [('set_selection', 0, 0)])

    def test_a_range_set_across_blocks_is_set_where_one_object_can_say_it(self):
        p1, p2 = block('p1', 'ab'), block('p2', 'cd')
        root = region(p1, p2)
        ask = lambda s, e: a11y.handle({'id': 1, 'op': 'set_selection', 'ref': 'root', 'start': s, 'end': e},
                                       FakeAdapter(root))
        ask(0, 5)   # whole blocks: the region's own offsets say it
        self.assertEqual((root.calls, p1.calls, p2.calls), ([('set_selection', 0, 2)], [], []))
        ask(3, 4)   # inside one block: that block's
        self.assertEqual(p2.calls, [('set_selection', 0, 1)])
        ask(1, 2)   # up to a line's end, not past its break
        self.assertEqual(p1.calls, [('set_selection', 1, 2)])
        ask(1, 4)   # from inside one block into another: no one object's offsets say it
        self.assertEqual(p1.calls[-1], ('set_selection', 1, 2))
        self.assertEqual(len(root.calls), 1)
        # Review4 M1: the whole of a draft ending in an empty line (after Return) is the whole.
        p1, p2 = block('p1', 'abc'), block('p2', '\n')
        root = region(p1, p2)
        a11y.handle({'id': 1, 'op': 'set_selection', 'ref': 'root', 'start': 0, 'end': 4}, FakeAdapter(root))
        self.assertEqual((root.calls, p1.calls, p2.calls), ([('set_selection', 0, 2)], [], []))

    def test_a_range_ending_in_a_mention_is_clipped_before_it_not_run_to_the_lines_end(self):
        # Review4 M2: "hi @Alice yo", (0, 5) ends inside the mention: the line's own offsets can
        # say up to the mention, never " yo" past it.
        mention = block('m1', '@Alice', role='section', editable=False)
        para = block('p1', 'hi ' + E + ' yo', children=[mention])
        root = region(para)
        a11y.handle({'id': 1, 'op': 'set_selection', 'ref': 'root', 'start': 0, 'end': 5}, FakeAdapter(root))
        self.assertEqual(para.calls, [('set_selection', 0, 3)])

    def test_an_image_with_an_empty_text_is_its_name(self):
        # Review4 M3: an emoji image that has a Text interface answering '' is still the emoji.
        emoji = Fake('i1', 'image', name='\U0001F600', text='')
        para = block('p1', 'a' + E + 'b', children=[emoji])
        self.assertEqual(self.value(region(para))[0], 'a\U0001F600b')

    def test_a_carets_box_at_a_lines_end_is_on_that_line(self):
        # Review4 M4: the box of the caret at the end of "ab" is after "b", not at "cd"'s start.
        p1, p2 = block('p1', 'ab'), block('p2', 'cd')
        root = region(p1, p2)
        self.assertEqual(a11y._in_part(root, 2, 3)[0], p1)
        self.assertEqual(a11y._in_part(root, 2, 2)[0], p1)
        self.assertEqual(a11y._in_part(root, 3, 4), (p2, 0, 1, None))   # a character is its own

    def test_a_carets_box_at_a_lines_end_is_the_right_edge_of_its_last_character(self):
        # Review5 M3: Chromium boxes an empty range as an empty rect (its own UIA provider special-
        # cases them), so the caret at the end of "ab" is the right edge of "b": (1, 2) asked of p1,
        # whose box the fake makes (1, 2, 5, 6), so the edge is at x 6, no wider than nothing.
        p1, p2 = block('p1', 'ab'), block('p2', 'cd')
        root = region(p1, p2)
        ad = FakeAdapter(root)
        box = lambda s, e: a11y.handle({'id': 1, 'op': 'range_extents', 'ref': 'root', 'start': s, 'end': e}, ad)['extents']
        self.assertEqual(box(2, 2), [6, 2, 0, 6])
        self.assertEqual(box(2, 3), [6, 2, 0, 6])   # the break itself: where the line ends
        self.assertEqual(box(3, 4), [0, 1, 5, 6])   # a character is its own
        # An empty line (after Return) has no character: the caret on it is its block's left edge,
        # the fake's (1, 2, 30, 40), at its end too.
        p1, p2, p3 = block('p1', 'ab'), block('p2', ''), block('p3', 'cd')
        ad = FakeAdapter(region(p1, p2, p3))
        self.assertEqual(box(3, 3), [1, 2, 0, 40])
        self.assertEqual(box(2, 2), [6, 2, 0, 6])

    def test_a_region_past_its_parts_budget_says_so_once(self):
        # Review4 M7: past MAX_FLAT_NODES the rest is left out, and logged, once.
        n = a11y.MAX_FLAT_NODES + 5
        root = region(*[block('p%d' % i, 'x') for i in range(n)])
        said = []
        log, a11y.log = a11y.log, said.append
        try:
            value = self.value(root)[0]
        finally:
            a11y.log = log
        self.assertLess(value.count('x'), n)
        self.assertEqual(len(said), 1)
        self.assertIn(str(a11y.MAX_FLAT_NODES), said[0])

    def test_a_mention_mid_line_is_text_in_place_and_only_a_hint_beside_the_text_is_the_placeholder(self):
        # Quill renders a mention as a non-editable embed inside the line.
        mention = block('m1', '@Alice', role='section', editable=False)
        para = block('p1', 'hi ' + E + ' yo', caret=4, children=[mention])
        hint = block('h1', 'Message Alice', role='section', editable=False)
        value, caret, _, placeholder = self.value(region(hint, para))
        self.assertEqual((value, caret, placeholder), ('hi @Alice yo', 9, 'Message Alice'))

    def test_empty_blocks_are_empty_lines_and_an_empty_composer_is_empty(self):
        hint = block('h1', 'Message Alice', role='section', editable=False)
        empty = block('s1', '\n', caret=0, role='section')   # Chromium: a <br> in Quill's empty <p>
        self.assertEqual(self.value(region(hint, empty)), ('', 0, None, 'Message Alice'))
        # After Return: the caret is on a line of its own.
        p1, p2 = block('p1', 'abc'), block('p2', '\n', caret=0)
        self.assertEqual(self.value(region(p1, p2))[:2], ('abc\n', 4))
        # An empty block between two is a line, with the caret on it.
        p1, p2, p3 = block('p1', 'ab'), block('p2', '', caret=0), block('p3', 'cd')
        root = region(p1, p2, p3)
        self.assertEqual(self.value(root)[:2], ('ab\n\ncd', 3))
        a11y.handle({'id': 1, 'op': 'set_selection', 'ref': 'root', 'start': 3, 'end': 3}, FakeAdapter(root))
        self.assertEqual(p2.calls, [('set_selection', 0, 0)])


class RecordTests(unittest.TestCase):
    def test_record_password_never_carries_text(self):
        r = a11y.record(password())
        self.assertIsNone(r['value'])
        self.assertIsNone(r['caret'])
        self.assertIsNone(r['selection'])
        self.assertEqual(r['length'], 8)

    def test_text_element_record(self):
        r = a11y.record(Fake(role_name='entry', text='héllo', caret=2, selection=(0, 2),
                             states={'focused', 'editable'}))
        self.assertEqual((r['value'], r['length'], r['caret'], r['selection']), ('héllo', 5, 2, [0, 2]))
        self.assertEqual(r['extents'], [1, 2, 30, 40])
        self.assertEqual(r['states'], ['editable', 'focused'])

    def test_toggle_and_numeric_values(self):
        self.assertEqual(a11y.record(Fake(role_name='check box', states={'checked'}))['value'], 1)
        self.assertEqual(a11y.record(Fake(role_name='check box'))['value'], 0)
        self.assertEqual(a11y.record(Fake(role_name='slider', value=0.5))['value'], 0.5)


    def test_only_text_roles_fetch_their_text(self):
        class Page(Fake):
            def text(self):
                raise AssertionError('a web page must not send its whole text in a record')
        r = a11y.record(Page(role_name='document web'))
        self.assertEqual((r['value'], r['length'], r['caret']), (None, None, None))
        self.assertEqual(a11y.record(Fake(role_name='label', text='Email'))['value'], 'Email')


class HandleTests(unittest.TestCase):
    def test_text_request_on_password_returns_nothing(self):
        pw = password()
        out = a11y.handle({"id": 1, "op": "text", "ref": pw.ref, "start": 0, "end": 3}, FakeAdapter(pw))
        self.assertEqual(out, {"id": 1, "text": None})

    def test_gone_ref(self):
        dead = Fake('d', alive=False)
        ad = FakeAdapter(dead)
        for req in ({"op": "element", "ref": "d"}, {"op": "children", "ref": "d"},
                    {"op": "text", "ref": "d", "start": 0, "end": 1}, {"op": "press", "ref": "d"},
                    {"op": "element", "ref": "never-existed"}):
            self.assertEqual(a11y.handle(dict(req, id=2), ad), {"id": 2, "gone": True}, req)

    def test_unknown_op_is_an_error_with_id(self):
        out = a11y.handle({"id": 3, "op": "frobnicate"}, FakeAdapter())
        self.assertEqual(out['id'], 3)
        self.assertIn('error', out)

    def test_malformed_requests_are_errors(self):
        ad = FakeAdapter(Fake())
        self.assertIn('error', a11y.handle({"id": 4}, ad))
        self.assertIn('error', a11y.handle({"id": 5, "op": "element"}, ad))
        self.assertIn('error', a11y.handle({"id": 6, "op": "text", "ref": "r1", "start": "x", "end": 1}, ad))
        out = a11y.handle("nonsense", ad)
        self.assertIn('error', out)

    def test_element_and_children(self):
        kid = Fake('k', role_name='label', name='hi')
        parent = Fake('p', children=[kid])
        ad = FakeAdapter(parent, kid)
        self.assertEqual(a11y.handle({"id": 1, "op": "element", "ref": "p"}, ad)['element']['child_count'], 1)
        out = a11y.handle({"id": 2, "op": "children", "ref": "p"}, ad)
        self.assertEqual(out, {"id": 2, "children": ['k']})   # refs only; records are asked for

    def test_window_passes_none_through(self):
        ad = FakeAdapter(windows={7: Fake('w')})
        self.assertEqual(a11y.handle({"id": 1, "op": "window", "xid": 9}, ad), {"id": 1, "ref": None})
        out = a11y.handle({"id": 2, "op": "window", "xid": 7}, ad)
        self.assertEqual((out['ref'], out['element']['ref']), ('w', 'w'))

    def test_hit_and_focus_carry_ancestors(self):
        win = Fake('w', role_name='frame')
        mid = Fake('m', parent=win)
        leaf = Fake('l', parent=mid)
        ad = FakeAdapter(win, mid, leaf, hit=leaf, focused=leaf)
        for req in ({"op": "hit", "xid": 1, "x": 3, "y": 4}, {"op": "focus"}):
            out = a11y.handle(dict(req, id=1), ad)
            self.assertEqual(out['element']['ref'], 'l')
            self.assertEqual([a['ref'] for a in out['ancestors']], ['m', 'w'])
        empty = FakeAdapter()
        self.assertEqual(a11y.handle({"id": 1, "op": "hit", "xid": 1, "x": 0, "y": 0}, empty),
                         {"id": 1, "element": None, "ancestors": []})

    def test_ancestors_are_brief(self):
        class Untouchable(Fake):
            def text(self):
                raise AssertionError('an ancestor must not send its text')
        area = Untouchable('a', role_name='entry', name='Message')
        leaf = Fake('l', role_name='label', text='hi', parent=area)
        out = a11y.handle({"id": 1, "op": "hit", "xid": 1, "x": 0, "y": 0}, FakeAdapter(area, leaf, hit=leaf))
        self.assertEqual(out['element']['value'], 'hi')
        self.assertEqual(out['ancestors'], [{'ref': 'a', 'role': 'AXTextField', 'subrole': None,
                                             'label': 'Message', 'extents': [1, 2, 30, 40]}])

    def test_an_adapter_may_fetch_the_ancestry_itself(self):
        win = Fake('w', role_name='frame')
        leaf = Fake('l', parent=Fake('m', parent=win))

        class Batching(FakeAdapter):
            def ancestry(self, acc):
                self.asked = acc.ref
                return [win]
        ad = Batching(focused=leaf)
        out = a11y.handle({"id": 1, "op": "focus"}, ad)
        self.assertEqual((ad.asked, [a['ref'] for a in out['ancestors']]), ('l', ['w']))

    def test_set_value_reports_whether_it_typed(self):
        class Typist(Fake):
            def set_value(self, text):
                return True, True
        out = a11y.handle({"id": 3, "op": "set_value", "ref": "t", "text": "x"}, FakeAdapter(Typist('t', 'entry')))
        self.assertEqual(out, {"id": 3, "ok": True, "typed": True})

    def test_text_ranges_and_lines_in_code_points(self):
        t = Fake('t', role_name='text', states={'multi line'}, text='a😀b\ncd\nef')
        ad = FakeAdapter(t)
        self.assertEqual(a11y.handle({"id": 1, "op": "text", "ref": "t", "start": 1, "end": 3}, ad)['text'], '😀b')
        self.assertEqual(a11y.handle({"id": 1, "op": "text", "ref": "t", "start": 4, "end": 99}, ad)['text'], 'cd\nef')
        self.assertEqual(a11y.handle({"id": 1, "op": "range_extents", "ref": "t", "start": 1, "end": 2}, ad)['extents'],
                         [1, 2, 5, 6])
        self.assertEqual(a11y.handle({"id": 1, "op": "offset_at", "ref": "t", "x": 3, "y": 4}, ad)['offset'], 7)
        line = a11y.handle({"id": 1, "op": "line", "ref": "t", "offset": 5}, ad)
        self.assertEqual((line["start"], line["end"]), (4, 7))
        self.assertEqual(a11y.handle({"id": 1, "op": "line", "ref": "t", "offset": 1}, ad)['start'], 0)
        pw = password()
        self.assertEqual(a11y.handle({"id": 1, "op": "line", "ref": "pw", "offset": 0}, FakeAdapter(pw)),
                         {"id": 1, "start": None, "end": None})

    def test_actions_answer_success_or_failure(self):
        t = Fake('t', role_name='entry', text='x')
        ad = FakeAdapter(t)
        self.assertEqual(a11y.handle({"id": 1, "op": "set_value", "ref": "t", "text": "new"}, ad),
                         {"id": 1, "ok": True, "typed": False})
        self.assertEqual(a11y.handle({"id": 1, "op": "set_selection", "ref": "t", "start": 0, "end": 1}, ad)['ok'], True)
        self.assertEqual(a11y.handle({"id": 1, "op": "press", "ref": "t"}, ad)['ok'], True)
        self.assertEqual(a11y.handle({"id": 1, "op": "focus_element", "ref": "t"}, ad)['ok'], False)
        self.assertEqual(t.calls, [('set_value', 'new'), ('set_selection', 0, 1), ('press',), ('grab_focus',)])

    def test_a_question_the_app_answers_too_late_is_late(self):
        # Late, never an error: the viewer backs off a late node, and drops a gone one.
        class Slow(Fake):
            def children(self):
                raise a11y.Timeout()
        self.assertEqual(a11y.handle({"id": 9, "op": "children", "ref": "s"}, FakeAdapter(Slow('s'))),
                         {"id": 9, "late": True})

    def test_an_object_that_dies_mid_question_is_gone(self):
        class Dying(Fake):
            def children(self):
                raise a11y.Gone('d')   # its own call said so
        d = Dying('d')
        self.assertEqual(a11y.handle({"id": 8, "op": "children", "ref": "d"}, FakeAdapter(d)), {"id": 8, "gone": True})

    def test_another_object_gone_mid_question_is_read_again_then_late_never_gone(self):
        # L1: gone is only ever the asked ref's own. A part gone mid-read is read again, once.
        class Losing(Fake):
            def __init__(self, *a, fail=2, **kw):
                super().__init__(*a, **kw)
                self.fail = fail

            def children(self):
                if self.fail:
                    self.fail -= 1
                    raise a11y.Gone('part')
                return []
        graves = a11y.Graves()
        self.assertEqual(a11y.handle({"id": 8, "op": "children", "ref": "r"}, FakeAdapter(Losing('r')), graves=graves),
                         {"id": 8, "late": True})
        self.assertNotIn('r', graves)
        self.assertEqual(a11y.handle({"id": 9, "op": "children", "ref": "r"}, FakeAdapter(Losing('r', fail=1)),
                                     graves=graves), {"id": 9, "children": []})
        # Unattributed, its own object is asked: there, so not gone.
        class Unsaid(Fake):
            def children(self):
                raise a11y.Gone()
        self.assertEqual(a11y.handle({"id": 10, "op": "children", "ref": "u"}, FakeAdapter(Unsaid('u')),
                                     graves=graves), {"id": 10, "late": True})
        self.assertEqual(a11y.handle({"id": 11, "op": "children", "ref": "u"},
                                     FakeAdapter(Unsaid('u', alive=False)), graves=graves), {"id": 11, "gone": True})


def shown(ref, role_name='panel', children=(), **kw):
    """A showing Fake whose children know it as their parent."""
    node = Fake(ref, role_name, states=set(kw.pop('states', ())) | {'showing'}, children=children, **kw)
    for kid in children:
        kid.parent = node
    return node


class SubtreeTests(unittest.TestCase):
    def ask(self, adapter, **request):
        return a11y.handle(dict(request, id=1), adapter)

    def test_subtree_breadth_first_showing_only(self):
        hidden_kid = shown('hk')
        hidden = Fake('h', 'panel', states={'enabled'}, children=[hidden_kid])
        grandkid = shown('g', 'push button')
        a = shown('a', children=[grandkid])
        b = shown('b', 'label', text='Hi')
        root = shown('w', 'frame', children=[a, hidden, b])
        out = self.ask(FakeAdapter(root, a, b, hidden, hidden_kid, grandkid), op='subtree', ref='w', limit=50)
        self.assertEqual([r['ref'] for r in out['records']], ['w', 'a', 'b', 'g'])
        self.assertFalse(out['truncated'])
        by_ref = {r['ref']: r for r in out['records']}
        self.assertEqual(by_ref['w']['children'], ['a', 'h', 'b'])   # every child, showing or not
        self.assertEqual((by_ref['w']['parent'], by_ref['a']['parent'], by_ref['g']['parent']),
                         (None, 'w', 'a'))
        self.assertEqual((by_ref['b']['value'], by_ref['b']['role']), ('Hi', 'AXStaticText'))
        self.assertIn('showing', by_ref['g']['states'])

    def test_subtree_of_a_hidden_node_is_empty(self):
        root = Fake('w', 'frame', children=[shown('a')])
        self.assertEqual(self.ask(FakeAdapter(root), op='subtree', ref='w', limit=5),
                         {'id': 1, 'records': [], 'truncated': False})

    def test_subtree_truncates_at_limit(self):
        kids = [shown('k%d' % i) for i in range(9)]
        root = shown('w', 'frame', children=kids)
        out = self.ask(FakeAdapter(root, *kids), op='subtree', ref='w', limit=3)
        self.assertEqual([r['ref'] for r in out['records']], ['w', 'k0', 'k1'])
        self.assertTrue(out['truncated'])
        exact = self.ask(FakeAdapter(root, *kids), op='subtree', ref='w', limit=10)
        self.assertEqual((len(exact['records']), exact['truncated']), (10, False))

    def test_subtree_password_record_has_no_text(self):
        pw = password()
        pw.states.add('showing')
        root = shown('w', 'frame', children=[pw])
        out = self.ask(FakeAdapter(root, pw), op='subtree', ref='w', limit=5)
        record = out['records'][1]
        self.assertEqual((record['ref'], record['value'], record['caret'], record['selection']),
                         ('pw', None, None, None))
        self.assertNotIn('hunter22', str(out))

    def test_subtree_of_a_gone_ref_and_bad_limits(self):
        ad = FakeAdapter(Fake('d', alive=False), shown('w'))
        self.assertEqual(self.ask(ad, op='subtree', ref='d', limit=5), {'id': 1, 'gone': True})
        self.assertEqual(self.ask(ad, op='subtree', ref='nope', limit=5), {'id': 1, 'gone': True})
        for limit in (0, -1, 'x', True, None):
            self.assertIn('error', self.ask(ad, op='subtree', ref='w', limit=limit), limit)

    def test_subtree_that_times_out_is_late(self):
        # G2: a timeout answers late, a subtree's too: the viewer keeps what it holds, and the next
        # children event or reader question asks again.
        class Slow(Fake):
            def children(self):
                raise a11y.Timeout()
        root = Slow('s', states={'showing'})
        self.assertEqual(self.ask(FakeAdapter(root), op='subtree', ref='s', limit=5),
                         {'id': 1, 'late': True})


class Counting(FakeAdapter):
    """Counts each ref it is asked to resolve: every question about a node starts there."""
    def __init__(self, *objs):
        super().__init__(*objs)
        self.resolved = []

    def resolve(self, ref):
        self.resolved.append(ref)
        return super().resolve(ref)


class ExtentsTests(unittest.TestCase):
    def test_extents_tell_gone_from_late(self):
        class Slow(Fake):
            def extents(self):
                raise a11y.Timeout()

        class Dying(Fake):
            def extents(self):
                raise a11y.Gone()
        ad = FakeAdapter(Fake('a'), Fake('d', alive=False), Slow('s'), Dying('x'))
        out = a11y.handle({'id': 1, 'op': 'extents', 'refs': ['a', 'd', 's', 'never', 'x']}, ad)
        self.assertEqual(out, {'id': 1, 'extents': {'a': [1, 2, 30, 40]}, 'gone': ['d', 'never', 'x'],
                               'late': ['s']})


class GraveTests(unittest.TestCase):
    """K1: a node that has left the app is never asked about again (until the viewer dials again)."""

    def test_a_ref_that_came_back_gone_is_never_asked_again(self):
        ad, graves = Counting(Fake('a'), Fake('d', alive=False)), a11y.Graves()
        for op in ('element', 'children', 'text', 'press'):
            request = {'id': 2, 'op': op, 'ref': 'd', 'start': 0, 'end': 1}
            self.assertEqual(a11y.handle(request, ad, graves=graves), {'id': 2, 'gone': True}, op)
        self.assertEqual(ad.resolved, ['d'])
        out = a11y.handle({'id': 3, 'op': 'extents', 'refs': ['a', 'd']}, ad, graves=graves)
        self.assertEqual((out['extents'], out['gone']), ({'a': [1, 2, 30, 40]}, ['d']))
        self.assertEqual(ad.resolved, ['d', 'a'])

    def test_a_hundred_gone_cost_a_hundred_questions_in_all_not_a_hundred_a_refresh(self):
        gone = ['g%d' % i for i in range(100)]
        ad, graves = Counting(Fake('a')), a11y.Graves()
        for _ in range(10):   # ten frame refreshes after a chat switch
            out = a11y.handle({'id': 4, 'op': 'extents', 'refs': ['a'] + gone}, ad, graves=graves)
            self.assertEqual(out['gone'], gone)
        self.assertEqual(len([r for r in ad.resolved if r != 'a']), 100)

    def test_graves_are_bounded_and_cleared(self):
        graves = a11y.Graves(limit=3)
        for ref in 'abcde':
            graves.add(ref)
        self.assertEqual([ref in graves for ref in 'abcde'], [False, False, True, True, True])
        graves.discard('d')
        self.assertNotIn('d', graves)
        graves.clear()
        self.assertNotIn('e', graves)

    def test_extents_needs_a_list_of_refs(self):
        for refs in (None, 'a', [1], ['a', None]):
            self.assertIn('error', a11y.handle({'id': 1, 'op': 'extents', 'refs': refs}, FakeAdapter()), refs)


class CoalescerTests(unittest.TestCase):
    def test_coalescer_keeps_latest_per_kind(self):
        c = a11y.Coalescer()
        self.assertEqual(c.offer('caret', {'ref': 'a', 'offset': 1}, 0.000), [])
        self.assertEqual(c.offer('focus', {'ref': 'a'}, 0.005), [])
        self.assertEqual(c.offer('caret', {'ref': 'a', 'offset': 2}, 0.010), [])
        self.assertEqual(c.offer('caret', {'ref': 'a', 'offset': 3}, 0.020), [])
        self.assertEqual(c.flush(0.031), [{'event': 'caret', 'ref': 'a', 'offset': 3}])
        self.assertEqual(c.flush(0.040), [{'event': 'focus', 'ref': 'a'}])
        self.assertEqual(c.flush(1.0), [])

    def test_offer_after_the_interval_releases_the_held_event(self):
        c = a11y.Coalescer()
        c.offer('value', {'n': 1}, 0.0)
        self.assertEqual(c.offer('value', {'n': 2}, 0.031), [{'event': 'value', 'n': 2}])

    def test_pending_says_whether_anything_is_held(self):
        c = a11y.Coalescer()
        self.assertFalse(c.pending)
        c.offer('caret', {'o': 1}, 0.0)
        self.assertTrue(c.pending)
        c.flush(0.031)
        self.assertFalse(c.pending)

    def test_flush_everything_without_a_time(self):
        c = a11y.Coalescer()
        c.offer('caret', {'o': 1}, 0.0)
        self.assertEqual(c.flush(), [{'event': 'caret', 'o': 1}])


    def test_children_changed_coalesced(self):
        c = a11y.Coalescer()
        sent = []
        for i in range(100):
            sent += c.offer('children', {'ref': 'p'}, i * 0.0003)
        sent += c.flush(0.031)
        self.assertEqual(sent, [{'event': 'children', 'ref': 'p'}])

    def test_coalescer_keeps_each_element_apart(self):
        c = a11y.Coalescer()
        c.offer('name', {'ref': 'a', 'label': 'A1'}, 0.0)
        c.offer('name', {'ref': 'b', 'label': 'B'}, 0.0)
        c.offer('name', {'ref': 'a', 'label': 'A2'}, 0.01)
        self.assertEqual(c.flush(0.031), [{'event': 'name', 'ref': 'a', 'label': 'A2'},
                                          {'event': 'name', 'ref': 'b', 'label': 'B'}])

    def test_coalescer_keeps_each_state_of_an_element_apart(self):
        # showing and enabled changing together must both reach the viewer
        c = a11y.Coalescer()
        c.offer('state', {'ref': 'a', 'state': 'showing', 'on': True}, 0.0)
        c.offer('state', {'ref': 'a', 'state': 'enabled', 'on': False}, 0.0)
        c.offer('state', {'ref': 'a', 'state': 'showing', 'on': False}, 0.01)
        self.assertEqual(c.flush(0.031), [{'event': 'state', 'ref': 'a', 'state': 'showing', 'on': False},
                                          {'event': 'state', 'ref': 'a', 'state': 'enabled', 'on': False}])


class FakeStore:
    def __init__(self):
        self.loaded, self.remembered, self.saved, self.dirty = 0, [], [], False

    def load(self):
        self.loaded += 1

    def remember(self, key, records, primed=False):
        self.remembered.append((key, [r['ref'] for r in records], primed))
        self.dirty = True
        return True

    def save(self, force=False):
        self.saved.append(force)
        self.dirty = False
        return True


class PrimeTests(unittest.TestCase):
    """--prime: at install, a throwaway run of the app waits for its first window to settle and
    saves the layout of every showing window as primed."""

    def setUp(self):
        import tempfile
        self.dir = tempfile.mkdtemp()
        self.marker = Path(self.dir) / 'primed'
        self.now = 0.0
        self.store = FakeStore()
        button = shown('b', 'push button', name='Sign In')
        self.win = shown('w', 'frame', children=[button])
        shown('app', 'application', children=[self.win])
        adapter = FakeAdapter(self.win, button)
        adapter.showing_windows = lambda: [self.win]
        self.primer = a11y.Primer(adapter, self.store, str(self.marker), clock=lambda: self.now)

    def tearDown(self):
        import shutil
        shutil.rmtree(self.dir)

    def at(self, t):
        self.now = t
        return self.primer.tick()

    def test_prime_mode_waits_for_three_quiet_seconds(self):
        self.now = 2.0
        self.primer.on_event(None)   # a children event
        self.assertIsNone(self.at(3.0))
        self.assertIsNone(self.at(4.9))
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.store.remembered, [])
        self.assertTrue(self.at(5.0))
        self.assertEqual(self.store.remembered, [('frame#0', ['w', 'b'], True)])
        self.assertEqual(self.store.saved, [True])
        self.assertTrue(self.marker.exists())

    def test_prime_mode_waits_for_a_showing_window(self):
        self.primer.adapter.showing_windows = lambda: []
        self.assertIsNone(self.at(10.0))
        self.primer.adapter.showing_windows = lambda: [self.win]
        self.assertTrue(self.at(11.0))
        self.assertTrue(self.marker.exists())

    def test_prime_mode_gives_up_at_sixty_seconds(self):
        self.primer.adapter.showing_windows = lambda: []   # the app never shows a window
        for t in range(1, 60):
            self.assertIsNone(self.at(float(t)))
        self.assertIs(self.at(60.0), False)
        self.assertEqual(self.store.remembered, [])
        self.assertFalse(self.marker.exists())

    def test_prime_mode_snapshots_at_bound_when_never_quiet(self):
        # Signal's link QR code refreshes for ever: still its first-run screen, which is the point.
        for t in range(1, 60):
            self.now = float(t)
            self.primer.on_event(None)
            self.assertIsNone(self.primer.tick())
        self.assertEqual(self.store.remembered, [])
        self.now = 60.0
        self.primer.on_event(None)
        self.assertTrue(self.primer.tick())
        self.assertEqual(self.store.remembered, [('frame#0', ['w', 'b'], True)])
        self.assertTrue(self.marker.exists())

    def test_prime_mode_fails_when_the_structure_cannot_be_saved(self):
        self.store.save = lambda force=False: False   # stays dirty: no volume
        self.assertIs(self.at(3.0), False)
        self.assertFalse(self.marker.exists())


class OffsetTests(unittest.TestCase):
    def test_offsets_round_trip_non_bmp(self):
        t = 'a😀b'
        self.assertEqual(a11y.codepoints_to_utf16(t, 2), 3)
        self.assertEqual(a11y.utf16_to_codepoints(t, 3), 2)
        self.assertEqual(a11y.codepoints_to_utf16(t, 3), 4)
        self.assertEqual(a11y.utf16_to_codepoints(t, 4), 3)
        self.assertEqual(a11y.utf16_to_codepoints(t, 0), 0)


if __name__ == '__main__':
    unittest.main()
