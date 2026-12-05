#!/usr/bin/python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Return a native choice for requests from the real Qt Widgets probe."""

import json
import os
import sys
import time

assert sys.argv[1:] == ["--native-ui"]
request = json.load(sys.stdin)
scenario = os.environ["PORTHOLE_QT_UI_SCENARIO"]
if scenario in ("window", "owner-loss"):
    assert request["scope"] == "window"
    assert request["owner"] == os.environ["PORTHOLE_QT_UI_OWNER"]
else:
    assert request["scope"] == "application"
with open(os.environ["PORTHOLE_QT_UI_RECORD"], "a", encoding="utf-8") as record:
    record.write(json.dumps(request) + "\n")

if scenario == "uncertain":
    sys.exit(1)
if scenario == "owner-loss":
    time.sleep(4)
    sys.exit(1)
if scenario in ("alert", "static-alert", "cancel", "unavailable", "window"):
    assert request["kind"] == "alert"
    assert request["title"] == "Choose action"
    assert request["message"] == "Choose one action."
    ok, cancel = [
        next(action for action in request["actions"] if action["id"] == str(button))
        for button in (1024, 4194304)
    ]
    assert ok["enabled"] and cancel["enabled"]
    assert ok["default"] and cancel["cancel"]
    response = {
        "alert": {"outcome": "accepted", "action_id": ok["id"], "values": {}},
        "window": {"outcome": "accepted", "action_id": ok["id"], "values": {}},
        "static-alert": {"outcome": "accepted", "action_id": ok["id"], "values": {}},
        "cancel": {"outcome": "cancelled"},
        "unavailable": {"outcome": "unavailable"},
    }[scenario]
else:
    scenario = scenario.removeprefix("static-")
    assert request["kind"] == "form"
    assert request["title"] == "Input"
    (field,) = request["fields"]
    assert field["type"] == scenario and field["label"] == "Choose a minute"
    if scenario == "choice":
        assert [option["label"] for option in field["options"]] == ["5 minutes", "10 minutes"]
        value = field["options"][1]["id"]
    elif scenario == "text":
        assert field["initial"] == "initial"
        value = "changed"
    elif scenario == "integer":
        assert (field["initial"], field["min"], field["max"]) == (-1, -10, 10)
        value = 7
    response = {"outcome": "accepted", "action_id": "accept", "values": {field["id"]: value}}
json.dump(response, sys.stdout)
