#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
set -eu
family=$1
src=/src/tests/base/toolkit-probes/extended
mkdir -p /tmp/extended-probes
expected=4
case "$family" in
gtk3|qt5|qt6) command='["python3","/src/tests/base/toolkit-probes/modes.py","'"$family"'"]';;
gtk4) expected=1; command='["python3","/src/tests/base/toolkit-probes/gtk4-direct.py"]';;
java-swing|java-awt)
 javac -d /tmp/extended-probes /src/tests/base/toolkit-probes/JavaModes.java
 kind=${family#java-}; [ "$kind" != awt ] || expected=3
 command='["java","-cp","/tmp/extended-probes","JavaModes","'"$kind"'"]';;
gtk3-lifetime|gtk3-reuse)
 gcc "$src/gtk-lifetime.c" -o /tmp/extended-probes/probe $(pkg-config --cflags --libs gtk+-3.0)
 expected=1
 if [ "$family" = gtk3-reuse ]; then command='["/tmp/extended-probes/probe","reuse"]'; else command='["/tmp/extended-probes/probe"]'; fi;;
gtk2|gtk2-legacy)
 gcc -Wno-deprecated-declarations "$src/$family.c" -o /tmp/extended-probes/probe $(pkg-config --cflags --libs gtk+-2.0)
 command='["/tmp/extended-probes/probe"]';;
qt4|qt4-lifetime|qt4-hide-lifetime)
 sdk=${PORTHOLE_QT4_SDK:-/opt/porthole-qt4}
 flags=$(PKG_CONFIG_LIBDIR="$sdk/usr/lib/x86_64-linux-gnu/pkgconfig" PKG_CONFIG_SYSROOT_DIR="$sdk" pkg-config --cflags --libs QtGui QtCore)
 g++ -std=c++11 -fPIC "$src/qt4.cpp" $flags -o /tmp/extended-probes/probe
 export LD_LIBRARY_PATH="$sdk/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
 if [ "$family" = qt4-hide-lifetime ]; then expected=2; command='["/tmp/extended-probes/probe","hide-reuse"]'; elif [ "$family" = qt4-lifetime ]; then expected=1; command='["/tmp/extended-probes/probe","lifetime"]'; else command='["/tmp/extended-probes/probe"]'; fi;;
kio5|kio6|kio5-lifetime|kio6-lifetime|kio5-child-lifetime|kio6-child-lifetime|kio5-suffix|kio6-suffix|kio5-scope|kio6-scope|kio5-mixed|kio6-mixed)
 major=$(printf '%s' "$family" | cut -c4)
 includes=''
 for dir in /usr/include/KF$major/*; do [ ! -d "$dir" ] || includes="$includes -I$dir"; done
 g++ -std=c++17 -fPIC -DQT_NO_VERSION_TAGGING "$src/kio.cpp" $includes $(pkg-config --cflags --libs Qt${major}Widgets) -lKF${major}KIOFileWidgets -lKF${major}KIOCore -o /tmp/extended-probes/probe
 case "$family" in *-mixed) expected=1; command='["/tmp/extended-probes/probe","mixed"]';; *-suffix) expected=2; command='["/tmp/extended-probes/probe","suffix"]';; *-scope) expected=0; command='["/tmp/extended-probes/probe","scope"]';; *-child-lifetime) expected=1; command='["/tmp/extended-probes/probe","child-lifetime"]';; *-lifetime) expected=1; command='["/tmp/extended-probes/probe","lifetime"]';; *) command='["/tmp/extended-probes/probe"]';; esac;;
fltk-native|fltk-forced|fltk-direct|fltk-run)
 kind=native; case "$family" in fltk-direct|fltk-run) kind=direct;; esac
 g++ "$src/fltk-$kind.cpp" -o /tmp/extended-probes/probe $(fltk-config --cxxflags --ldflags)
 if [ "$family" = fltk-run ]; then expected=1; command='["/tmp/extended-probes/probe","run-loop"]'; elif [ "$family" = fltk-forced ]; then command='["/tmp/extended-probes/probe","forced"]'; else command='["/tmp/extended-probes/probe"]'; fi;;
javafx)
 javac --module-path /usr/share/java/javafx-base.jar:/usr/share/java/javafx-graphics.jar:/usr/share/java/javafx-controls.jar --add-modules javafx.controls -d /tmp/extended-probes "$src/JavaFXProbe.java"
 command='["java","-Dprism.order=sw","-Djdk.gtk.version=3","--module-path","/usr/share/java/javafx-base.jar:/usr/share/java/javafx-graphics.jar:/usr/share/java/javafx-controls.jar","--add-modules","javafx.controls","-cp","/tmp/extended-probes","JavaFXProbe"]';;
swt)
 javac -cp /usr/share/java/swt4.jar -d /tmp/extended-probes "$src/SWTProbe.java"
 command='["java","-cp","/tmp/extended-probes:/usr/share/java/swt4.jar","SWTProbe"]';;
qml5|qml6) command='["python3","/src/tests/base/toolkit-probes/extended/qml.py","'"${family#qml}"'"]';;
zenity|kdialog) command='["python3","/src/tests/base/toolkit-probes/extended/cli.py","'"$family"'"]';;
*) echo "unknown probe: $family" >&2; exit 2;;
esac
. /usr/local/lib/porthole-file-dialog-env.sh
export PORTHOLE_PROBE_COMMAND="$command" PORTHOLE_PROBE_REQUESTS="$expected"
exec python3 /src/tests/base/file_dialog_session_probe.py "modes-$family"
