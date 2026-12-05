# platform: host-agnostic -- runs in the Linux guest or its build
"""Deterministic native helper for JavaFX 11 standard dialogs."""
import json
import sys

assert sys.argv[1:] == ['--native-ui']
request = json.load(sys.stdin)
assert request['scope'] == 'application'
message = request['message'].splitlines()[-1]
reply = dict(outcome='accepted', action_id='0', values={})
if message == 'FX choice':
    field, = request['fields']
    assert field['type'] == 'choice' and field['initial'] == '0'
    assert [item['label'] for item in field['options']] == ['Same', 'Same']
    reply['values'] = {'selection': '1'}
elif message == 'FX type':
    assert request['fields'][0]['initial'] == 'Initial'
    reply['values'] = {'text': 'Résumé'}
elif message == 'FX cancel':
    reply = dict(outcome='cancelled')
else:
    assert message == 'FX confirm'
print(json.dumps(reply))
