# platform: host-agnostic -- runs in the Linux guest or its build
. /tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/gtk3-alert.sh
export PORTHOLE_GTK_ALERT_CANCEL=1 PORTHOLE_NATIVE_UI_PROBE_OUTCOME=cancelled
