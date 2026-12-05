#!/usr/bin/python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Echo an exact 16-bit color from the deterministic Qt color peer."""

import json
import os
import sys

assert sys.argv[1:] == ["--native-ui"]
scenario = os.environ["PORTHOLE_QT_UI_SCENARIO"]
request = json.load(sys.stdin)
with open(os.environ["PORTHOLE_QT_UI_RECORD"], "a", encoding="utf-8") as log:
    log.write(json.dumps(request) + "\n")
assert request["kind"] == "color"
assert request["scope"] == "application"
assert request["title"] == "Choose a color"
(alpha, initial_alpha) = (False, 0xFFFF) if scenario == "opaque" else (True, 0x7788)
assert request["fields"] == [
    {
        "id": "color",
        "type": "color",
        "label": "Color",
        "initial": [0x1122, 0x2345, 0x3456, initial_alpha],
        "alpha": alpha,
    }
]
if scenario == "unavailable":
    result = {"outcome": "unavailable"}
elif scenario == "cancel":
    result = {"outcome": "cancelled"}
else:
    action = next(action["id"] for action in request["actions"] if action.get("default"))
    blue = 0x10000 if scenario == "malformed" else 0x89AB
    value = [0x1234, 0x4567, blue, 0xCDEF if alpha else 0xFFFF]
    result = {"outcome": "accepted", "action_id": action, "values": {"color": value}}
json.dump(result, sys.stdout)
