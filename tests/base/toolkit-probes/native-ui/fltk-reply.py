# platform: host-agnostic -- runs in the Linux guest or its build
"""Deterministic native helper for the real FLTK event-loop fixture."""
import json
import os
import sys
import time

assert sys.argv[1:] == ['--native-ui']
request = json.load(sys.stdin)
assert request['scope'] == 'application'
time.sleep(0.07)
if os.environ.get('FIXTURE_FLTK_UNAVAILABLE'):
    reply = dict(outcome='unavailable')
elif request['message'] == 'Choose item 42':
    assert request['kind'] == 'alert'
    assert {action['id']: action['label'] for action in request['actions']} == {
        '0': 'Cancel', '1': 'First', '2': 'Second',
    }
    assert [action['id'] for action in request['actions'] if action['default']] == ['1']
    reply = dict(outcome='accepted', action_id='2', values={})
elif request['message'] == 'Type anything':
    assert request['kind'] == 'form'
    assert request['fields'][0]['initial'] == 'initial'
    reply = dict(outcome='accepted', action_id='1', values={'text': 'Résumé'})
else:
    assert request['message'] == 'Cancel me'
    reply = dict(outcome='cancelled')
print(json.dumps(reply))
