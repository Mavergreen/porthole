# platform: host-agnostic -- runs in the Linux guest or its build
# Sourced before the application; all apps use the same native chooser service.
export GTK_USE_PORTAL=1
export QT_QPA_PLATFORMTHEME=xdgdesktopportal
export XDG_CURRENT_DESKTOP=Porthole
dbus-update-activation-environment DISPLAY XDG_CURRENT_DESKTOP XDG_RUNTIME_DIR GTK_USE_PORTAL QT_QPA_PLATFORMTHEME
if ! python3 /usr/local/lib/porthole-file-dialog-ready.py; then
  # An install's priming run (porthole prime-a11y) mounts nothing of the Mac's, so dialogs can't
  # be ready; it only needs the app's first-run window, and nobody opens a dialog in it.
  if [ "${PORTHOLE_A11Y_PRIME:-}" = 1 ]; then
    echo 'porthole: priming without native file dialogs' >&2
  else
    echo 'porthole: native file dialogs did not become ready' >&2
    exit 1
  fi
fi

# A session can opt in to fonts stored in one directory visible in the managed Mac share.
if [ "${PORTHOLE_NATIVE_UI:-1}" != 0 ] && [ "${PORTHOLE_NATIVE_UI_FONT:-0}" = 1 ] && [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -z "${FONTCONFIG_FILE:-}" ]; then
  case "${PORTHOLE_NATIVE_UI_FONT_DIR:-}" in
    /*)
      _porthole_fonts="/Mac$PORTHOLE_NATIVE_UI_FONT_DIR"
      _porthole_font_config="$XDG_RUNTIME_DIR/porthole-shared-fonts.conf"
      if [ -d "$_porthole_fonts" ] && python3 - "$_porthole_fonts" "$_porthole_font_config" <<'PYFONT'
import sys
from pathlib import Path
from xml.sax.saxutils import escape
Path(sys.argv[2]).write_text(
    '<?xml version="1.0"?><!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">'
    '<fontconfig><include>/etc/fonts/fonts.conf</include><dir>' + escape(sys.argv[1]) + '</dir></fontconfig>',
    encoding='utf-8')
PYFONT
      then
        export FONTCONFIG_FILE="$_porthole_font_config"
      fi
      ;;
  esac
fi

# Activate toolkit compatibility only for app descendants, after D-Bus services
# start; activation services themselves keep their normal loader environment.
export LD_AUDIT="/usr/local/lib/porthole-gtk-symbol-audit.so${LD_AUDIT:+:$LD_AUDIT}"
export LD_PRELOAD="/usr/local/lib/porthole-file-dialogs.so${LD_PRELOAD:+:$LD_PRELOAD}"
if [ "${PORTHOLE_NATIVE_UI:-1}" != 0 ] && [ -r /usr/local/lib/porthole-gtk-ui.so ]; then
  export LD_PRELOAD="/usr/local/lib/porthole-gtk-ui.so:$LD_PRELOAD"
fi
if [ "${PORTHOLE_NATIVE_UI:-1}" != 0 ] && [ "${PORTHOLE_NATIVE_UI_COLOR:-0}" = 1 ] &&
   [ -r /usr/local/lib/porthole-qt-color.so ]; then
  export LD_PRELOAD="/usr/local/lib/porthole-qt-color.so:$LD_PRELOAD"
fi
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+$JAVA_TOOL_OPTIONS }-javaagent:/usr/local/lib/porthole-java-choosers.jar=/usr/local/lib/porthole-java-choosers.jar"

# Preserve application backend discovery when the vendor helper is absent.
if [ -x /usr/bin/kdialog ]; then
  PATH="/usr/local/lib/porthole-command-adapters/kdialog-bin:$PATH"
fi
if [ -x /usr/bin/zenity ]; then
  PATH="/usr/local/lib/porthole-command-adapters/zenity-bin:$PATH"
fi
export PATH

# Electron can fall back to xdg-open with a relative directory argument.
# The adapter preserves Xpra's normal URL and file forwarding.
if [ -x /usr/local/lib/porthole-folder-tools/xdg-open ]; then
  PATH="/usr/local/lib/porthole-folder-tools:$PATH"
  export PATH
fi
