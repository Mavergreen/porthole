#!/usr/bin/env bats
# platform: host-agnostic
# Python unit suites that need no guest: the menu daemon's core and the per-terminal CLI
# session helper. They use plain asserts and unittest, so no pytest is needed.

# No __pycache__ in the source tree: release.yml's build checks that the tests wrote nothing there.
setup() { ROOT="$BATS_TEST_DIRNAME/.."; export PYTHONDONTWRITEBYTECODE=1; }

@test "the menu daemon's core passes its tests" {
  run python3 - "$ROOT/menu-daemon-tests/test_menu_daemon.py" <<'PY'
import importlib.util, sys, traceback
spec = importlib.util.spec_from_file_location("t", sys.argv[1])
t = importlib.util.module_from_spec(spec); spec.loader.exec_module(t)
failed = 0
for name in sorted(n for n in dir(t) if n.startswith("test_")):
    try:
        getattr(t, name)()
    except Exception:
        failed += 1
        print("FAIL", name); traceback.print_exc()
sys.exit(1 if failed else 0)
PY
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "the per-terminal CLI session helper passes its tests" {
  cd "$ROOT" && run python3 -m unittest tests/base/test_cli_session.py
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "the guest camera takes a Mac frame in the format its size says" {
  cd "$ROOT" && run python3 -m unittest tests/base/test_camera_endpoint.py
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "the guest accessibility service's core passes its tests" {
  cd "$ROOT" && run python3 -m unittest tests/base/test_a11y_core.py
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "the guest accessibility service's AT-SPI adapter and socket pass their tests" {
  cd "$ROOT" && run python3 -m unittest tests/base/test_a11y_adapter.py
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "the guest accessibility service's saved structure passes its tests" {
  cd "$ROOT" && run python3 -m unittest tests/base/test_a11y_structure.py
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "the accessibility check's findings, string-freedom and report pass their tests" {
  cd "$ROOT" && run python3 -m unittest tests/base/test_a11y_check.py
  echo "$output"
  [ "$status" -eq 0 ] || false
}
