# Sourced before the application; all apps use the same native chooser service.
export GTK_USE_PORTAL=1
export QT_QPA_PLATFORMTHEME=xdgdesktopportal
export XDG_CURRENT_DESKTOP=Porthole
dbus-update-activation-environment DISPLAY XDG_CURRENT_DESKTOP XDG_RUNTIME_DIR GTK_USE_PORTAL QT_QPA_PLATFORMTHEME
if ! python3 /usr/local/lib/porthole-file-dialog-ready.py; then
  echo 'porthole: native file dialogs did not become ready' >&2
  exit 1
fi
