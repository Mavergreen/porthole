# platform: host-agnostic -- runs in the Linux guest or its build
export PORTHOLE_NATIVE_UI_PRINT=1
export PORTHOLE_NATIVE_UI_PROBE_PRINT=1
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["python3", "/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/print-xpra.py"]'
