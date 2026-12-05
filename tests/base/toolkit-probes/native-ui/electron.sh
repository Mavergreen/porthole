# platform: host-agnostic -- runs in the Linux guest or its build
fixture=/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui
case "$family" in
    electron) runtime=/opt/Signal; executable=signal-desktop ;;
    electron-alternate) runtime=/opt/1Password; executable=1password ;;
esac
python3 /tmp/native-ui-fixture/tests/base/toolkit-probes/make_electron_asar.py \
    "$runtime/resources/app.asar" "$fixture/electron.js"
export PORTHOLE_NATIVE_UI_PROBE_COMMAND="[\"$runtime/$executable\", \"--no-sandbox\", \"--disable-gpu\", \"--user-data-dir=/tmp/porthole-electron-profile\"]"
export PORTHOLE_NATIVE_UI_PROBE_REQUESTS=3
export PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES='{"checkbox":true}'
export PORTHOLE_NATIVE_UI_PROBE_ELECTRON=1
