#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Test helper for use only in the disposable toolkit image."""
import json
import os
import sys
import time

if sys.argv[1:] != ["--native-ui"]:
    sys.exit(2)
request = json.load(sys.stdin)
case = os.environ["PORTHOLE_GTK_UI_CASE"]
if marker := os.getenv("PORTHOLE_GTK_UI_LOG"):
    with open(marker, "a", encoding="utf-8") as log:
        log.write(case + "\n")
assert request["scope"] == "window" and request["owner"].startswith("x11:")
if case.startswith("color-"):
    assert request["kind"] == "color"
    assert request["title"] == "Pick a test color"
    color, = request["fields"]
    opaque = case in ("color-opaque", "color-invalid-alpha")
    assert color["id"] == "color" and color["type"] == "color"
    assert color["alpha"] is not opaque
    assert color["initial"] == [12345, 23456, 34567, 65535 if opaque else 45678]
    if case == "color-stock":
        print(json.dumps({"outcome": "unavailable"}))
    elif case == "color-cancel":
        print(json.dumps({"outcome": "cancelled"}))
    elif case in ("color-cancel-app", "color-owner"):
        time.sleep(30)
    else:
        chosen = [56789, 32100, 1234, 65535 if case == "color-opaque" else 24680]
        print(json.dumps({"outcome": "accepted", "action_id": "1", "values": {"color": chosen}}))
    sys.exit()
assert request["fields"] == []
if case in ("stock", "custom"):
    assert case != "custom", "custom GTK content reached the native helper"
    print(json.dumps({"outcome": "unavailable"}))
    sys.exit()
if case in ("destroy", "owner"):
    time.sleep(30)
if case == "cancel":
    print(json.dumps({"outcome": "cancelled"}))
    sys.exit()
actions = request["actions"]
if case == "combo":
    assert request["kind"] == "popup"
    assert [(action["label"], action.get("checked", False)) for action in actions] == [
        ("PDF", True), ("PDF", False)
    ]
    action = actions[1]
elif case.startswith("menu"):
    assert request["kind"] == "popup"
    assert [(action["label"], action.get("enabled", True)) for action in actions] == [
        ("PDF", True), ("PDF", True), ("Unavailable", False)
    ]
    action = actions[2 if case == "menu-disabled" else 1]
elif case == "default":
    assert request["kind"] == "alert"
    action, = actions
    assert action["default"] and action["label"] == "Close"
else:
    assert request["kind"] == "alert"
    action, = [action for action in actions if action["label"] == "Export"]
    assert action["default"]
print(json.dumps({"outcome": "accepted", "action_id": action["id"], "values": {}}))
