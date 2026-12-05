# platform: host-agnostic -- runs in the Linux guest or its build
"""Command adapters with a disposable native helper and vendor binary."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


CONNECTORS = Path(__file__).resolve().parents[4] / 'base/file-dialog-connectors'


class CommandUI(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        root = Path(self.directory.name)
        self.helper = root / 'helper'
        self.request = root / 'request.json'
        self.helper.write_text(
            'import json, os, pathlib, sys\n'
            'assert sys.argv[1] == "--native-ui"\n'
            'pathlib.Path(os.environ["FIXTURE_REQUEST"]).write_text(sys.stdin.read())\n'
            'print(os.environ["FIXTURE_REPLY"])\n'
        )
        self.vendor = root / 'vendor'
        self.vendor.write_text('#!/bin/sh\nprintf "vendor:%s\\n" "$*"\nexit 37\n')
        self.vendor.chmod(0o755)
        self.env = dict(os.environ, PORTHOLE_FILE_DIALOG_CLIENT=str(self.helper),
                        FIXTURE_REQUEST=str(self.request),
                        PORTHOLE_KDIALOG_VENDOR=str(self.vendor),
                        PORTHOLE_ZENITY_VENDOR=str(self.vendor))

    def run_tool(self, tool, args, reply=None):
        env = dict(self.env, FIXTURE_REPLY=json.dumps(reply or {'outcome': 'cancelled'}))
        return subprocess.run([sys.executable, str(CONNECTORS / tool), *args],
                              env=env, capture_output=True, text=True, timeout=4)

    def test_kdialog_question_keeps_title_owner_and_cancel(self):
        result = self.run_tool('kdialog', ['--attach', '0x41', '--title', 'Résumé', '--yesnocancel', 'Continue?'])
        self.assertEqual((result.returncode, result.stdout), (2, ''))
        request = json.loads(self.request.read_text())
        self.assertEqual((request['owner'], request['title'], request['scope']), ('x11:41', 'Résumé', 'window'))
        self.assertEqual([action['id'] for action in request['actions']], ['yes', 'no', 'cancel'])

    def test_kdialog_checklist_keeps_tags_defaults_and_order(self):
        result = self.run_tool('kdialog', ['--checklist', 'Pick', 'id One', 'Same', 'off',
                                            'id Two', 'Same', 'on'],
                               {'outcome': 'accepted', 'action_id': 'ok',
                                'values': {'selection': ['row-1', 'row-0']}})
        self.assertEqual((result.returncode, result.stdout), (0, '"id One" "id Two" \n'))
        request = json.loads(self.request.read_text())
        self.assertEqual(request['fields'][0]['initial'], ['row-1'])
        self.assertEqual(len(request['fields'][0]['options']), 2)

    def test_kdialog_input_and_empty_checklist_cancel_contract(self):
        result = self.run_tool('kdialog', ['--inputbox=Type something', 'Initial'])
        self.assertEqual((result.returncode, result.stdout), (1, '\n'))
        result = self.run_tool('kdialog', ['--checklist', 'Pick', 'tag', 'Choice', 'off'],
                               {'outcome': 'accepted', 'action_id': 'ok', 'values': {'selection': []}})
        self.assertEqual((result.returncode, result.stdout), (0, ''))

    def test_zenity_preserves_list_output_columns_and_separator(self):
        result = self.run_tool('zenity', ['--list', '--checklist', '--text', 'Pick',
            '--column=On', '--column=Name', '--column=ID', '--print-column=3',
            '--hide-column=3', '--separator', r'\n', 'TRUE', 'Same', 'α 1', 'FALSE', 'Same', 'β 2'],
            {'outcome': 'accepted', 'action_id': 'ok', 'values': {'selection': ['row-1', 'row-0']}})
        self.assertEqual((result.returncode, result.stdout), (0, 'α 1\nβ 2\n'))
        request = json.loads(self.request.read_text())
        self.assertEqual(request['fields'][0]['initial'], ['row-0'])
        self.assertEqual([row['label'] for row in request['fields'][0]['options']], ['Same', 'Same'])

    def test_entry_text_and_unknown_flags(self):
        result = self.run_tool('zenity', ['--entry', '--text', 'Name', '--entry-text', 'Å'],
                               {'outcome': 'accepted', 'action_id': 'ok', 'values': {'text': '您好 world'}})
        self.assertEqual((result.returncode, result.stdout), (0, '您好 world\n'))
        self.assertEqual(json.loads(self.request.read_text())['fields'][0]['initial'], 'Å')
        self.request.unlink()
        result = self.run_tool('zenity', ['--entry', '--hide-text'])
        self.assertEqual((result.returncode, result.stdout), (37, 'vendor:--entry --hide-text\n'))
        self.assertFalse(self.request.exists())

    def test_tk_alert_preserves_symbols_and_stock(self):
        env = dict(self.env, FIXTURE_REPLY=json.dumps({
            'outcome': 'accepted', 'action_id': 'no', 'values': {},
        }))
        result = subprocess.run(['tclsh', str(Path(__file__).with_name('tk_message_box.test.tcl')),
                                 str(CONNECTORS)], env=env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_confirmed_unavailability_delegates_existing_args(self):
        result = self.run_tool('kdialog', ['--msgbox', 'Try stock'], {'outcome': 'unavailable'})
        self.assertEqual((result.returncode, result.stdout), (37, 'vendor:--msgbox Try stock\n'))


if __name__ == '__main__':
    unittest.main()
