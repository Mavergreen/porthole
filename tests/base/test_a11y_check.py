# platform: host-agnostic -- the accessibility check's pure module; also runs in the app's container
"""porthole_a11y_check: findings over string-free snapshots, the string-freedom refusal, the report."""

import contextlib
import importlib.util
import io
import json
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
        linux = tree(node('0', 'panel', 2, states=['showing']),
                     node('1', 'push button', 3, states=['showing']),
                     node('2', 'panel', 4, states=['enabled', 'showing']),
                     node('3', 'panel', 5))
        found = check.run_checks(linux, None, None, NO_KNOWN)
        self.assertEqual([(f['check'], f['path']) for f in found], [('dimmed-container', '0')])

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


if __name__ == '__main__':
    unittest.main()
