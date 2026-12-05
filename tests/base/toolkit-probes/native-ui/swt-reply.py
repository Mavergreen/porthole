#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Deterministic response for the real SWT GTK3 GtkMessageDialog."""
import json
import os
import sys

assert sys.argv[1:] == ['--native-ui']
request = json.load(sys.stdin)
assert request['kind'] == 'alert' and request['scope'] == 'window'
assert request['title'] == 'SWT question'
assert 'Ordinary SWT MessageBox' in request['message']
label = 'Cancel' if os.environ.get('FIXTURE_SWT_CANCEL') else 'OK'
result = next(action['id'] for action in request['actions'] if action['label'] == label)
reply = dict(outcome='cancelled') if os.environ.get('FIXTURE_SWT_CLOSE') else dict(
    outcome='accepted', action_id=result, values={},
)
print(json.dumps(reply))
