# Porthole shared BASE image -- the app-agnostic, redistributable runtime every viewer needs:
# xpra (pinned), Xvfb, the common desktop/runtime libs, the menu daemon, and the Mac-font alias.
# NO vendor application and NO vendor icon live here -- those install from the vendor on the user's
# Mac (Porthole redistributes nothing vendor-owned). Built in CI, pushed to
# ghcr.io/mavergreen/porthole-base:<porthole-version>; per-app recipes FROM it, so the heavy
# common layer is pulled (shared across all apps) instead of rebuilt on every user's machine.
#
# Both third-party inputs are pinned where Renovate can see them: this FROM (the built-in dockerfile
# manager -- digest AND a numeric tag, so the next Debian major is proposed and not just a digest
# refresh) and XPRA_VERSION at the repo root (a custom manager on the deb datasource).

# The container side of every Porthole bridge: s6-ipcclient connects a Unix socket and s6-ioconnect
# relays it to stdin/stdout, so `docker exec -i <c> s6-ipcclient <sock> s6-ioconnect` is the whole
# relay. Built from the SAME skalibs/s6 commits as the Mac transport (SKALIBS_REF, S6_REF, passed
# by build/build-base-image.sh), so one Renovate PR moves both ends. Fetched by commit: git verifies
# the checkout hashes to it, so no separate checksum. Configured like the Mac build (build/fetch-s6.sh):
# libskarnet is linked in statically; glibc stays dynamic, and both stages FROM the same pinned
# Debian, so the copied binaries always meet the glibc they were built against.
# Optional local caches reuse verified dependencies on space-constrained VMs.
ARG FILE_DIALOG_BUILD_IMAGE=debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
ARG PORTHOLE_RUNTIME_BASE=debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS s6
ARG SKALIBS_REF
ARG S6_REF
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git ca-certificates \
    && fetch() { git init -q "$1" && cd "$1" && git fetch -q --depth 1 "$2" "$3" \
         && git -c advice.detachedHead=false checkout -q "$3"; } \
    && fetch /src/skalibs https://github.com/skarnet/skalibs.git "${SKALIBS_REF:?the skalibs commit: build via build/build-base-image.sh}" \
    && ./configure --disable-shared --enable-static --prefix=/stage \
    && make -j"$(nproc)" && make install \
    && fetch /src/s6 https://github.com/skarnet/s6.git "${S6_REF:?the s6 commit: build via build/build-base-image.sh}" \
    && ./configure --enable-static --disable-shared --enable-allstatic --disable-execline \
         --with-include=/stage/include --with-lib=/stage/lib \
         --with-sysdeps=/stage/lib/skalibs/sysdeps --prefix=/stage \
    && make -j"$(nproc)" && make install
# The per-application stand-in (porthole-standin.c): plain C against glibc, built beside s6 so the
# final image needs no compiler.
# Its launcher (porthole-standin-at.c) puts it at the Mac application's own path, in a private
# namespace.
COPY porthole-standin.c porthole-standin-at.c /src/
RUN gcc -O2 -Wall -Werror -o /stage/bin/porthole-standin /src/porthole-standin.c \
    && gcc -O2 -Wall -Werror -o /stage/bin/porthole-standin-at /src/porthole-standin-at.c

FROM ${FILE_DIALOG_BUILD_IMAGE} AS file-dialogs
RUN if ! command -v javac >/dev/null 2>&1 || ! command -v pkg-config >/dev/null 2>&1 || ! pkg-config --exists Qt5Widgets Qt5DBus Qt6Widgets Qt6DBus gio-2.0 json-glib-1.0; then \
      apt-get update && apt-get install -y --no-install-recommends gcc g++ pkg-config \
      libglib2.0-dev libjson-glib-dev qtbase5-dev qt6-base-dev openjdk-21-jdk-headless libasm-java \
      && rm -rf /var/lib/apt/lists/*; fi
COPY file-dialog-connectors /src/file-dialog-connectors
RUN mkdir /stage \
    && gcc -shared -fPIC -O2 -Wall -Wextra -Werror -o /stage/porthole-file-dialogs.so \
         /src/file-dialog-connectors/gtk-chooser.c /src/file-dialog-connectors/qt-loader.c /src/file-dialog-connectors/fltk-chooser.c /src/file-dialog-connectors/fltk-ui.c \
         $(pkg-config --cflags --libs gio-2.0 gmodule-2.0 json-glib-1.0) -ldl \
    && gcc -shared -fPIC -O2 -Wall -Wextra -Werror -o /stage/porthole-gtk-ui.so \
         /src/file-dialog-connectors/gtk-ui.c $(pkg-config --cflags --libs gio-2.0 json-glib-1.0) -ldl \
    && gcc -shared -fPIC -O2 -Wall -Wextra -Werror -o /stage/porthole-qt-color.so \
         /src/file-dialog-connectors/qt-color-loader.c \
         -Wl,--version-script=/src/file-dialog-connectors/qt-color-loader.map -ldl \
    && gcc -shared -fPIC -O2 -Wall -Wextra -Werror -o /stage/porthole-gtk-symbol-audit.so \
         /src/file-dialog-connectors/gtk-symbol-audit.c \
    && g++ -shared -fPIC -O2 -DQT_NO_VERSION_TAGGING -Wall -Wextra -Werror \
         -o /stage/porthole-qt5-chooser.so /src/file-dialog-connectors/qt-chooser.cpp \
         /src/file-dialog-connectors/qt-ui.cpp \
         $(pkg-config --cflags --libs Qt5Widgets Qt5DBus json-glib-1.0) \
    && g++ -shared -fPIC -O2 -DQT_NO_VERSION_TAGGING -Wall -Wextra -Werror \
         -o /stage/porthole-qt6-chooser.so /src/file-dialog-connectors/qt-chooser.cpp \
         /src/file-dialog-connectors/qt-ui.cpp \
         $(pkg-config --cflags --libs Qt6Widgets Qt6DBus json-glib-1.0) \
    && sh /src/file-dialog-connectors/java/build.sh /stage/porthole-java-choosers.jar \
    && sh /src/file-dialog-connectors/build-extra.sh /stage

FROM ${PORTHOLE_RUNTIME_BASE}

# The xpra pin, passed from XPRA_VERSION by build/build-base-image.sh. Deliberately no default:
# an unpinned xpra is not a base image we would ship, so the build must fail rather than float.
ARG XPRA_VERSION

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg \
      dbus dbus-x11 util-linux xdg-desktop-portal xdg-desktop-portal-gtk \
      qt5-xdgdesktopportal-platformtheme qt6-xdgdesktopportal-platformtheme \
      python3-dbus python3-gi python3-lz4 \
      gnome-keyring libsecret-1-0 \
      at-spi2-core python3-pyatspi xdotool \
    # xpra (the display server the Porthole client speaks to) is not in Debian; pull from xpra.org
    # and PIN it -- the native client is written against a specific xpra wire protocol, so an
    # unpinned install could drift to an incompatible xpra. xpra.org's trixie repo retains old
    # versions, so the pin is stable. Renovate bumps XPRA_VERSION and it ships-if-green like any
    # other dependency; the runtime canary for a protocol break is the launcher's check_xpra_compat,
    # which compares this against what the VIEWER speaks (PortholeClient.m's hello).
    && curl -sS https://xpra.org/xpra.asc -o /usr/share/keyrings/xpra.asc \
    && echo 'deb [signed-by=/usr/share/keyrings/xpra.asc] https://xpra.org/ trixie main' \
       > /etc/apt/sources.list.d/xpra.list \
    # Pin the whole SET, not the meta-package. `apt-get install xpra=<v>` versions only `xpra`; apt
    # resolves xpra-common/-client/-server/-codecs to its own candidate, so the day xpra.org
    # published 6.5.3 the candidate collided with xpra 6.5.2's strict `Depends: ... (= 6.5.2-r0-1)`
    # and the build died in "held broken packages". Retaining old versions upstream does not help a
    # pin that names only one package. Priority 1001 beats the candidate and permits the downgrade
    # that implies; a glob with no matching version (xpra-html5, versioned on its own) is unaffected.
    && printf 'Package: xpra* python3-xpra\nPin: version %s\nPin-Priority: 1001\n' \
       "${XPRA_VERSION:?the xpra pin: build via build/build-base-image.sh, which reads XPRA_VERSION}" \
       > /etc/apt/preferences.d/xpra \
    && apt-get update \
    && apt-get install -y xpra xvfb \
    && rm -rf /var/lib/apt/lists/*

# The AT-SPI menu daemon (ours) + the Mac/CSS system-font alias (no font data). Present in every
# viewer; a per-app recipe only enables the daemon (MENU_PRODUCER) -- it does not re-ship these.
COPY --chmod=755 porthole-menu-daemon.py /usr/local/bin/porthole-menu-daemon.py
# The accessibility service (porthole_a11y.py): answers the viewer's questions about the app's
# AT-SPI tree; a preset with accessibility on starts it from the child script. Its saved-structure
# store (porthole_a11y_structure.py) sits beside it, where it imports it from.
COPY porthole_a11y.py porthole_a11y_structure.py /usr/local/lib/
# `porthole check-a11y` runs its checks here (docker exec ... porthole_a11y_check.py), over
# string-free snapshots: the module, the names it allows, and the differences it knows to expect.
COPY porthole_a11y_check.py porthole_a11y_vocabulary.json porthole_a11y_known.json /usr/local/lib/
# Where that store lives: a per-app volume mounts here, inheriting this ownership (the app user is uid 1000).
RUN install -d -o 1000 -g 1000 /var/lib/porthole-a11y
COPY mac-fonts.conf /etc/fonts/conf.d/09-mac-fonts.conf
COPY porthole_camera_endpoint.py porthole_camera_session.py porthole_camera_access.py /usr/local/lib/
COPY camera/porthole-camera.portal /usr/share/xdg-desktop-portal/portals/
COPY camera/org.freedesktop.impl.portal.desktop.porthole_camera.service /usr/share/dbus-1/services/
COPY camera/porthole-camera.conf /usr/local/share/porthole/camera/
COPY porthole_device_endpoints.py porthole_device_session.py /usr/local/lib/
# A CLI kept per Mac terminal session (porthole-cli) runs in one long-lived session here. Its
# leader is what an app names when it asks the user to authorize the CLI, so it is a copy of
# the interpreter under a readable name, not /usr/bin/python3.13.
COPY porthole-cli-session.py /usr/local/lib/porthole-cli-session.py
RUN install -D -m 755 "$(readlink -f /usr/bin/python3)" "/usr/local/libexec/porthole/Mac Terminal"
RUN mkdir -p /usr/local/share/porthole/pulse \
    && printf '.include /etc/pulse/daemon.conf\nrescue-streams = no\n' > /usr/local/share/porthole/pulse/daemon.conf
COPY porthole-notification-replies.py /usr/local/lib/porthole-notification-replies.py
COPY --chmod=755 porthole-notification-broker /usr/local/bin/porthole-notification-broker
RUN python3 /usr/local/lib/porthole-notification-replies.py --install
COPY --chmod=755 porthole-desktop-state /usr/local/bin/porthole-desktop-state
COPY --chmod=755 porthole-x-screen-state /usr/local/bin/porthole-x-screen-state
COPY --from=s6 /stage/bin/s6-ipcclient /stage/bin/s6-ioconnect /stage/bin/porthole-standin /stage/bin/porthole-standin-at /usr/local/bin/
# The empty mount point porthole-standin-at builds its mirror on (base/porthole-standin-at.c).
RUN mkdir -p /usr/local/lib/porthole-standin/mnt
# Places, starts and stops the stand-ins; driven from the Mac by porthole-standin-bridge.
COPY --chmod=755 porthole-standin-ctl /usr/local/bin/porthole-standin-ctl

# Shared native Open/Save infrastructure; independent of notification options.
COPY porthole-file-dialog-transport.py /usr/local/lib/porthole-file-dialog-transport.py
COPY --chmod=755 porthole-file-chooser /usr/local/bin/porthole-file-chooser
COPY --chmod=755 porthole-print-portal.py /usr/local/bin/porthole-print-portal
COPY print/portal/porthole-print.portal /usr/share/xdg-desktop-portal/portals/
COPY print/portal/org.freedesktop.impl.portal.desktop.porthole_print.service /usr/share/dbus-1/services/
COPY file-dialogs/porthole.portal /usr/share/xdg-desktop-portal/portals/porthole.portal
COPY file-dialogs/org.freedesktop.impl.portal.desktop.porthole.service /usr/share/dbus-1/services/
COPY file-dialogs/porthole-portals.conf /etc/xdg/xdg-desktop-portal/porthole-portals.conf
# Xpra may activate portals before the application exports its desktop policy.
COPY file-dialogs/porthole-portals.conf /etc/xdg/xdg-desktop-portal/xpra-portals.conf
COPY file-dialogs/environment.sh /usr/local/lib/porthole-file-dialog-env.sh
COPY file-dialogs/ready.py /usr/local/lib/porthole-file-dialog-ready.py
RUN python3 /usr/local/lib/porthole-file-dialog-transport.py --install

COPY --chmod=755 porthole-file-dialog /usr/local/bin/porthole-file-dialog
COPY --chmod=755 porthole-folder-open /usr/local/lib/porthole-folder-tools/xdg-open
COPY url-open/porthole-open-url /usr/local/bin/porthole-open-url
COPY url-open/porthole-open-url.desktop /usr/share/applications/porthole-open-url.desktop
COPY url-open/mimeapps.list /etc/xdg/mimeapps.list
COPY --chmod=755 file-dialog-connectors/kdialog file-dialog-connectors/zenity /usr/local/lib/porthole-command-adapters/
COPY file-dialog-connectors/native_ui_cli.py /usr/local/lib/porthole-command-adapters/
COPY native-ui/electron.cjs /usr/local/lib/porthole-native-ui/electron.cjs
COPY file-dialog-connectors/tk-choosers.tcl /usr/local/lib/porthole-tk-choosers.tcl
COPY file-dialog-connectors/tk-ui.tcl /usr/local/lib/porthole-tk-ui.tcl
COPY --from=file-dialogs /stage/porthole-qt-color.so /stage/porthole-gtk-ui.so /stage/porthole-gtk-symbol-audit.so /stage/porthole-file-dialogs.so /stage/porthole-qt5-chooser.so /stage/porthole-qt6-chooser.so /stage/porthole-java-choosers.jar /stage/porthole-kdialog-format /stage/porthole-qt4-chooser.so /stage/porthole-kio5-chooser.so /stage/porthole-kio6-chooser.so /stage/porthole-qt5-theme.so /stage/porthole-qt6-theme.so /usr/local/lib/
RUN cd /usr/local/lib/porthole-command-adapters \
    && mkdir kdialog-bin zenity-bin \
    && ln -s ../kdialog kdialog-bin/kdialog \
    && ln -s ../zenity zenity-bin/zenity
