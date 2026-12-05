#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
# Build-only legacy/KDE SDKs: no old Qt or KDE runtime libraries are shipped.
set -eu
out=${1:?usage: build-extra.sh output-directory}
src=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/porthole-legacy-dialogs.XXXXXX")
trap 'rm -rf "$work"' EXIT
if ! command -v curl >/dev/null 2>&1; then
  apt-get update
  apt-get install -y --no-install-recommends curl ca-certificates
fi
sh "$src/qt4-sdk.sh" "$work/qt4"
qt4_flags=$(PKG_CONFIG_LIBDIR="$work/qt4/usr/lib/x86_64-linux-gnu/pkgconfig" PKG_CONFIG_SYSROOT_DIR="$work/qt4" pkg-config --cflags --libs QtGui QtCore | sed 's/-I/-isystem /g')
# Legacy Qt headers trigger modern compiler diagnostics; keep them system headers.
g++ -std=c++11 -shared -fPIC -O2 -Wall -Wextra -Werror "$src/qt4-chooser.cpp" "$src/qt4-ui.cpp" $qt4_flags $(pkg-config --cflags --libs json-glib-1.0) -o "$out/porthole-qt4-chooser.so"
apt-get update
mkdir "$work/packages" "$work/kde"
(cd "$work/packages" && apt-get download libkf5kio-dev libkf6kio-dev libkf5completion-dev libkf6completion-dev libkf5kiofilewidgets5 libkf6kiofilewidgets6) || exit 1
for archive in "$work/packages/"*.deb; do
  dpkg-deb --fsys-tarfile "$archive" > "$work/package.tar"
  tar --no-same-owner -xf "$work/package.tar" -C "$work/kde"
done
for major in 5 6; do
  includes=''
  for directory in "$work/kde/usr/include/KF$major/"*; do
    [ ! -d "$directory" ] || includes="$includes -I$directory"
  done
  g++ -std=c++17 -shared -fPIC -O2 -Wall -Wextra -Werror -DQT_NO_VERSION_TAGGING $includes "$src/kio-chooser.cpp" \
    $(pkg-config --cflags --libs Qt${major}Widgets) -L"$work/kde/usr/lib/x86_64-linux-gnu" -lKF${major}KIOFileWidgets -o "$out/porthole-kio$major-chooser.so"
  g++ -shared -fPIC -O2 -Wall -Wextra -Werror -DQT_NO_VERSION_TAGGING "$src/qt-theme.cpp" \
    $(pkg-config --cflags --libs Qt${major}Core Qt${major}DBus) -o "$out/porthole-qt$major-theme.so"
done
rm -rf /var/lib/apt/lists/*

g++ -O2 -fPIC -Wall -Wextra -Werror -DQT_NO_VERSION_TAGGING "$src/kdialog-format.cpp" $(pkg-config --cflags --libs Qt6Core) -o "$out/porthole-kdialog-format"
