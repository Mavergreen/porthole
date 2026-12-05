# platform: host-agnostic -- runs in the Linux guest or its build
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["python3", "/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/gtk-export.py"]'
export PORTHOLE_NATIVE_UI_PROBE_VALUES='{"format":"plain","includeMetadata":false}'
