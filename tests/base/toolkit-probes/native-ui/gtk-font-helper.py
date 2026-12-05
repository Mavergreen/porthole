#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Assertions for the synthetic GTK4 font-dialog fixture."""
import json
import os
import sys
import time

assert sys.argv[1:] == ["--native-ui"]
request = json.load(sys.stdin)
case = os.environ["PORTHOLE_GTK_FONT_CASE"]
assert request["kind"] == "font" and request["scope"] == "window"
assert request["owner"].startswith("x11:")
face, size = request["fields"]
assert face["id"] == "face" and face["initial"] == "NimbusSans-Regular"
assert size["id"] == "size" and size["initial"] == 13312
names = request["postscript_names"]
assert names[face["initial"]] == "NimbusSans-Regular"
assert "NimbusSans-BoldItalic" in names.values()
assert set(names) == {option["id"] for option in face["options"]}
assert case not in ("modeless", "disabled", "missing"), "unsupported font request reached the bridge"
if case == "accept":
    print(json.dumps({"outcome": "accepted", "action_id": "1",
                      "values": {"face": "NimbusSans-BoldItalic", "size": 14848}}))
elif case in ("owner", "app-cancel"):
    time.sleep(30)
elif case == "invalid":
    print(json.dumps({"outcome": "accepted", "action_id": "1",
                      "values": {"face": "DefinitelyNotOffered", "size": 14848}}))
else:
    print(json.dumps({"outcome": "unavailable" if case == "stock" else "cancelled"}))
