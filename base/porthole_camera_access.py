# platform: host-agnostic -- runs in the Linux guest or its build
"""Advertise the Camera portal for cameras explicitly enabled in the Mac viewer."""

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
import subprocess

from porthole_camera_endpoint import camera_nodes


class CameraAccess(dbus.service.Object):
    @dbus.service.method('org.freedesktop.impl.portal.Access',
                         in_signature='osssssa{sv}', out_signature='ua{sv}', sender_keyword='sender')
    def AccessDialog(self, handle, app_id, parent, title, subtitle, body, options, sender=None):
        if sender != bus.get_name_owner('org.freedesktop.portal.Desktop'):
            raise dbus.exceptions.DBusException('Desktop portal required')
        if options.get('icon') != 'camera-web-symbolic':
            backend_name = 'org.freedesktop.impl.portal.desktop.gtk'
            if backend_name in bus.list_activatable_names():
                backend = bus.get_object(backend_name, '/org/freedesktop/portal/desktop')
                return backend.AccessDialog(handle, app_id, parent, title, subtitle, body, options,
                                            dbus_interface='org.freedesktop.impl.portal.Access')
            return 1, {}
        try:
            cameras = camera_nodes(porthole_only=False)
            porthole_only = all(name.startswith('porthole_camera_') for name in cameras)
        except (OSError, ValueError, subprocess.SubprocessError):
            porthole_only = False
        if not porthole_only:
            raise dbus.exceptions.DBusException('Third-party cameras require their own permission backend',
                                                name='org.freedesktop.portal.Error.NotAllowed')
        # Permit discovery before the native opt-in, even when there are no
        # nodes. The Mac only publishes and opens physical cameras when enabled.
        return 0, {}


if __name__ == '__main__':
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    service = dbus.service.BusName('org.freedesktop.impl.portal.desktop.porthole_camera', bus)
    access = CameraAccess(service, '/org/freedesktop/portal/desktop')
    GLib.MainLoop().run()
