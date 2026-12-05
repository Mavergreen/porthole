# platform: host-agnostic -- runs in the Linux guest or its build
"""Activate the chooser frontend/backend on Xpra's inherited session bus."""
import dbus
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
DBusGMainLoop(set_as_default=True)
bus=dbus.SessionBus()
loop=GLib.MainLoop()
ready=False

def failed(error):
    print('Porthole file-dialog activation: '+getattr(error,'get_dbus_name',lambda:type(error).__name__)(),flush=True)
    loop.quit()

def frontend(version):
    global ready
    ready=int(version)>=4
    loop.quit()

def backend(version):
    if int(version)<4:
        loop.quit(); return
    # Activating the frontend after our backend prevents GTK/Electron caching
    # an unavailable picker. Other portal implementations keep their routing.
    proxy=bus.get_object('org.freedesktop.portal.Desktop','/org/freedesktop/portal/desktop',introspect=False)
    proxy.Get('org.freedesktop.portal.FileChooser','version',dbus_interface='org.freedesktop.DBus.Properties',reply_handler=frontend,error_handler=failed)

bus.get_name_owner('dev.mavergreen.Porthole.FileDialogs')
proxy=bus.get_object('org.freedesktop.impl.portal.desktop.porthole','/org/freedesktop/portal/desktop',introspect=False)
proxy.Get('org.freedesktop.impl.portal.FileChooser','version',dbus_interface='org.freedesktop.DBus.Properties',reply_handler=backend,error_handler=failed)
GLib.timeout_add_seconds(10,lambda:(loop.quit(),False)[1])
loop.run()
raise SystemExit(0 if ready else 1)
