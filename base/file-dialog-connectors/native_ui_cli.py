# platform: host-agnostic -- runs in the Linux guest or its build
"""Wire and option handling shared by the native UI command adapters."""

import json
import os
import subprocess


def parse(argv, flags, valued):
    """Return options and positional arguments, or reject unknown CLI syntax."""
    options, positional = {}, []
    args = iter(argv)
    for arg in args:
        if arg == '--':
            positional.extend(args)
            break
        if not arg.startswith('-') or arg == '-':
            positional.append(arg)
            continue
        key, equals, value = arg.partition('=')
        if key in flags and not equals and key not in options:
            options[key] = True
        elif key in valued:
            if not equals:
                value = next(args, None)
            if value is None or (key in options and key != '--column'):
                return None
            if key == '--column':
                options.setdefault(key, []).append(value)
            else:
                options[key] = value
        else:
            return None
    return options, positional


def action(identifier, label, *, default=False, cancel=False):
    return dict(id=identifier, label=label, default=default, cancel=cancel)


def request(title, message, actions, fields=(), attach=None):
    result = dict(kind='form' if fields else 'alert', scope='application',
                  title=title, message=message, fields=list(fields), actions=actions)
    if attach is not None:
        try:
            number = int(attach, 16 if attach.lower().startswith('0x') else 10)
        except ValueError:
            return None
        if not 0 < number <= 0xffffffff:
            return None
        result.update(scope='window', owner=f'x11:{number:x}')
    return result


def present(payload):
    """Return None only when the stock dialog may safely be shown."""
    if payload is None or os.environ.get('PORTHOLE_NATIVE_UI') == '0':
        return None
    client = os.environ.get('PORTHOLE_FILE_DIALOG_CLIENT', '/usr/local/bin/porthole-file-dialog')
    if not os.path.isfile(client):
        return None
    try:
        process = subprocess.run(['python3', client, '--native-ui'],
                                 input=json.dumps(payload).encode('utf-8'),
                                 capture_output=True)
    except OSError:
        return None
    try:
        reply = json.loads(process.stdout)
    except (ValueError, UnicodeError):
        return {}
    if not isinstance(reply, dict):
        return {}
    if reply.get('outcome') == 'unavailable':
        return None
    if process.returncode != 0 or reply.get('outcome') != 'accepted':
        return {}
    if reply.get('action_id') not in [entry['id'] for entry in payload['actions']]:
        return {}
    if not isinstance(reply.get('values'), dict):
        return {}
    return reply


def selection_field(labels, initial, multiple):
    choices = [dict(id=f'row-{index}', label=label) for index, label in enumerate(labels)]
    return dict(id='selection', label='Selection', type='multi_choice' if multiple else 'choice',
                initial=initial, options=choices)


def selected_indices(reply, count, multiple):
    values = reply.get('values', {}).get('selection')
    known = {f'row-{index}': index for index in range(count)}
    if not multiple:
        values = [values]
    if not isinstance(values, list) or any(not isinstance(v, str) or v not in known for v in values):
        return None
    if len(set(values)) != len(values):
        return None
    return sorted(known[value] for value in values)


def vendor(name, argv):
    command = os.environ.get(f'PORTHOLE_{name.upper()}_VENDOR', f'/usr/bin/{name}')
    os.execv(command, [command, *argv])


if __name__ == '__main__':
    # Tk has no core JSON decoder. Keep the Tcl pipe output to fixed ASCII action IDs.
    import sys

    payload = json.loads(sys.stdin.buffer.readline())
    reply = present(payload)
    if sys.argv[1:] == ['--java-reply']:
        if reply:
            from base64 import b64encode
            values = reply['values']
            value = values.get('text', values.get('selection', ''))
            if isinstance(value, str):
                print('accepted')
                print(reply['action_id'])
                print(b64encode(value.encode('utf-8')).decode('ascii'))
            else:
                print('cancelled')
        else:
            print('unavailable' if reply is None else 'cancelled')
    elif reply is None:
        print('unavailable')
    elif reply:
        print(reply['action_id'])
    else:
        print('cancelled')
