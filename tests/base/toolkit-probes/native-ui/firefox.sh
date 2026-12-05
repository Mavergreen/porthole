# platform: host-agnostic -- runs in the Linux guest or its build
if [ -x /opt/porthole-firefox-fixture/usr/lib/firefox-esr/firefox-esr ]; then
    export PORTHOLE_FIREFOX=/opt/porthole-firefox-fixture/usr/lib/firefox-esr/firefox-esr
    export LD_LIBRARY_PATH="/opt/porthole-firefox-fixture/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
fi
export PORTHOLE_FIREFOX_UI=1
export PORTHOLE_NATIVE_UI_PROBE_COMMAND='["python3", "/tmp/native-ui-fixture/tests/base/toolkit-probes/mozilla.py"]'
export PORTHOLE_NATIVE_UI_PROBE_REQUESTS=0
