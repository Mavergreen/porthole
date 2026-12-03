# Sourced before the application; all apps use the same native chooser service.
export GTK_USE_PORTAL=1
export QT_QPA_PLATFORMTHEME=xdgdesktopportal
export XDG_CURRENT_DESKTOP=Porthole
dbus-update-activation-environment DISPLAY XDG_CURRENT_DESKTOP XDG_RUNTIME_DIR GTK_USE_PORTAL QT_QPA_PLATFORMTHEME
if ! python3 /usr/local/lib/porthole-file-dialog-ready.py; then
  echo 'porthole: native file dialogs did not become ready' >&2
  exit 1
fi

# Activate toolkit compatibility only for app descendants, after D-Bus services
# start; activation services themselves keep their normal loader environment.
export LD_AUDIT="/usr/local/lib/porthole-gtk-symbol-audit.so${LD_AUDIT:+:$LD_AUDIT}"
export LD_PRELOAD="/usr/local/lib/porthole-file-dialogs.so${LD_PRELOAD:+:$LD_PRELOAD}"
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+$JAVA_TOOL_OPTIONS }-javaagent:/usr/local/lib/porthole-java-choosers.jar"

# Preserve application backend discovery when the vendor helper is absent.
if [ -x /usr/bin/kdialog ]; then
  PATH="/usr/local/lib/porthole-command-adapters:$PATH"
  export PATH
fi

# Electron can fall back to xdg-open with a relative directory argument.
# The adapter preserves Xpra's normal URL and file forwarding.
if [ -x /usr/local/lib/porthole-folder-tools/xdg-open ]; then
  PATH="/usr/local/lib/porthole-folder-tools:$PATH"
  export PATH
fi
