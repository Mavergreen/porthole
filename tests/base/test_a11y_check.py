# platform: host-agnostic -- the accessibility check's pure module; also runs in the app's container
"""porthole_a11y_check: findings over string-free snapshots, the string-freedom refusal, the report."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest

_BASE = Path(__file__).resolve().parents[2] / 'base'
_spec = importlib.util.spec_from_file_location('porthole_a11y_check', _BASE / 'porthole_a11y_check.py')
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)

VOCAB = json.loads((_BASE / 'porthole_a11y_vocabulary.json').read_text())
KNOWN = json.loads((_BASE / 'porthole_a11y_known.json').read_text())
NO_KNOWN = {'pass_over_roles': [], 'inside_outside': []}
FIXTURES = Path(__file__).resolve().parents[1] / 'fixtures' / 'a11y'
E = '\ufffc'
EMOJI = '\U0001F600'


def _service():
    spec = importlib.util.spec_from_file_location('porthole_a11y', _BASE / 'porthole_a11y.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def ref(n):
    return ':1.7/org/a11y/atspi/accessible/%d' % n


def node(path, role, n=None, **kw):
    """A snapshot node; n makes its ref, children come as kw."""
    d = {'ref': ref(n) if n is not None else None, 'path': path, 'role': role, 'subrole': None,
         'named': True, 'states': [], 'actions': [], 'frame': None, 'attrs': [], 'text': None,
         'children': []}
    d.update(kw)
    return d


def tree(*kids, role='frame'):
    return node('', role, 1, children=list(kids))


def names(findings):
    return [f['check'] for f in findings]


class Findings(unittest.TestCase):
    def test_a_clean_snapshot_has_no_findings(self):
        linux = tree(node('0', 'push button', 2, actions=['press']))
        outside = tree(node('0', 'AXButton', 2, actions=['AXPress']), role='AXWindow')
        self.assertEqual(check.run_checks(linux, outside, None, NO_KNOWN), [])

    def test_a_pressable_linux_node_whose_mac_element_lacks_AXPress_is_no_press(self):
        linux = tree(node('0', 'push button', 2, actions=['press']))
        outside = tree(node('0', 'AXButton', 2, actions=[]), role='AXWindow')
        found = check.run_checks(linux, outside, None, NO_KNOWN)
        self.assertEqual(names(found), ['no-press'])
        self.assertEqual(found[0]['path'], '0')

    def test_with_no_outside_no_press_looks_inside_instead(self):
        linux = tree(node('0', 'push button', 2, actions=['press']))
        inside = tree(node('0', 'AXButton', 2, actions=[]), role='AXWindow')
        self.assertEqual(names(check.run_checks(linux, None, inside, NO_KNOWN)), ['no-press'])

    def test_with_no_outside_the_outside_only_checks_are_skipped(self):
        linux = tree(node('0', 'push button', 2, actions=['press']))
        inside = tree(node('0', 'AXButton', 2, actions=['AXPress'], attrs=['AXHelp']),
                      node('1', 'AXButton', 9), role='AXWindow')
        self.assertEqual(check.run_checks(linux, None, inside, NO_KNOWN), [])

    def test_with_neither_mac_view_only_the_linux_checks_run(self):
        linux = tree(node('0', 'push button', 2, actions=['press'], named=False))
        self.assertEqual(names(check.run_checks(linux, None, None, NO_KNOWN)), ['unnamed-control'])

    def test_an_unnamed_control_is_found_on_either_side(self):
        linux = tree(node('0', 'check box', 2, named=False), node('1', 'label', 3, named=False))
        outside = tree(node('0', 'AXCheckBox', 2, named=False), node('1', 'AXStaticText', 3,
                                                                       named=False), role='AXWindow')
        found = check.run_checks(linux, outside, None, NO_KNOWN)
        self.assertEqual(names(found), ['unnamed-control'] * 2)
        self.assertEqual({f['detail']['side'] for f in found}, {'linux', 'mac'})

    def test_a_list_with_linux_rows_and_no_mac_rows_is_empty_table(self):
        linux = tree(node('0', 'list', 2, children=[node('0/0', 'list item', 3),
                                                     node('0/1', 'list item', 4)]))
        outside = tree(node('0', 'AXList', 2), role='AXWindow')
        found = [f for f in check.run_checks(linux, outside, None, NO_KNOWN)
                 if f['check'] == 'empty-table']
        self.assertEqual(found, [{'check': 'empty-table', 'path': '0',
                                  'detail': {'linux_rows': 2, 'mac_rows': 0}}])

    def test_a_list_whose_rows_arrive_is_not_empty(self):
        linux = tree(node('0', 'list', 2, children=[node('0/0', 'list item', 3)]))
        outside = tree(node('0', 'AXList', 2, children=[node('0/0', 'AXRow', 3)]), role='AXWindow')
        self.assertNotIn('empty-table', names(check.run_checks(linux, outside, None, NO_KNOWN)))

    def test_only_controls_may_be_dimmed(self):
        outside = tree(node('0', 'AXGroup', 2, states=['focusable']),
                       node('1', 'AXButton', 3, states=['focusable']),
                       node('2', 'AXGroup', 4, states=['enabled']),
                       node('3', 'AXGroup', 5), role='AXWindow')
        found = check.run_checks(tree(), outside, None, NO_KNOWN)
        self.assertEqual([(f['check'], f['path'], f['detail']['side']) for f in found
                          if f['check'] == 'dimmed-container'], [('dimmed-container', '0', 'mac')])

    def test_dimmed_container_is_what_voiceover_sees_not_the_apps_raw_state(self):
        # Chromium gives a read-only grid neither enabled nor sensitive; the viewer doesn't dim it.
        linux = tree(node('0', 'table', 2, states=['focusable', 'showing']))
        outside = tree(node('0', 'AXTable', 2, states=['enabled', 'focusable']), role='AXWindow')
        self.assertNotIn('dimmed-container', names(check.run_checks(linux, outside, None, NO_KNOWN)))
        self.assertNotIn('dimmed-container', names(check.run_checks(linux, None, None, NO_KNOWN)))

    def test_unmatched_linux_skips_what_carries_nothing(self):
        # What the viewer folds on purpose (isPointless), its children shown in its place.
        linux = tree(
            node('0', 'section', 2, named=False, states=['enabled'], actions=['showcontextmenu']),
            node('1', 'table', 3, children=[node('1/0', 'table row', 4, named=False, children=[
                node('1/0/0', 'table row', 5)])]),
            node('2', 'entry', 6, states=['editable', 'focusable'], children=[
                node('2/0', 'section', 7, named=False, states=['editable'], children=[
                    node('2/0/0', 'static', 8, states=['editable'],
                         text={'length': 3, 'selection': None, 'lines': 1})])]))
        outside = tree(node('0', 'AXTable', 3, children=[node('0/0', 'AXRow', 5)]),
                       node('1', 'AXTextArea', 6), role='AXWindow')
        self.assertEqual([f for f in check.run_checks(linux, outside, None, NO_KNOWN)
                          if f['check'] == 'unmatched-linux'], [])

    def test_unmatched_linux_reports_what_carries_something(self):
        linux = tree(node('0', 'section', 2),                                    # named
                     node('1', 'section', 3, named=False, states=['focusable']),
                     node('2', 'section', 4, named=False, actions=['click']),
                     node('3', 'landmark', 5, named=False),
                     node('4', 'static', 6, named=False,
                          text={'length': 3, 'selection': None, 'lines': 1}),
                     node('5', 'push button', 7, named=False),
                     node('6', 'table row', 8, named=False))                    # a row of cells
        outside = tree(role='AXWindow')
        found = [f['path'] for f in check.run_checks(linux, outside, None, NO_KNOWN)
                 if f['check'] == 'unmatched-linux']
        self.assertEqual(found, ['0', '1', '2', '3', '4', '5', '6'])

    def test_the_non_group_roles_are_the_services(self):
        service = _service()
        self.assertEqual(check.LINUX_NON_GROUPS,
                         frozenset(r for r, m in service.ROLE_MAP.items() if m != 'AXGroup'))

    def test_an_editable_whose_length_differs_from_its_parts_total(self):
        def field(length):
            return node('0', 'text', 2, states=['editable', 'enabled'],
                        text={'length': length, 'selection': None, 'lines': 2},
                        children=[node('0/0', 'label', 3, text={'length': 4, 'selection': None, 'lines': 1}),
                                  node('0/1', 'label', 4, text={'length': 6, 'selection': None, 'lines': 1})])
        self.assertEqual(check.run_checks(tree(field(10)), None, None, NO_KNOWN), [])
        found = check.run_checks(tree(field(11)), None, None, NO_KNOWN)
        self.assertEqual(found, [{'check': 'value-length-mismatch', 'path': '0',
                                  'detail': {'side': 'linux', 'length': 11, 'parts': 10}}])

    def test_a_text_field_inside_a_text_field(self):
        linux = tree(node('0', 'entry', 2, children=[node('0/0', 'panel', 3, children=[
            node('0/0/0', 'entry', 4)])]))
        found = check.run_checks(linux, None, None, NO_KNOWN)
        self.assertEqual([(f['check'], f['path']) for f in found], [('nested-text-field', '0/0/0')])

    def test_a_blank_action_name(self):
        linux = tree(node('0', 'push button', 2, actions=['press', '']))
        found = check.run_checks(linux, None, None, NO_KNOWN)
        self.assertEqual([(f['check'], f['path']) for f in found], [('blank-action-name', '0')])

    def test_unmatched_both_ways_skip_known_pass_over_roles(self):
        linux = tree(node('0', 'push button', 2), node('1', 'filler', 3), node('2', 'label', 4))
        outside = tree(node('0', 'AXButton', 2), node('1', 'AXUnknown', 5), node('2', 'AXGroup', 6),
                       role='AXWindow')
        known = {'pass_over_roles': ['filler', 'AXUnknown'], 'inside_outside': []}
        found = check.run_checks(linux, outside, None, known)
        self.assertEqual([(f['check'], f['path'], f['detail']['role']) for f in found],
                         [('unmatched-linux', '2', 'label'), ('unmatched-mac', '2', 'AXGroup')])

    def test_inside_and_outside_differences_skip_known_ones(self):
        inside = tree(node('0', 'AXButton', 2, attrs=['AXHelp', 'AXTitle']),
                      node('1', 'AXSlider', 3, attrs=['AXValue']), role='AXWindow')
        outside = tree(node('0', 'AXButton', 2, attrs=['AXTitle']),
                       node('1', 'AXSlider', 3, attrs=[]), role='AXWindow')
        linux = tree(node('0', 'push button', 2), node('1', 'slider', 3))
        found = check.run_checks(linux, outside, inside, NO_KNOWN)
        self.assertEqual([(f['check'], f['path'], f['detail']) for f in found],
                         [('inside-outside', '0', {'attr': 'AXHelp', 'role': 'AXButton', 'only': 'inside'}),
                          ('inside-outside', '1', {'attr': 'AXValue', 'role': 'AXSlider', 'only': 'inside'})])
        known = {'pass_over_roles': [], 'inside_outside': [
            {'attr': 'AXHelp', 'role': None, 'reason': 'the viewer adds it'},
            {'attr': 'AXValue', 'role': 'AXSlider', 'reason': 'x'}]}
        self.assertEqual(check.run_checks(linux, outside, inside, known), [])
        wrong_role = {'pass_over_roles': [], 'inside_outside': [
            {'attr': 'AXValue', 'role': 'AXButton', 'reason': 'x'}]}
        self.assertEqual(len(check.run_checks(linux, outside, inside, wrong_role)), 2)

    def test_the_committed_known_file_has_the_promised_shape(self):
        self.assertEqual(set(KNOWN), {'pass_over_roles', 'inside_outside'})
        allowed = set(VOCAB['atspi_roles']) | set(VOCAB['ax_roles'])
        self.assertLessEqual(set(KNOWN['pass_over_roles']), allowed)


class Vocabulary(unittest.TestCase):
    def test_it_covers_what_the_service_maps(self):
        spec = importlib.util.spec_from_file_location('porthole_a11y', _BASE / 'porthole_a11y.py')
        svc = importlib.util.module_from_spec(spec)
        sys.path.insert(0, str(_BASE))
        try:
            spec.loader.exec_module(svc)
        finally:
            sys.path.remove(str(_BASE))
        self.assertLessEqual(set(svc.ROLE_MAP), set(VOCAB['atspi_roles']))
        self.assertLessEqual(set(svc.ROLE_MAP.values()), set(VOCAB['ax_roles']))
        self.assertLessEqual(set(svc.SUBROLE_MAP.values()), set(VOCAB['ax_subroles']))
        self.assertLessEqual(set(svc.STATE_NAMES), set(VOCAB['atspi_states']))
        self.assertLessEqual(set(svc.PRESS_ACTIONS + svc.GENERIC_ACTIONS), set(VOCAB['atspi_actions']))
        self.assertLessEqual(set(svc.TEXT_ROLES | svc.VALUE_ROLES | svc.EMPTY_CONTAINER_ROLES
                                 | set(svc.WINDOW_ROLES) | set(svc.POPUP_ROLES)),
                             set(VOCAB['atspi_roles']))

    def test_every_name_is_a_plain_word_or_an_AX_name(self):
        for key, words in VOCAB.items():
            for w in words:
                self.assertRegex(w, r'^(AX[A-Za-z]+|[a-z0-9][a-z0-9 -]*)$', key)


class StringFreedom(unittest.TestCase):
    def refused(self, bad, path):
        with self.assertRaises(ValueError) as cm:
            check.assert_string_free(bad)
        self.assertEqual(cm.exception.args[0], path)

    def test_a_clean_node_passes(self):
        check.assert_string_free(tree(node('0', 'AXButton', 2, subrole='AXCloseButton',
                                           states=['enabled'], actions=['AXPress'], attrs=['AXRole'],
                                           frame=[1, 2, 30.5, 4],
                                           text={'length': 3, 'selection': [0, 1], 'lines': None})))

    def test_a_gtk4_ref_passes(self):
        gtk4 = node('0', 'push button', 2)
        gtk4['ref'] = ':1.5/org/gnome/TextEditor/a11y/0a1b2c3d4e5f'
        check.assert_string_free(tree(gtk4))

    def test_a_ref_with_content_like_text_is_refused(self):
        for bad in (':1.5/org/gnome/Text Editor/a11y/1', ':1.5/org/gnome/Alice, Bob', ':1.5/',
                    ':1.5/org/gnome/a-b/1', ':1.5', 'org.gnome.TextEditor/a11y/1', ':1.5/org//1',
                    ':1.5/org/gnome/caf\u00e9/1', ':1.5/org/gnome/1\n'):
            n = node('0', 'push button', 2)
            n['ref'] = bad
            self.refused(tree(n), '0')

    def test_any_string_outside_the_vocabulary_is_refused(self):
        self.refused(tree(node('0', 'push button', 2, label='Alice')), '0')
        self.refused(tree(node('0', 'Alice', 2)), '0')
        self.refused(tree(node('0', 'push button', 2, subrole='Alice')), '0')
        self.refused(tree(node('0', 'push button', 2, states=['Alice'])), '0')
        self.refused(tree(node('0', 'push button', 2, actions=['Alice'])), '0')
        self.refused(tree(node('0', 'push button', 2, attrs=['Alice'])), '0')
        self.refused(tree(node('0', 'push button', 2, ref='Alice')), '0')
        bad = node('0', 'push button', 2)
        bad['path'] = 'Alice'
        self.refused(tree(bad), '0')
        self.refused(tree(node('0', 'push button', 2, text={'length': 1, 'selection': None,
                                                             'lines': None, 'value': 'Alice'})), '0')
        self.refused(tree(node('0', 'push button', 2, frame=['Alice', 0, 0, 0])), '0')
        self.refused(tree(node('0', 'push button', 2, named='Alice')), '0')
        self.refused(node('', 'Alice', 1), '')

    def test_the_refusal_names_a_path_not_the_string(self):
        bad = tree(node('0', 'panel', 2, children=[node('0/0', 'panel', 3),
                                                    node('0/1', 'Alice', 4)]))
        self.refused(bad, '0/1')

    def test_a_blank_action_name_is_string_free(self):
        check.assert_string_free(tree(node('0', 'push button', 2, actions=[''])))

    def test_run_checks_refuses_before_it_reports(self):
        with self.assertRaises(ValueError):
            check.run_checks(tree(node('0', 'Alice', 2)), None, None, NO_KNOWN)


class Report(unittest.TestCase):
    def tokens(self, text):
        phrases = sorted(set(w for v in VOCAB.values() for w in v if ' ' in w), key=len, reverse=True)
        for p in phrases:
            text = text.replace(p, ' ')
        return set(re.split(r'[\s=:,;()\[\]]+', text)) - {''}

    def test_the_report_holds_no_input_string(self):
        linux = tree(node('0', 'push button', 2, actions=['press', ''], named=False),
                     node('1', 'list', 3, children=[node('1/0', 'list item', 4)]),
                     node('2', 'filler', 5, states=['showing']))
        outside = tree(node('0', 'AXButton', 2, named=False), node('1', 'AXList', 3), role='AXWindow')
        findings = check.run_checks(linux, outside, None, NO_KNOWN)
        self.assertGreaterEqual(len(findings), 4)
        report = check.format_report({'toolkit': 'gtk3', 'mode': 'observe'}, findings,
                                     {'walk': {'steps': 12}, 'cost': {'calls': 40}})
        allowed = (set(w for v in VOCAB.values() for w in v) | set(check.CHECK_NAMES)
                   | set(check.FORMAT_WORDS) | set(check.DETAIL_KEYS)
                   | {'toolkit', 'mode', 'walk', 'steps', 'cost', 'calls'})
        for tok in self.tokens(report):
            self.assertTrue(tok in allowed or re.fullmatch(r'[0-9]+(/[0-9]+)*', tok), tok)
        for f in findings:
            self.assertIn(f['check'], report)

    def test_a_report_with_no_findings_says_so(self):
        self.assertIn('no findings', check.format_report({}, [], {}))

    def test_meta_and_extra_must_be_counts_or_vocabulary(self):
        with self.assertRaises(ValueError):
            check.format_report({'app': 'Alice'}, [], {})
        with self.assertRaises(ValueError):
            check.format_report({}, [], {'walk': {'steps': 'Alice'}})
        with self.assertRaises(ValueError):
            check.format_report({'Alice': 1}, [], {})


class Cli(unittest.TestCase):
    def run_cli(self, stdin, *args):
        return subprocess.run([sys.executable, '-B', str(_BASE / 'porthole_a11y_check.py'), *args],
                              input=stdin, capture_output=True, text=True)

    def snapshot(self, **kw):
        s = {'meta': {'toolkit': 'gtk3'},
             'linux': tree(node('0', 'push button', 2, actions=['press'])),
             'outside': tree(node('0', 'AXButton', 2, actions=['AXPress']), role='AXWindow'),
             'inside': None, 'walk': {'steps': 3}, 'cost': {'calls': 9}}
        s.update(kw)
        return json.dumps(s)

    def test_cli_exit_status(self):
        clean = self.run_cli(self.snapshot())
        self.assertEqual((clean.returncode, 'no findings' in clean.stdout), (0, True))
        dirty = self.run_cli(self.snapshot(outside=tree(node('0', 'AXButton', 2), role='AXWindow')))
        self.assertEqual(dirty.returncode, 1)
        self.assertIn('no-press', dirty.stdout)
        for bad in ('not json', '[]', '{}', json.dumps({'linux': tree(node('0', 'Alice', 2))})):
            r = self.run_cli(bad)
            self.assertEqual(r.returncode, 2, bad)
            self.assertNotIn('Alice', r.stdout + r.stderr)

    def test_protocol_flag_prints_the_protocol_number_alone(self):
        r = self.run_cli('', '--protocol')
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, '%d\n' % check.CHECK_PROTOCOL, ''))
        self.assertIsInstance(check.CHECK_PROTOCOL, int)

    def test_the_protocol_is_the_one_bin_porthole_speaks_and_knows_a_walk_that_lost_the_front(self):
        # 2: each walk step carries new_phrase and slow. 3: a walk may end lost-the-front.
        self.assertEqual(check.CHECK_PROTOCOL, 3)
        porthole = (Path(__file__).resolve().parents[2] / 'bin' / 'porthole').read_text()
        self.assertIn('\nCHECK_PROTOCOL=%d\n' % check.CHECK_PROTOCOL, porthole)

    def test_bad_snapshot_names_the_exception_class_and_message_but_no_input(self):
        r = self.run_cli(json.dumps({'linux': tree(node('0', 'Alice', 2))}))
        self.assertEqual(r.returncode, 2)
        self.assertRegex(r.stderr, r'^bad snapshot( at path [0-9/(window)]*)?: [A-Za-z]+(: .*)?\n$')
        self.assertNotIn('Alice', r.stdout + r.stderr)
        r = self.run_cli('[]')
        self.assertRegex(r.stderr, r'^bad snapshot: ValueError: shape\n$')
        r = self.run_cli('not json')
        self.assertRegex(r.stderr, r'^bad snapshot: (JSONDecodeError|ValueError): ')

    def test_a_tree_too_deep_to_recurse_is_checked_or_a_bad_snapshot_never_findings(self):
        depth = 1200   # past the default recursion limit
        deep = node('0', 'filler', 2)
        n = deep
        for i in range(depth):
            kid = node('0' + '/0' * (i + 1), 'filler')
            n['children'] = [kid]
            n = kid
        # Walking a deep tree takes no recursion: it is checked like any other.
        self.assertEqual(len(list(check._walk(tree(deep)))), depth + 2)
        text = json.dumps(node('0' + '/0' * depth, 'filler'))
        for i in reversed(range(depth)):
            text = json.dumps(node('0' + '/0' * i, 'filler', 2 if i == 0 else None)).replace(
                '"children": []', '"children": [%s]' % text)
        r = self.run_cli('{"linux": %s}' % json.dumps(tree()).replace('"children": []', '"children": [%s]' % text))
        self.assertIn(r.returncode, (0, 1, 2), r.stderr)
        self.assertNotIn('Traceback', r.stderr)
        # Whatever else goes wrong reading one is a bad snapshot (exit 2), its class named, never
        # findings (exit 1) or a traceback.
        r = self.run_cli('[' * 100000 + ']' * 100000)
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertRegex(r.stderr, r'^bad snapshot: [A-Za-z]+(: .*)?\n$')

    def test_the_report_prints_only_findings_made_of_vocabulary(self):
        good = {'check': 'no-press', 'path': '0/1', 'detail': {'role': 'push button', 'window': 0}}
        self.assertIn('no-press 0/1 role=push button window=0', check.format_report({}, [good], {}))
        for bad in [dict(good, check='Alice'), dict(good, path='Alice'), dict(good, detail={'role': 'Alice'}),
                    dict(good, detail={'Alice': 1}), dict(good, extra=1), 'Alice',
                    {k: v for k, v in good.items() if k != 'detail'}]:
            with self.assertRaises(ValueError, msg=bad):
                check.format_report({}, [bad], {})

    def test_cli_json_output(self):
        r = self.run_cli(self.snapshot(outside=tree(node('0', 'AXButton', 2), role='AXWindow')), '--json')
        self.assertEqual(r.returncode, 1)
        out = json.loads(r.stdout)
        self.assertEqual([f['check'] for f in out['findings']], ['no-press'])

    def test_cli_uses_the_committed_known_file(self):
        # AXUnknown/filler pass-over roles come from porthole_a11y_known.json, not from the caller
        s = self.snapshot(linux=tree(node('0', 'filler', 2)),
                          outside=tree(node('0', 'AXUnknown', 6), role='AXWindow'))
        self.assertEqual(self.run_cli(s).returncode, 0)

    def reader(self, *windows, log=None, meta=None):
        return json.dumps({'meta': meta or {'toolkit': 'gtk3'}, 'dump': {'windows': list(windows)},
                           'log': log or {'log': [], 'stats': {'questions': 4}}})

    def window(self, **kw):
        w = {'title_present': True, 'partial': False,
             'linux': tree(node('0', 'push button', 2, actions=['press'])),
             'outside': tree(node('0', 'AXButton', 2, actions=['AXPress']), role='AXWindow'),
             'inside': None}
        w.update(kw)
        return w

    def test_from_reader_checks_each_window_and_numbers_the_findings(self):
        bad = self.window(outside=tree(node('0', 'AXButton', 2), role='AXWindow'))
        r = self.run_cli(self.reader(self.window(), bad), '--from-reader')
        self.assertEqual(r.returncode, 1)
        self.assertIn('no-press 0 role=push button window=1', r.stdout)
        self.assertIn('windows: 2', r.stdout)
        clean = self.run_cli(self.reader(self.window()), '--from-reader')
        self.assertEqual((clean.returncode, 'no findings' in clean.stdout), (0, True))

    def test_from_reader_says_how_many_questions_the_viewers_log_let_go(self):
        r = self.run_cli(self.reader(self.window(), log={'log': [], 'stats': {'refused': 0, 'dropped': 3}}),
                         '--from-reader')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('    dropped: 3\n', r.stdout)

    def test_from_reader_json_and_windows_without_a_linux_side(self):
        r = self.run_cli(self.reader(self.window(), self.window(linux=None, partial=True)),
                         '--from-reader', '--json')
        self.assertEqual(r.returncode, 0)
        out = json.loads(r.stdout)
        self.assertEqual(out['extra']['windows'], 2)
        self.assertEqual(out['extra']['without_linux'], 1)
        self.assertEqual(out['extra']['log']['questions'], 4)

    def test_from_reader_bad_input_and_no_content_leaks(self):
        for bad in ('not json', '{}', json.dumps({'dump': {'windows': 3}}),
                    self.reader(self.window(linux=tree(node('0', 'Alice', 2))))):
            r = self.run_cli(bad, '--from-reader')
            self.assertEqual(r.returncode, 2, bad)
            self.assertNotIn('Alice', r.stdout + r.stderr)
        leak = self.run_cli(self.reader(self.window(), log={'log': [], 'stats': {'Alice': 1}}), '--from-reader')
        self.assertEqual(leak.returncode, 2)
        self.assertNotIn('Alice', leak.stdout + leak.stderr)

    def test_from_reader_with_a_walk_reports_silent_steps_and_cost(self):
        w = walk(step(1, 2, length=0, questions=[question(2)] * 3, cpu_ms=7), step(2, None))
        cost = {'before': {'log': [], 'stats': {'count': 1, 'requests': 1, 'worst_request_ms': 2}}}
        snap = json.loads(self.reader(self.window(), self.window(),
                                      log={'log': [], 'stats': {'count': 9, 'requests': 5,
                                                                'worst_request_ms': 3}}))
        snap.update(walk=w, cost=cost)
        r = self.run_cli(json.dumps(snap), '--from-reader')
        self.assertEqual(r.returncode, 1)
        self.assertIn('no-new-phrase 0 role=AXButton step=1 window=0', r.stdout)
        self.assertEqual(r.stdout.count('no-new-phrase'), 1)   # found in the first window it is in
        self.assertIn('requests_per_step: 2', r.stdout)
        self.assertIn('restored: true', r.stdout)
        out = json.loads(self.run_cli(json.dumps(snap), '--from-reader', '--json').stdout)
        self.assertEqual(out['extra']['walk'], {'steps': 2, 'silent': 1, 'restored': True})
        self.assertEqual(out['extra']['cost']['questions'], 3)
        snap['walk'] = walk(step(1, 2, questions=[question(2, answer='Alice')]))
        leak = self.run_cli(json.dumps(snap), '--from-reader')
        self.assertEqual(leak.returncode, 2)
        self.assertNotIn('Alice', leak.stdout + leak.stderr)

    def test_from_reader_reports_no_echo_in_act_mode(self):
        w = walk(step(1, 2, length=0, kind='keystroke'))
        snap = json.loads(self.reader(self.window(), meta={'mode': 'act'}))
        snap['walk'] = w
        r = self.run_cli(json.dumps(snap), '--from-reader')
        self.assertEqual(r.returncode, 1)
        self.assertIn('no-new-echo 0 role=AXButton step=1 window=0', r.stdout)
        self.assertNotIn('no-new-phrase', r.stdout)
        self.assertIn('mode: act', r.stdout)


    def test_from_reader_a_walk_that_measured_nothing_is_reported_in_text_and_json(self):
        snap = json.loads(self.reader(self.window()))
        snap.update(walk=dict(walk(), ended='voiceover-didnt-start'), cost={'before': {'log': [], 'stats': {}}})
        r = self.run_cli(json.dumps(snap), '--from-reader')
        self.assertEqual(r.returncode, 1)
        self.assertNotIn('no findings', r.stdout)
        self.assertIn('walk-measured-nothing - reason=voiceover-didnt-start', r.stdout)
        out = json.loads(self.run_cli(json.dumps(snap), '--from-reader', '--json').stdout)
        self.assertEqual([f for f in out['findings'] if f['check'] == 'walk-measured-nothing'],
                         [{'check': 'walk-measured-nothing', 'path': '', 'detail': {'reason': 'voiceover-didnt-start'}}])

    def test_from_reader_a_window_that_hadnt_settled_is_said_so(self):
        r = self.run_cli(self.reader(self.window(), meta={'mode': 'act', 'settled': False}), '--from-reader')
        self.assertIn("the window hadn't settled", r.stdout)
        r = self.run_cli(self.reader(self.window(), meta={'mode': 'act', 'settled': True}), '--from-reader')
        self.assertNotIn("hadn't settled", r.stdout)


def question(n, q='AXRole', answer='string', **kw):
    """A question log entry, as the viewer keeps it (PortholeAccessibilityCheck questionLog)."""
    e = {'t': 5, 'ref': ref(n) if n is not None else None, 'q': q, 'param': None, 'answer': answer,
         'length': 8, 'empty': False}
    e.update(kw)
    return e


def step(n, at, length=12, questions=(), cpu_ms=3, kind=None, new_phrase=True, slow=False):
    """One step of the reader's walk: VoiceOver's cursor moved once, onto the element whose ref is `at`.
    With no new phrase (VoiceOver's last phrase what the look before saw), its length is 0."""
    length = length if new_phrase else 0
    d = {'n': n, 'phrase_length': length, 'empty': length == 0, 'new_phrase': new_phrase, 'slow': slow,
         'ref': ref(at) if at is not None else None, 'questions': list(questions), 'cpu_ms': cpu_ms}
    if kind is not None:
        d['kind'] = kind
    return d


def walk(*steps, restored=True):
    return {'steps': list(steps), 'restored': restored}


class Walk(unittest.TestCase):
    def trees(self):
        linux = tree(node('0', 'push button', 2, actions=['press']), node('1', 'filler', 3))
        outside = tree(node('0', 'AXButton', 2, actions=['AXPress']), node('1', 'AXUnknown', 3),
                       role='AXWindow')
        return linux, outside

    def test_an_empty_phrase_at_a_control_is_no_new_phrase(self):
        linux, outside = self.trees()
        found = check.run_checks(linux, outside, None, KNOWN, walk=walk(step(1, 2, length=0), step(2, 2)))
        self.assertEqual([(f['check'], f['path'], f['detail']) for f in found],
                         [('no-new-phrase', '0', {'step': 1, 'role': 'AXButton'})])

    def test_a_spoken_step_and_a_silent_pass_over_role_are_no_finding(self):
        linux, outside = self.trees()
        self.assertEqual(check.run_checks(linux, outside, None, KNOWN,
                                          walk=walk(step(1, 2), step(2, 3, length=0))), [])

    def test_a_silent_step_on_nothing_the_snapshots_hold_is_still_reported(self):
        linux, outside = self.trees()
        found = check.run_checks(linux, outside, None, KNOWN, walk=walk(step(1, None, length=0),
                                                                         step(2, 99, length=0)))
        self.assertEqual([(f['check'], f['path'], f['detail']) for f in found],
                         [('no-new-phrase', '', {'step': 1}), ('no-new-phrase', '', {'step': 2})])

    def test_with_no_walk_there_is_no_silent_step(self):
        linux, outside = self.trees()
        self.assertEqual(check.run_checks(linux, outside, None, KNOWN), [])
        self.assertIn('no-new-phrase', check.CHECK_NAMES)

    def test_a_walk_holding_anything_but_counts_words_and_refs_is_refused(self):
        linux, outside = self.trees()
        bad_steps = [dict(step(1, 2), phrase='Alice'), dict(step(1, 2), ref='Alice'),
                     dict(step(1, 2), phrase_length='Alice'), dict(step(1, 2), empty='Alice'),
                     dict(step(1, 2), phrase_length=-1), dict(step(1, 2), cpu_ms=-1),
                     step(1, 2, questions=[question(2, answer='Alice')]),
                     step(1, 2, questions=[question(2, q='Alice')]),
                     step(1, 2, questions=[question(2, param='Alice')]),
                     step(1, 2, questions=[dict(question(2), value='Alice')]),
                     step(1, 2, questions=[question(2, ref='Alice')]),
                     step(1, 2, questions=[question(2, length='Alice')])]
        for bad in bad_steps:
            with self.assertRaises(ValueError, msg=bad):
                check.run_checks(linux, outside, None, KNOWN, walk=walk(bad))
        with self.assertRaises(ValueError):
            check.run_checks(linux, outside, None, KNOWN, walk=walk(step(1, 2), restored='Alice'))
        with self.assertRaises(ValueError):
            check.run_checks(linux, outside, None, KNOWN, walk={'steps': 'Alice', 'restored': True})

    def test_every_answer_word_the_viewer_logs_is_allowed(self):
        linux, outside = self.trees()
        questions = [question(2, answer=a) for a in ('nil', 'string', 'attributed', 'array', 'dictionary',
                                                     'bool', 'number', 'range', 'point', 'size', 'rect',
                                                     'value', 'element', 'refused')]
        questions += [question(2, param=p) for p in ('range', 'index', 'point')]
        questions += [question(None, q='other', length=None, empty=True), question(2, q='AXPress')]
        self.assertEqual(check.run_checks(linux, outside, None, KNOWN,
                                          walk=walk(step(1, 2, questions=questions))), [])

    def test_no_new_phrase_at_a_control_is_reported_like_an_empty_one(self):
        # VoiceOver's last phrase unchanged: it said nothing, or exactly the same again; either way
        # nothing new, and the finding says only that.
        linux, outside = self.trees()
        found = check.run_checks(linux, outside, None, KNOWN, walk=walk(step(1, 2, new_phrase=False), step(2, 2)))
        self.assertEqual([(f['check'], f['path'], f['detail']) for f in found],
                         [('no-new-phrase', '0', {'step': 1, 'role': 'AXButton'})])
        w = walk(step(1, 2, new_phrase=False), step(2, 2), step(3, 2, length=0))
        self.assertEqual(check.walk_figures(w)['silent'], 2)
        self.assertNotIn('silent-step', check.CHECK_NAMES)
        self.assertNotIn('no-echo', check.CHECK_NAMES)

    def test_a_step_says_whether_it_spoke_anew_and_was_slow_as_json_booleans(self):
        good = walk(step(1, 2, new_phrase=False, slow=True))
        check.assert_walk_string_free(good)
        for key in ('new_phrase', 'slow'):
            for bad in (0, 1, None, 'yes'):
                w = walk(step(1, 2))
                w['steps'][0][key] = bad
                with self.assertRaises(ValueError):
                    check.assert_walk_string_free(w)
            w = walk(step(1, 2))
            del w['steps'][0][key]
            with self.assertRaises(ValueError):
                check.assert_walk_string_free(w)
        # No new phrase has no length of its own; empty is a length of 0.
        w = walk(step(1, 2, new_phrase=False))
        w['steps'][0].update(phrase_length=7, empty=False)
        with self.assertRaises(ValueError):
            check.assert_walk_string_free(w)
        w = walk(step(1, 2))
        w['steps'][0]['empty'] = True
        with self.assertRaises(ValueError):
            check.assert_walk_string_free(w)

    def test_cost_counts_the_slow_steps(self):
        w = walk(step(1, 2, slow=True), step(2, 2), step(3, 2, slow=True))
        self.assertEqual(check.cost_figures(w, {}, {})['slow_steps'], 2)

    def test_cost_is_per_step_information(self):
        w = walk(step(1, 2, questions=[question(2)] * 4, cpu_ms=10),
                 step(2, 2, questions=[question(2)] * 2, cpu_ms=30))
        before = {'count': 100, 'requests': 10, 'worst_request_ms': 40, 'stalls': 1, 'refused': 0}
        after = {'count': 130, 'requests': 16, 'worst_request_ms': 75, 'stalls': 2, 'refused': 0}
        self.assertEqual(check.cost_figures(w, before, after), {
            'steps': 2, 'questions': 6, 'questions_per_step': 3, 'most_questions_in_a_step': 4,
            'service_questions': 30, 'requests': 6, 'requests_per_step': 3, 'cpu_ms': 40,
            'cpu_ms_per_step': 20, 'most_cpu_ms_in_a_step': 30, 'slowest_request_ms': 75, 'stalls': 1,
            'slow_steps': 0})
        self.assertEqual(check.cost_figures(walk(), before, before)['steps'], 0)

    def test_a_silent_keystroke_is_no_new_echo_not_no_new_phrase(self):
        linux = tree(node('0', 'entry', 2, actions=[]))
        outside = tree(node('0', 'AXTextField', 2, actions=[]), role='AXWindow')
        w = walk(step(1, 2, length=0, kind='keystroke'),
                 step(2, 2, length=1, kind='keystroke'),
                 step(3, 2, length=0, kind='press'))
        found = check.run_checks(linux, outside, None, KNOWN, walk=w)
        self.assertEqual([(f['check'], f['path'], f['detail']) for f in found],
                         [('no-new-phrase', '0', {'step': 3, 'role': 'AXTextField'}),
                          ('no-new-echo', '0', {'step': 1, 'role': 'AXTextField'})])
        self.assertIn('no-new-echo', check.CHECK_NAMES)

    def test_every_act_step_kind_is_allowed_and_unknown_kinds_are_refused(self):
        linux, outside = self.trees()
        for kind in ('move', 'press', 'keystroke', 'tab', 'menu'):
            check.assert_walk_string_free(walk(step(1, 2, kind=kind)))
        with self.assertRaises(ValueError):
            check.assert_walk_string_free(walk(step(1, 2, kind='Alice')))


    def test_a_walk_that_measured_nothing_says_why_and_is_a_finding(self):
        linux, outside = self.trees()
        self.assertIn('walk-measured-nothing', check.CHECK_NAMES)
        self.assertEqual(set(VOCAB['walk_endings']),
                         {'lost-the-front', 'no-steps', 'voiceover-didnt-start', 'voiceover-stopped-answering'})
        cases = [(walk(), 'no-steps'),
                 (dict(walk(step(1, 2)), ended='lost-the-front'), 'lost-the-front'),
                 (dict(walk(), ended='voiceover-didnt-start'), 'voiceover-didnt-start'),
                 (dict(walk(), ended='voiceover-stopped-answering'), 'voiceover-stopped-answering'),
                 (dict(walk(step(1, 2)), ended='voiceover-stopped-answering'), 'voiceover-stopped-answering')]
        for w, reason in cases:
            found = check.run_checks(linux, outside, None, KNOWN, walk=w)
            self.assertEqual([(f['check'], f['path'], f['detail']) for f in found
                              if f['check'] == 'walk-measured-nothing'],
                             [('walk-measured-nothing', '', {'reason': reason})], w)
            report = check.format_report({}, found, {})
            self.assertNotIn('no findings', report)
            self.assertIn('walk-measured-nothing - reason=%s' % reason, report)
        self.assertEqual(check.run_checks(linux, outside, None, KNOWN, walk=walk(step(1, 2))), [])

    def test_a_walk_ending_outside_the_vocabulary_is_refused(self):
        for bad in ('Alice', 'no-steps', 3, None):
            with self.assertRaises(ValueError, msg=bad):
                check.assert_walk_string_free(dict(walk(step(1, 2)), ended=bad))


def record(n, role, atspi_role, children=(), parent=None, **kw):
    """A service record (porthole_a11y.record(), as a subtree reply has it)."""
    r = {'ref': ref(n), 'role': role, 'subrole': None, 'atspi_role': atspi_role, 'label': '',
         'description': '', 'value': None, 'extents': [0, 0, 10, 10], 'states': ['showing'],
         'child_count': len(children), 'actions': [], 'length': None, 'caret': None, 'selection': None,
         'children': [ref(c) for c in children], 'parent': None if parent is None else ref(parent)}
    r.update(kw)
    return r


def composer(value='hi\nthere ' + EMOJI, caret=4):
    """Signal's composer as the service records it: an editable region whose text is put together
    from its blocks (flat), each block an editable section with no text of its own."""
    return [record(1, 'AXGroup', 'frame', [2, 6], label='Signal'),
            record(2, 'AXTextArea', 'section', [3, 4], parent=1, label='Message', value=value,
                   length=len(value), caret=caret, selection=[1, 6], flat=True,
                   placeholder='Message Alice', description='Compose',
                   states=['editable', 'focusable', 'focused', 'multi line', 'showing'],
                   actions=['clickAncestor', 'Reply to Alice']),
            record(3, 'AXGroup', 'section', parent=2, states=['editable', 'showing']),
            record(4, 'AXGroup', 'section', [5], parent=2, states=['editable', 'showing']),
            record(5, 'AXImage', 'image', parent=4, label=EMOJI),
            record(6, 'AXTextField', 'password text', parent=1, subrole='AXSecureTextField',
                   length=7, label='Password')]


STRUCTURAL = ('\n', E, EMOJI, '@')


class Scramble(unittest.TestCase):
    def strings(self, records):
        return [r[k] for r in records for k in ('label', 'description', 'value', 'placeholder')
                if isinstance(r.get(k), str)]

    def test_scramble_keeps_structure_and_hides_every_length(self):
        original = composer()
        value = original[1]['value']
        lengths = set()
        for seed in range(1, 6):
            out = check.scramble(composer(), seed)
            self.assertEqual(composer(), original)   # the input is left alone
            region = out[1]
            got = region['value']
            # Each structural character (the line break, the emoji) in the same order, nothing else kept.
            self.assertEqual([c for c in got if c in STRUCTURAL], [c for c in value if c in STRUCTURAL])
            self.assertTrue(set(got) <= set(STRUCTURAL) | {'x'})
            # ...at proportionally the same places: every stretch of text between them is some text.
            self.assertEqual([bool(s) for s in got.replace(EMOJI, '\n').split('\n')],
                             [bool(s) for s in value.replace(EMOJI, '\n').split('\n')])
            self.assertTrue(1 <= len(got) <= 2 * len(value))
            lengths.add(len(got))
            # Lengths and offsets follow the text: the caret is still just past the line's first
            # character, the selection still from the first line's second to the second's third.
            self.assertEqual(region['length'], len(got))
            self.assertRegex(got[:region['caret']], r'\Ax+\nx*\Z')
            start, end = region['selection']
            self.assertTrue(0 <= start <= got.index('\n') < end <= len(got))
            # A password's length, which has no text to follow, is hidden too.
            self.assertTrue(1 <= out[5]['length'] <= 14)
            # No original substring of two or more characters survives, in any string.
            for before in self.strings(original):
                for i in range(len(before) - 1):
                    pair = before[i:i + 2]
                    if not set(pair) <= set(STRUCTURAL):
                        for after in self.strings(out):
                            self.assertNotIn(pair, after)
            # Roles, states and the vocabulary's action names kept; any other action name is other.
            self.assertEqual([(r['role'], r['subrole'], r['atspi_role'], r['states']) for r in out],
                             [(r['role'], r['subrole'], r['atspi_role'], r['states']) for r in original])
            self.assertEqual(region['actions'], ['clickAncestor', 'other'])
            self.assertEqual(out[4]['label'], EMOJI)   # an emoji's name: the emoji marker
            self.assertTrue(region['flat'])
            # Refs are opaque and consistent: each child's parent is the one that lists it.
            by = {r['ref']: r for r in out}
            for r in out:
                self.assertRegex(r['ref'], check.REF)
                for c in r['children']:
                    self.assertEqual(by[c]['parent'], r['ref'])
        # Each seed draws its own length: they differ from one another, and they don't tell the original.
        self.assertGreater(len(lengths), 2, lengths)

    def test_scramble_is_the_same_for_a_seed_and_keeps_empty_strings_empty(self):
        self.assertEqual(check.scramble(composer(), 7), check.scramble(composer(), 7))
        out = check.scramble(composer(), 7)
        self.assertEqual((out[0]['description'], out[2]['label']), ('', ''))
        empty = check.scramble(composer(value='', caret=0), 3)[1]
        self.assertEqual((empty['value'], empty['length'], empty['caret']), ('', 0, 0))

    def test_scramble_trims_long_runs_of_rows(self):
        rows = list(range(10, 20))
        records = [record(1, 'AXGroup', 'frame', [2, 3]),
                   record(2, 'AXList', 'list', rows[:7] + [30] + rows[7:], parent=1),
                   record(3, 'AXButton', 'push button', parent=1, label='Send')]
        records += [record(n, 'AXRow', 'list item', [n + 100], parent=2, label='Chat %d' % n) for n in rows]
        records += [record(n + 100, 'AXStaticText', 'label', parent=n, label='Last message %d' % n)
                    for n in rows]
        records.append(record(30, 'AXGroup', 'separator', parent=2))
        out = check.scramble(records, 1)
        by = {r['ref']: r for r in out}
        lst = by[out[0]['children'][0]]
        # Seven rows, a separator, three rows: four rows, the separator, three rows.
        self.assertEqual([by[c]['atspi_role'] for c in lst['children']],
                         ['list item'] * 4 + ['separator'] + ['list item'] * 3)
        self.assertEqual(lst['child_count'], 8)
        # What was under a row trimmed is gone with it; nothing refers to what is gone.
        self.assertEqual(len(out), 3 + 7 + 7 + 1)
        for r in out:
            self.assertTrue(all(c in by for c in r['children']))
        self.assertEqual(out[0]['ref'], by[out[0]['children'][0]]['parent'])

    def test_two_equal_strings_scramble_independently(self):
        records = [record(1, 'AXGroup', 'frame', [2, 3]),
                   record(2, 'AXButton', 'push button', parent=1, label='Alice Example'),
                   record(3, 'AXButton', 'push button', parent=1, label='Alice Example')]
        pairs = [(len(o[1]['label']), len(o[2]['label'])) for o in (check.scramble(records, seed) for seed in range(1, 6))]
        self.assertTrue(any(a != b for a, b in pairs), pairs)

    def test_the_length_ratio_of_two_strings_is_not_kept(self):
        records = [record(1, 'AXGroup', 'frame', [2]),
                   record(2, 'AXButton', 'push button', parent=1, label='ab', description='abab')]
        ratios = [(o[1]['label'], o[1]['description']) for o in (check.scramble(records, seed) for seed in range(1, 6))]
        self.assertTrue(any(len(d) != 2 * len(l) for l, d in ratios), ratios)

    def flat_composer(self, blocks):
        """A flat region whose blocks hold its text: each block a paragraph with its own text."""
        text = '\n'.join(blocks)
        kids = list(range(10, 10 + len(blocks)))
        out = [record(1, 'AXGroup', 'frame', [2]),
               record(2, 'AXTextArea', 'section', kids, parent=1, value=text, length=len(text), caret=len(text),
                      selection=None, flat=True, states=['editable', 'multi line', 'showing'])]
        for n, b in zip(kids, blocks):
            out.append(record(n, 'AXGroup', 'paragraph', parent=2, value=b, length=len(b), caret=len(b) // 2,
                              states=['showing']))
        return out

    def test_a_flat_regions_parts_still_make_its_text(self):
        records = self.flat_composer(['hi there ' + E, 'second line', E + ' yo'])
        records[1]['children'].append(ref(20))   # a part no record was held for
        records[2]['children'] = [ref(30)]
        records.append(record(30, 'AXStaticText', 'static', parent=10, value='there', length=5))
        for seed in range(1, 6):
            out = check.scramble(records, seed)
            region, parts = out[1], out[2:5]
            self.assertEqual(region['value'], '\n'.join(p['value'] for p in parts))
            self.assertEqual([c for c in region['value'] if c in '\n' + E],
                             [c for c in records[1]['value'] if c in '\n' + E])
            self.assertEqual(region['caret'], len(region['value']))
            for p in parts:
                self.assertEqual(p['length'], len(p['value']))
                self.assertTrue(0 <= p['caret'] <= p['length'])
            static = out[5]
            self.assertEqual((static['length'], static['value'] in parts[0]['value']), (len(static['value']), True))

    def inline(self, words):
        """A flat region of one paragraph holding inline parts, the words."""
        text = ''.join(words)
        kids = list(range(30, 30 + len(words)))
        return [record(1, 'AXTextArea', 'section', [2], value=text, length=len(text), caret=0, flat=True,
                       states=['editable', 'showing']),
                record(2, 'AXGroup', 'paragraph', kids, parent=1, value=text, length=len(text))] + [
                record(n, 'AXStaticText', 'static', parent=2, value=w, length=len(w)) for n, w in zip(kids, words)]

    def test_inline_parts_keep_no_share_of_their_line(self):
        words = ['abcd', 'efghijklmnopqrs', 'tu']
        shares = []
        for seed in range(1, 11):
            out = check.scramble(self.inline(words), seed)
            self.assertEqual(out[1]['value'], ''.join(r['value'] for r in out[2:]))
            shares.append([len(r['value']) / len(out[1]['value']) for r in out[2:]])
        for i in range(3):
            column = [sh[i] for sh in shares]
            self.assertGreater(max(column) - min(column), 0.1, (i, column))

    def test_a_selection_keeps_no_share_of_its_line(self):
        value = 'abcdefghijklmnopqrst'
        records = [record(1, 'AXTextField', 'entry', value=value, length=len(value), caret=5, selection=[5, 15])]
        shares, places = [], []
        for seed in range(1, 11):
            got = check.scramble(records, seed)[0]
            start, end = got['selection']
            shares.append((end - start) / got['length'])
            places.append(got['caret'] / got['length'])
            self.assertEqual(got['caret'], start)
        self.assertGreater(max(shares) - min(shares), 0.1, shares)
        self.assertGreater(max(places) - min(places), 0.1, places)

    def test_no_part_with_text_comes_out_empty(self):
        for seed in range(1, 21):
            out = check.scramble(self.inline(['a', 'b']), seed)
            self.assertTrue(all(r['value'] for r in out), seed)

    def test_a_flat_region_may_come_after_its_parts(self):
        region, para, *statics = self.inline(['abc', 'de'])
        region['parent'] = ref(9)
        records = [record(9, 'AXGroup', 'frame', [1]), para] + statics + [region]
        out = check.scramble(records, 3)
        self.assertEqual(out[-1]['value'], out[1]['value'])
        self.assertEqual(out[-1]['value'], ''.join(r['value'] for r in out[2:-1]))

    def tree_of_frames(self):
        """A window, a toolbar of three equal buttons and a list of rows, each with a real frame."""
        return ([record(1, 'AXGroup', 'frame', [2, 6], extents=[0, 0, 1234, 777]),
                 record(2, 'AXGroup', 'tool bar', [3, 4, 5], parent=1, extents=[0, 0, 1234, 40])]
                + [record(n, 'AXButton', 'push button', parent=2, extents=[10 + 110 * (n - 3), 5, 100, 30])
                   for n in (3, 4, 5)]
                + [record(6, 'AXList', 'list', [7, 8], parent=1, extents=[0, 40, 300, 737])]
                + [record(n, 'AXRow', 'list item', [n + 10], parent=6, extents=[0, 40 + 60 * (n - 7), 300, 60])
                   for n in (7, 8)]
                + [record(n + 10, 'AXStaticText', 'label', parent=n, extents=[8, 48 + 60 * (n - 7), 200, 20])
                   for n in (7, 8)])

    def test_frames_are_made_up_inside_their_parents_in_order(self):
        for seed in range(1, 11):
            out = check.scramble(self.tree_of_frames(), seed)
            by = {r['ref']: r for r in out}
            for r in out:
                x, y, w, h = r['extents']
                self.assertTrue(w > 0 and h > 0)
                for v in r['extents']:
                    self.assertNotIn(v, (1234, 777, 737, 110, 300))
                if r['parent'] is not None:
                    px, py, pw, ph = by[r['parent']]['extents']
                    self.assertTrue(px <= x and py <= y and x + w <= px + pw and y + h <= py + ph, (r, seed))
                kids = [by[c]['extents'] for c in r['children']]
                for a_, b_ in zip(kids, kids[1:]):   # each sibling after the one before it
                    self.assertTrue(b_[0] >= a_[0] + a_[2] or b_[1] >= a_[1] + a_[3], (kids, seed))

    def deep_chain(self, levels=40):
        """A chain `levels` deep, each link with one leaf beside it (before it at every third level), as
        an Electron tree nests; under the last link an only child and its only child."""
        records, at = [], 1
        for level in range(levels):
            leaf, link = at + 1, at + 2
            kids = [leaf, link] if level % 3 else [link, leaf]
            records.append(record(at, 'AXGroup', 'section', kids, parent=at - 2 if level else None,
                                  extents=[level, level, 1000 - level, 700 - level]))
            records.append(record(leaf, 'AXStaticText', 'label', parent=at, extents=[level, level, 50, 20]))
            at = link
        records.append(record(at, 'AXGroup', 'section', [at + 1], parent=at - 2))
        records.append(record(at + 1, 'AXGroup', 'section', [at + 2], parent=at))
        records.append(record(at + 2, 'AXStaticText', 'label', parent=at + 1))
        return records

    def test_depth_alone_never_shrinks_a_frame(self):
        chain = [record(n, 'AXGroup', 'section', [n + 1] if n < 40 else [], parent=n - 1 if n > 1 else None)
                 for n in range(1, 41)]
        for seed in range(1, 6):
            for r in check.scramble(chain, seed):
                self.assertEqual(r['extents'], [0, 0, 800, 600])   # an only child has its parent's frame

    def test_a_deep_tree_keeps_every_frame_and_its_siblings_order(self):
        for seed in range(1, 21):
            out = check.scramble(self.deep_chain(), seed)
            self.assertEqual(len(out), 83)
            by = {r['ref']: r for r in out}
            axes = []
            for r in out:
                x, y, w, h = r['extents']
                self.assertTrue(w > 0 and h > 0, (r['extents'], seed))
                if r['parent'] is not None:
                    px, py, pw, ph = by[r['parent']]['extents']
                    self.assertTrue(px <= x and py <= y and x + w <= px + pw and y + h <= py + ph, (r, seed))
                kids = [by[c]['extents'] for c in r['children']]
                if len(kids) == 1:
                    self.assertEqual(kids[0], r['extents'])
                if len(kids) < 2:
                    continue
                axis = 0 if kids[0][0] != kids[1][0] else 1
                axes.append(axis)
                other = 1 - axis
                self.assertEqual(kids[0][axis], r['extents'][axis])   # no gap before the first,
                end = r['extents'][axis] + r['extents'][axis + 2]   # nor after the last, but a double's step
                self.assertLessEqual(kids[-1][axis] + kids[-1][axis + 2], end)
                self.assertAlmostEqual(kids[-1][axis] + kids[-1][axis + 2], end, delta=1e-9)
                for k in kids:   # each right across its parent the other way,
                    self.assertEqual((k[other], k[other + 2]), (r['extents'][other], r['extents'][other + 2]))
                for a_, b_ in zip(kids, kids[1:]):   # and each strictly after the one before, touching it
                    self.assertGreater(b_[axis], a_[axis], (kids, seed))
                    self.assertEqual(b_[axis], a_[axis] + a_[axis + 2], (kids, seed))
            self.assertTrue(all(a_ != b_ for a_, b_ in zip(axes, axes[1:])), axes)   # the axis turns each level
            smallest = min(min(r['extents'][2:]) for r in out)
            self.assertGreater(smallest, 1e-9, seed)

    def test_frames_are_not_rounded(self):
        out = check.scramble(self.tree_of_frames(), 1)
        sizes = [v for r in out[1:] for v in r['extents']]
        self.assertTrue(any(v != round(v, 2) for v in sizes), sizes)

    def test_equal_real_widths_make_no_equal_steps(self):
        steps = []
        for seed in range(1, 11):
            out = check.scramble(self.tree_of_frames(), seed)
            b = [r['extents'] for r in out if r['atspi_role'] == 'push button']
            axis = 0 if b[1][0] != b[0][0] else 1
            steps.append((b[1][axis] - b[0][axis], b[2][axis] - b[1][axis]))
        self.assertFalse(all(s1 == s2 for s1, s2 in steps), steps)
        self.assertGreater(len({s1 for s1, _ in steps}), 5, steps)

    def test_the_real_window_size_never_appears(self):
        reader = {'windows': [{'records': self.tree_of_frames(), 'window': {'size': [1234, 777]}}]}
        fixtures = check._scramble_reader(reader)
        size = fixtures[0]['window']['size']
        self.assertNotEqual(size, [1234, 777])
        self.assertEqual(fixtures[0]['records'][0]['extents'], [0, 0] + size)
        numbers = []   # every number in the fixture, as a number: a double's digits may hold any three

        def gather(v):
            if isinstance(v, dict):
                v = list(v.values())
            if isinstance(v, list):
                for item in v:
                    gather(item)
            elif isinstance(v, (int, float)) and not isinstance(v, bool):
                numbers.append(v)
        gather(fixtures)
        self.assertIn(800, numbers)
        self.assertNotIn(1234, numbers)
        self.assertNotIn(777, numbers)

    def test_a_strings_length_says_little_of_its_own(self):
        value = 'abcdefghij\n' * 20   # twenty stretches: their sum must not settle on the real length
        records = [record(1, 'AXTextField', 'entry', value=value, length=len(value), caret=17, selection=[30, 90])]
        lengths = [check.scramble(records, seed)[0]['length'] for seed in range(1, 41)]
        mean = sum(lengths) / len(lengths)
        sd = (sum((n - mean) ** 2 for n in lengths) / len(lengths)) ** 0.5
        self.assertGreaterEqual(sd, 0.3 * len(value), (sd, lengths))
        self.assertTrue(all(1 <= n <= 2 * len(value) for n in lengths))

    def test_an_emoji_is_not_folded_across_a_caret(self):
        value = 'a\U0001F44D\U0001F3FDb'
        records = [record(1, 'AXTextField', 'entry', value=value, length=len(value), caret=2)]
        got = check.scramble(records, 1)[0]
        self.assertEqual(got['value'].count(EMOJI), 2)
        self.assertEqual(got['value'][got['caret'] - 1], EMOJI)
        self.assertEqual(got['value'][got['caret']], EMOJI)

    def test_a_flat_regions_parts_are_never_trimmed(self):
        records = self.flat_composer(['line %d' % i for i in range(7)])
        out = check.scramble(records, 1)
        self.assertEqual(len(out[1]['children']), 7)
        self.assertEqual(out[1]['value'], '\n'.join(r['value'] for r in out[2:]))

    def test_emoji_sequences_are_one_mark_and_other_scripts_are_text(self):
        value = 'a\U0001F44D\U0001F3FDb\u00a9\ufe0fc\U0001F469\u200d\U0001F4BBd\u2615\U00020000'
        records = [record(1, 'AXTextField', 'entry', value=value, length=len(value), caret=len(value))]
        got = check.scramble(records, 1)[0]
        self.assertEqual([c for c in got['value'] if c != 'x'], [EMOJI] * 4)
        self.assertEqual(got['caret'], len(got['value']))

    def test_lengths_only_where_there_were_and_child_count_less_only_what_was_trimmed(self):
        records = [record(1, 'AXGroup', 'frame', [2, 99], child_count=5),
                   record(2, 'AXSlider', 'slider', parent=1, value='half', length=None)]
        out = check.scramble(records, 1)
        self.assertEqual(out[0]['child_count'], 5)
        self.assertIsNone(out[1]['length'])

    def test_names_outside_the_vocabulary_are_other(self):
        records = [record(1, 'AXWeird', 'weird', subrole='AXOdd', states=['showing', 'bogus'])]
        got = check.scramble(records, 1)[0]
        self.assertEqual((got['role'], got['subrole'], got['atspi_role'], got['states']),
                         ('other', 'other', 'other', ['showing', 'other']))

    def test_every_landmark_subrole_the_service_gives_survives_scrambling(self):
        service = _service()
        for subrole in service.LANDMARK_SUBROLES.values():
            got = check.scramble([record(1, 'AXGroup', 'landmark', subrole=subrole)], 1)[0]
            self.assertEqual(got['subrole'], subrole)

    def test_scramble_drops_children_no_record_was_held_for(self):
        records = [record(1, 'AXGroup', 'frame', [2, 3]), record(2, 'AXButton', 'push button', parent=1)]
        out = check.scramble(records, 1)
        self.assertEqual(len(out[0]['children']), 1)

    def test_cli_scramble_writes_a_fixture_per_window(self):
        reader = {'windows': [{'records': composer(), 'window': {'size': [800, 600]}},
                              {'records': [], 'window': {'size': [10, 10]}}]}
        r = subprocess.run([sys.executable, '-B', str(_BASE / 'porthole_a11y_check.py'), '--scramble'],
                           input=json.dumps(reader), capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertEqual(len(lines), 1)   # a window with nothing held is no fixture
        fixture = json.loads(lines[0])
        self.assertEqual(sorted(fixture), ['records', 'window'])
        self.assertEqual(fixture['window'], {'size': [800, 600]})
        for word in ('Signal', 'Message', 'Alice', 'Compose', 'Password', 'there'):
            self.assertNotIn(word, r.stdout)
        for bad in ('not json', '{}', json.dumps({'windows': [{'records': []}]})):
            r = subprocess.run([sys.executable, '-B', str(_BASE / 'porthole_a11y_check.py'), '--scramble'],
                               input=bad, capture_output=True, text=True)
            self.assertEqual((r.returncode, r.stdout), (2, ''), bad)


def _fixtures():
    return sorted(p for p in FIXTURES.glob('*.json')
                  if not p.name.endswith(('.inside.json', '.expect.json')))


class Fixtures(unittest.TestCase):
    """Every committed fixture: the service's records for a window, scrambled, beside the viewer's
    inside snapshot of them (the golden, from viewer/tests/test_a11y_fixtures.m) and the findings
    expected of the two. PORTHOLE_REGEN_GOLDEN=1 writes the findings afresh."""

    def test_there_are_fixtures_and_the_seed_is_among_them(self):
        self.assertIn('chromium-composer-linebreak.json', [p.name for p in _fixtures()])

    def test_no_fixture_holds_any_text_but_placeholders(self):
        allowed = set(STRUCTURAL) | {'x'}
        for path in _fixtures():
            for r in json.loads(path.read_text(encoding='utf-8'))['records']:
                for k, words in (('role', VOCAB['ax_roles']), ('subrole', VOCAB['ax_subroles']),
                                 ('atspi_role', VOCAB['atspi_roles'])):
                    self.assertTrue(r.get(k) is None or r[k] in words + ['other'], '%s: %s' % (path.name, k))
                self.assertTrue(set(r.get('states') or ()) <= set(VOCAB['atspi_states'] + ['other']), path.name)
                for k in ('label', 'description', 'value', 'placeholder'):
                    if isinstance(r.get(k), str):
                        self.assertTrue(set(r[k]) <= allowed, '%s: %s of %s' % (path.name, k, r['ref']))

    def test_every_check_over_every_fixture(self):
        reduce_records = _service().reduce_records
        for path in _fixtures():
            with self.subTest(fixture=path.name):
                fixture = json.loads(path.read_text(encoding='utf-8'))
                golden = path.with_name(path.name[:-len('.json')] + '.inside.json')
                expect = path.with_name(path.name[:-len('.json')] + '.expect.json')
                self.assertTrue(golden.exists(), 'no golden: run test_a11y_fixtures with PORTHOLE_REGEN_GOLDEN=1')
                linux = reduce_records(fixture['records'])
                found = check.run_checks(linux, None, json.loads(golden.read_text()), KNOWN)
                if os.environ.get('PORTHOLE_REGEN_GOLDEN') == '1':
                    expect.write_text(json.dumps(found, indent=1, sort_keys=True) + '\n')
                self.assertEqual(found, json.loads(expect.read_text()))

    def test_the_seed_composer_reads_as_one_text_area_with_its_line_break(self):
        fixture = json.loads((FIXTURES / 'chromium-composer-linebreak.json').read_text(encoding='utf-8'))
        region = [r for r in fixture['records'] if r.get('flat')]
        self.assertEqual(len(region), 1)
        self.assertEqual(region[0]['role'], 'AXTextArea')
        self.assertEqual(region[0]['value'].count('\n'), 1)
        self.assertTrue(region[0]['value'].endswith(EMOJI))
        linux = _service().reduce_records(fixture['records'])
        texts = [n['text'] for n in check._walk(linux) if n['text'] is not None]
        self.assertEqual([t['lines'] for t in texts], [2])


class ReaderWalkContract(unittest.TestCase):
    """The walk as the Objective-C reader serialises it (tests/fixtures/a11y-reader/reader-walk-sample.json, which
    viewer/tests/test_a11y_reader.m checks is still what the reader writes) passes this module's validator."""

    def setUp(self):
        self.walk = json.loads((FIXTURES.parent / 'a11y-reader' / 'reader-walk-sample.json').read_text())

    def test_the_readers_walk_is_string_free(self):
        check.assert_walk_string_free(self.walk)
        self.assertEqual(check.walk_figures(self.walk), {'steps': 5, 'silent': 1, 'restored': True})

    def test_flags_are_json_booleans_not_0_and_1(self):
        text = (FIXTURES.parent / 'a11y-reader' / 'reader-walk-sample.json').read_text()
        self.assertNotRegex(text, r'"(empty|new_phrase|slow|restored)":\s*[01][,}]')
        self.assertIn('"empty":true', text.replace(' ', ''))

    def test_a_zero_or_one_flag_is_refused(self):
        self.walk['steps'][0]['empty'] = 0
        with self.assertRaises(ValueError):
            check.assert_walk_string_free(self.walk)


if __name__ == '__main__':
    unittest.main()
