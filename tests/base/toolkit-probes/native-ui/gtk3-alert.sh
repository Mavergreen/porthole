# platform: host-agnostic -- runs in the Linux guest or its build
export PORTHOLE_NATIVE_UI_PROBE_COMMAND='["env", "LD_PRELOAD=/usr/local/lib/porthole-gtk-ui.so:/usr/local/lib/porthole-file-dialogs.so", "python3", "/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/gtk3-alert.py"]'
