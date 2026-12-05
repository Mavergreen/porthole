# platform: host-agnostic -- runs in the Linux guest or its build
"""Deterministic wire responses for the public Swing API fixture."""

import json
import os
import time
import sys

assert sys.argv[1:] == ['--native-ui']
request = json.load(sys.stdin)
message = request['message']
if message == 'Choose a result':
    time.sleep(0.05)
    if os.environ.get('PORTHOLE_EXPECT_X11'):
        assert request['scope'] == 'window'
        assert request['owner'].startswith('x11:')
    assert request['kind'] == 'alert'
    assert [action['id'] for action in request['actions']] == ['0', '1', '2']
    reply = dict(outcome='accepted', action_id='1', values={})
elif message == 'Choose an object':
    field, = request['fields']
    assert field['type'] == 'choice'
    assert [option['label'] for option in field['options']] == ['Same', 'Same']
    assert field['initial'] == '0'
    reply = dict(outcome='accepted', action_id='ok', values={'selection': '1'})
elif message == 'IDE choice':
    assert [action['label'] for action in request['actions']] == ['Red', 'Green']
    assert [action['id'] for action in request['actions'] if action['default']] == ['1']
    reply = dict(outcome='accepted', action_id='1', values={})
elif message == 'Type text':
    assert request['fields'][0]['initial'] == 'Initial'
    reply = dict(outcome='accepted', action_id='ok', values={'text': 'Résumé'})
else:
    assert message == 'Close me'
    reply = dict(outcome='cancelled')
print(json.dumps(reply))
