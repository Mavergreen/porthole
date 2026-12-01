name: base-image

# Build the shared BASE container image on every change that can alter it, so a Debian-digest or
# xpra bump is PROVEN on the pull request instead of discovered at release time.
#
# It WAS discovered at release time. release.yml's base-image job runs only `if publish == 'yes'`,
# so nothing built this image on a push or a PR: when xpra.org published 6.5.3 and the old
# meta-package-only pin stopped resolving, the first thing that noticed was a release dispatch going
# red -- weeks of green CI in between, on an image nobody had built.
#
# This job deliberately does NOT push. GHCR is written by exactly one job (release.yml's base-image,
# on a publishing run), so a pull request can never move :latest out from under installed viewers.
on:
  pull_request:
    paths:
      - 'base/**'
      - 'tests/base/test_screen_state.py'
      - 'tests/base/screen_state_xvfb_test.sh'
      - 'XPRA_VERSION'
      - 'SKALIBS_REF'
      - 'S6_REF'
      - 'menu-daemon.py'
      - 'templates/mac-fonts.conf'
      - 'build/build-base-image.sh'
      - '.github/workflows/base-image.yml'
  push:
    branches: [main]
    paths:
      - 'base/**'
      - 'tests/base/test_screen_state.py'
      - 'tests/base/screen_state_xvfb_test.sh'
      - 'XPRA_VERSION'
      - 'SKALIBS_REF'
      - 'S6_REF'
      - 'menu-daemon.py'
      - 'templates/mac-fonts.conf'
      - 'build/build-base-image.sh'
      - '.github/workflows/base-image.yml'
  workflow_dispatch:

jobs:
  build-base:
    runs-on: ubuntu-latest   # native x86_64 Docker; the shipped base is the amd64 image
    steps:
      - uses: actions/checkout@v7

      - name: Install mavericks-shipyard
        uses: Mavergreen/shipyard/.github/actions/install@v1

      - name: Record the pre-build tree
        run: sh "$SHIPYARD_SCRIPTS/assert-tree-clean.sh" --record

      # The same script the release job runs -- it assembles the context, passes the XPRA_VERSION
      # pin as a build arg, and asserts the built image really carries that xpra.
      # build-base-image.sh runs tests/base/standin_ns_test.sh, whose launcher makes an unprivileged user
      # namespace. Ubuntu's AppArmor restricts those on this runner; the Docker VM Porthole runs on
      # (boot2docker) has no AppArmor, so the runner's policy is relaxed rather than tested.
      - name: Allow unprivileged user namespaces on the runner
        run: |
          if [ -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]; then
            sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
          fi
      - name: Build the shared base (no push)
        run: sh build/build-base-image.sh porthole-base:ci

      - name: The build must not have written into the source tree
        run: sh "$SHIPYARD_SCRIPTS/assert-tree-clean.sh"
